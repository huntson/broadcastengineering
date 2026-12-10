#!/usr/bin/env python3
"""ai-usage collector: tracks Claude + Codex + Gemini (Antigravity) subscription usage for every account
this Mac has ever been logged into, optionally merges in other Macs' views, and
writes usage.json for the desktop widget.

Live credentials (Claude Code keychain item, ~/.codex/auth.json) are only ever
READ. An expired Claude login is renewed by Claude Code itself, which the collector
starts for that account without a prompt (renew_claude); an expired Gemini sign-in
is renewed by Antigravity in a private copy (renew_gemini). When an account is
logged out here, its last token copy in the vault is
owned by this collector and refreshed as needed. Peers exchange usage numbers
only, never tokens.
"""
import base64
import glob
import hashlib
import json
import os
import queue
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Optional phone feed (lib/mqttpub.py + vendored paho-mqtt). -I keeps the script's
# folder off sys.path, so add lib/ explicitly. It must never stop the widget's feed.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
try:
    import mqttpub
    MQTT_PROBLEM = None
except Exception as e:
    mqttpub = None
    MQTT_PROBLEM = "MQTT support isn't installed here (%s); rerun install.sh" % e

HOME = os.path.expanduser("~")
BASE = os.path.join(HOME, "Library", "Application Support", "AIUsage")
VAULT = os.path.join(BASE, "vault")
CONFIG = os.path.join(BASE, "config.json")
OUT = os.path.join(BASE, "usage.json")
DB = os.path.join(BASE, "history.sqlite")

DEFAULTS = {
    "interval_seconds": 180,
    "serve": True,
    "port": 8790,
    "peer_key": "",
    "peers": [],
    "labels": {},
    "hidden": [],
    "codex_homes": ["~/.codex"],
    # Antigravity (Gemini) sign-in files; globs allowed. T3 Code keeps its own profile's copy.
    "gemini_tokens": ["~/.t3/userdata/providers/antigravity/*/antigravity-acp/antigravity-oauth-token",
                      "~/.gemini/antigravity-cli/antigravity-oauth-token",
                      "~/.gemini/antigravity-acp/antigravity-oauth-token"],
    # Phone feed: this Mac's accounts -> MQTT -> Home Assistant (README "Phone (MQTT)")
    "mqtt": {"enabled": False, "url": "", "username": "", "password": "",
             "access_id": "", "access_secret": ""},
    # First segment of every MQTT topic and HA unique_id. Edited in config.json by hand,
    # never by the app, so update_config leaves it alone.
    "mqtt_prefix": "aiusage",
}

CLAUDE_USAGE = "https://api.anthropic.com/api/oauth/usage"
CLAUDE_PROFILE = "https://api.anthropic.com/api/oauth/profile"
CLAUDE_TOKEN = "https://platform.claude.com/v1/oauth/token"
CLAUDE_CLIENT = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
CODEX_USAGE = "https://chatgpt.com/backend-api/wham/usage"
CODEX_TOKEN = "https://auth.openai.com/oauth/token"
CODEX_CLIENT = "app_EMoamEEZ73f0CkXaXp7hrann"
GEMINI_ENDPOINTS = ["https://daily-cloudcode-pa.googleapis.com", "https://cloudcode-pa.googleapis.com"]
GEMINI_UA = "antigravity/hub/2.24.0 (aidev_client; os_type=darwin; arch=arm64; cl=963137146)"

HOST = socket.gethostname().split(".")[0]
publisher = None                   # mqttpub.Publisher once main() starts, if MQTT support loaded
lock = threading.Lock()
served = {"host": HOST, "updated_at": None, "accounts": {}}
current = {"cfg": dict(DEFAULTS)}  # latest config, read by the server thread
peer_status = {}                   # peer -> {"ok", "error", "at", "host", "accounts"}
wake = threading.Event()           # set to run a cycle now: a config change or a refresh tap
cycle_done = threading.Condition() # notified after every cycle; guards cycles
cycles = [0]                       # cycles finished since start (a /refresh waits for the next)
MANUAL_MIN_AGE = 120               # an early cycle doesn't re-poll a reading younger than this
REFRESH_WAIT = 25                  # seconds a /refresh waits for its cycle


def log(*a):
    print(datetime.now().strftime("%H:%M:%S"), *a, flush=True)


def now():
    return time.time()


def load_config():
    cfg = dict(DEFAULTS)
    try:
        with open(CONFIG) as f:
            cfg.update(json.load(f))
    except FileNotFoundError:
        write_json(CONFIG, DEFAULTS, 0o600)
    except Exception as e:
        log("config error:", e)
    return cfg


EDITABLE = {"interval_seconds": int, "serve": bool, "peer_key": str, "peers": list,
            "labels": dict, "hidden": list, "mqtt": dict}


def update_config(changes):
    """Applies a partial config from the app. Returns an error string or None."""
    cfg = read_json(CONFIG, {}) or {}
    for k, v in changes.items():
        if k not in EDITABLE or not isinstance(v, EDITABLE[k]) or \
                (EDITABLE[k] is int and isinstance(v, bool)):
            return "bad value for %s" % k
        if k == "interval_seconds" and v < 60:
            return "interval must be at least 60 seconds"
        if k == "peers":
            v = [p.strip() for p in v if isinstance(p, str) and p.strip()]
        if k == "mqtt":
            err = mqttpub.validate(v) if mqttpub else MQTT_PROBLEM
            if err:
                return err
            v = mqttpub.normalize(v)
        cfg[k] = v
    # 0600: it holds the shared key and the MQTT password. The app reads /config, never the file.
    write_json(CONFIG, cfg, 0o600)
    cfg = current["cfg"] = load_config()
    if publisher and "mqtt" in changes:
        publisher.configure(cfg["mqtt"], cfg.get("mqtt_prefix"))  # status in the app updates right away
    # Renames and hides show on the widget at once; anything else waits for the cycle.
    with lock:
        accts = {k: dict(r) for k, r in served["accounts"].items() if k not in cfg["hidden"]}
        for k, r in accts.items():
            r["label"] = cfg["labels"].get(k) or cfg["labels"].get(r.get("email") or "")
        served["accounts"] = accts
    wake.set()
    return None


def write_json(path, obj, mode=0o600):
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        json.dump(obj, f, indent=1)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def read_json(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return default


def http(url, token=None, body=None, headers=None, timeout=20):
    h = {"User-Agent": "ai-usage-widget/1.0", "Accept": "application/json"}
    if token:
        h["Authorization"] = "Bearer " + token
    if headers:
        h.update(headers)
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        h["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=h)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def jwt_claims(tok):
    try:
        p = tok.split(".")[1]
        p += "=" * (-len(p) % 4)
        return json.loads(base64.urlsafe_b64decode(p))
    except Exception:
        return {}


def parse_iso(s):
    if not s:
        return None
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        pass
    # Python < 3.11 fromisoformat rejects fractional seconds that aren't 3 or 6
    # digits (Google sends e.g. ".35458"). Left unhandled, expiry parsed to None,
    # read as 0, and a valid Antigravity token was wrongly reported expired.
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:?\d\d)?$", s)
    if not m:
        return None
    base, frac, tz = m.group(1), (m.group(2) or "")[:6], m.group(3) or "+00:00"
    tz = "+00:00" if tz == "Z" else (tz[:3] + ":" + tz[3:] if len(tz) == 5 else tz)
    try:
        return datetime.fromisoformat("%s.%s%s" % (base, (frac + "000000")[:6], tz)).timestamp()
    except Exception:
        return None


# ---------------------------------------------------------------- vault

def vault_path(key):
    return os.path.join(VAULT, re.sub(r"[^A-Za-z0-9_.-]", "_", key) + ".json")


def vault_load_all():
    out = {}
    for n in os.listdir(VAULT):
        if n.endswith(".json"):
            v = read_json(os.path.join(VAULT, n))
            if v and v.get("key"):
                out[v["key"]] = v
    return out


def vault_save(v):
    write_json(vault_path(v["key"]), v)


def digest(tok):
    return hashlib.sha256(tok.encode()).hexdigest()


# ---------------------------------------------------------------- live credential discovery

_profile_cache = {}
_backoff = {}  # account key -> (retry_at, consecutive 429s)
_renew_tried = {}  # keychain service or Gemini source -> last renewal attempt
_gemini_renewed = {}  # Gemini email -> (access token, expiry) renewed by renew_gemini
RENEW_RETRY = 1800  # a login is asked to renew at most every 30 min
CLAUDE_BINS = ["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
T3_SETTINGS = os.path.join(HOME, ".t3", "userdata", "settings.json")


def claude_services():
    try:
        dump = subprocess.run(["security", "dump-keychain"], capture_output=True,
                              text=True, timeout=30).stdout
    except Exception:
        dump = ""
    svcs = set(re.findall(r'"svce"<blob>="(Claude Code-credentials[^"]*)"', dump))
    return sorted(svcs) or ["Claude Code-credentials"]


def claude_item(svc):
    r = subprocess.run(["security", "find-generic-password", "-s", svc, "-w"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return None
    try:
        o = json.loads(r.stdout).get("claudeAiOauth") or {}
    except Exception:
        return None
    return o if o.get("accessToken") else None


def claude_config_dirs():
    """Keychain service -> the Claude config dir whose login it holds; None is ~/.claude,
    whose item has no suffix. Claude Code names any other dir's item 'Claude
    Code-credentials-' + the first 8 hex digits of sha256(dir). The dirs are T3 Code's
    Claude accounts (each one's homePath) and any ~/.claude-* folder."""
    dirs = set(glob.glob(os.path.join(HOME, ".claude-*")))
    t3 = (read_json(T3_SETTINGS) or {}).get("providerInstances") or {}
    for inst in (t3.values() if isinstance(t3, dict) else []):
        home = isinstance(inst, dict) and inst.get("driver") == "claudeAgent" and \
            (inst.get("config") or {}).get("homePath")
        if isinstance(home, str) and home:
            dirs.add(os.path.abspath(os.path.expanduser(home)))
    out = {"Claude Code-credentials": None}
    for d in dirs:
        if os.path.isdir(d):
            out["Claude Code-credentials-" + digest(d)[:8]] = d
    return out


def claude_bin():
    for b in CLAUDE_BINS:
        b = os.path.expanduser(b)
        if os.access(b, os.X_OK):
            return b
    return None


def renew_claude(config_dir):
    """Has Claude Code renew its own expired login, the way T3 Code's provider check does:
    start it for that account, ask only for the account's usage, and let it exit. No
    message is sent, so it uses none of the plan, and Claude Code saves the new login
    itself. The collector still never writes a login."""
    exe = claude_bin()
    if not exe:
        log("can't renew Claude logins: claude not found in", CLAUDE_BINS)
        return
    env = dict(os.environ, ENABLE_CLAUDEAI_MCP_SERVERS="false", CLAUDE_CODE_AUTO_CONNECT_IDE="0",
               CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL="1")
    env.pop("CLAUDE_CONFIG_DIR", None)
    if config_dir:
        env["CLAUDE_CONFIG_DIR"] = config_dir
    reqs = "".join(json.dumps({"type": "control_request", "request_id": rid, "request": req}) + "\n"
                   for rid, req in (("init", {"subtype": "initialize"}),
                                    ("usage", {"subtype": "get_usage", "skip_behaviors": True})))
    try:
        subprocess.run([exe, "-p", "--output-format", "stream-json", "--verbose",
                        "--input-format", "stream-json", "--no-session-persistence",
                        "--settings", '{"disableAllHooks":true}',
                        "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}'],
                       input=reqs, capture_output=True, text=True, timeout=60, env=env, cwd=BASE)
    except Exception as e:
        log("renewing Claude login failed for", config_dir or "~/.claude", e)


def plan_name(org_type, tier):
    m = re.search(r"(\d+x)", tier or "")
    name = (org_type or "").replace("claude_", "").replace("_", " ").title()
    return (name + (" " + m.group(1) if m else "")).strip() or None


def claude_live(vault):
    """Returns (found, unidentified). An unidentified live login is one whose
    account could not be resolved; while one exists, nothing is marked logged out."""
    found, unidentified = [], 0
    # Hashed refresh token -> account: each account's current token and those of every
    # place it's logged in (cycle's `sources`). An idle place's expired token can't be
    # identified by a profile call, so it has to be recognized here.
    by_refresh = {}
    for v in vault.values():
        if v.get("provider") == "claude":
            for d in list((v.get("sources") or {}).values()) + \
                    ([digest(v["refresh"])] if v.get("refresh") else []):
                by_refresh[d] = v
    items = {}
    for svc in claude_services():
        o = claude_item(svc)
        if o:
            items[svc] = o
    # A login nothing has used for hours (a T3 Code account, ~/.claude overnight) has
    # expired: have Claude Code renew it, all at once, then read it again.
    dirs = claude_config_dirs()
    due = [s for s, o in items.items() if s in dirs and
           (o.get("expiresAt") or 0) / 1000.0 < now() + 120 and
           now() - _renew_tried.get(s, 0) > RENEW_RETRY]
    for s in due:
        _renew_tried[s] = now()
    threads = [threading.Thread(target=renew_claude, args=(dirs[s],)) for s in due]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    for s in due:
        items[s] = claude_item(s) or items[s]
        ok = (items[s].get("expiresAt") or 0) / 1000.0 > now() + 120
        log("renewed Claude login" if ok else "couldn't renew Claude login", "in",
            dirs[s] or "~/.claude")
    for svc, o in items.items():
        h = digest(o["accessToken"])
        prof = _profile_cache.get(h)
        known = o.get("refreshToken") and by_refresh.get(digest(o["refreshToken"]))
        if prof is None and known:
            prof = {"uuid": known["key"].split(":", 1)[1], "email": known.get("email"),
                    "plan": known.get("plan")}
        if prof is None:
            try:
                p = http(CLAUDE_PROFILE, o["accessToken"],
                         headers={"anthropic-beta": "oauth-2025-04-20"})
                acct, org = p.get("account", {}), p.get("organization", {})
                prof = {"uuid": acct.get("uuid"), "email": acct.get("email"),
                        "plan": plan_name(org.get("organization_type"), org.get("rate_limit_tier"))
                        or o.get("subscriptionType")}
                _profile_cache[h] = prof
            except Exception as e:
                log("claude profile failed for", svc, e)
                unidentified += 1
                continue
        found.append({
            "key": "claude:" + prof["uuid"], "provider": "claude", "email": prof["email"],
            "plan": prof["plan"], "source": "keychain:" + svc,
            "access": o["accessToken"], "refresh": o.get("refreshToken"),
            "expires": (o.get("expiresAt") or 0) / 1000.0,
        })
    return found, unidentified


def codex_live(cfg):
    homes = list(cfg["codex_homes"])
    if os.environ.get("CODEX_HOME"):
        homes.append(os.environ["CODEX_HOME"])
    found = []
    for home in dict.fromkeys(os.path.expanduser(h) for h in homes):
        a = read_json(os.path.join(home, "auth.json"))
        t = (a or {}).get("tokens") or {}
        if not t.get("access_token"):
            continue
        idc = jwt_claims(t.get("id_token", ""))
        auth = idc.get("https://api.openai.com/auth", {})
        acct = t.get("account_id") or auth.get("chatgpt_account_id")
        found.append({
            "key": "codex:%s:%s" % (acct, idc.get("email")), "provider": "codex",
            "email": idc.get("email"), "plan": auth.get("chatgpt_plan_type"),
            "account_id": acct, "source": "file:" + home,
            "access": t["access_token"], "refresh": t.get("refresh_token"),
            "expires": jwt_claims(t["access_token"]).get("exp", 0),
        })
    return found


def antigravity_bin():
    """T3 Code's managed Antigravity (the release its active.json names), else one on disk."""
    for act in glob.glob(os.path.join(HOME, ".t3", "tools", "antigravity-acp", "*", "active.json")):
        rel = str((read_json(act) or {}).get("releaseId") or "")
        exe = os.path.join(os.path.dirname(act), "versions", rel, "antigravity")
        if re.fullmatch(r"[0-9a-f]+", rel) and os.access(exe, os.X_OK):
            return exe
    for b in ("/opt/homebrew/bin/antigravity", "/usr/local/bin/antigravity", "~/.local/bin/antigravity"):
        b = os.path.expanduser(b)
        if os.access(b, os.X_OK):
            return b
    return None


def acp_session(exe, gemini_dir, app_dir):
    """Starts `antigravity acp` on gemini_dir and opens a session, the way T3 Code does,
    then lets it exit. No prompt is sent. Each request waits for its reply: closing stdin
    early cancels Antigravity's sign-in. True if the session opened."""
    env = dict(os.environ, AGY_CLI_FORCE_FILE_TOKEN_STORAGE="1")  # never the shared keychain item
    p = subprocess.Popen([exe, "acp", "--gemini-dir", gemini_dir, "--app-data-dir", app_dir,
                          "--disable-telemetry"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, env=env, cwd=gemini_dir)
    lines = queue.Queue()
    threading.Thread(target=lambda: [lines.put(l) for l in p.stdout], daemon=True).start()
    opened = False
    try:
        for rid, method, params in ((1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}}),
                                    (2, "session/new", {"cwd": gemini_dir, "mcpServers": []})):
            p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method,
                                      "params": params}) + "\n")
            p.stdin.flush()
            end = now() + 30
            reply = None
            while reply is None and now() < end:
                try:
                    o = json.loads(lines.get(timeout=max(0.1, end - now())))
                except queue.Empty:
                    break
                except ValueError:
                    continue
                if o.get("id") == rid:
                    reply = o
            if not reply or "error" in reply:
                break
            opened = rid == 2
    finally:
        try:
            p.stdin.close()
            p.wait(10)
        except Exception:
            p.kill()
            p.wait()
    return opened


def renew_gemini(path):
    """Has Antigravity renew an expired Google sign-in in a private copy: the file goes
    into a scratch folder, Antigravity opens a session there (no prompt), and the renewed
    token is read back before the folder is deleted. The live file, T3 Code's profile and
    its chats are never touched; Google sign-ins don't rotate, so the live one keeps
    working. Returns (access_token, expiry) or None."""
    exe = antigravity_bin()
    if not exe:
        log("can't renew Gemini sign-ins: Antigravity not found")
        return None
    app_dir = os.path.basename(os.path.dirname(path))
    tmp = tempfile.mkdtemp(prefix="gemini-renew-", dir=BASE)  # 0700
    try:
        os.makedirs(os.path.join(tmp, app_dir))
        for name in (os.path.basename(path), "settings.json"):
            src = os.path.join(os.path.dirname(path), name)
            if os.path.isfile(src):
                shutil.copyfile(src, os.path.join(tmp, app_dir, name))
                os.chmod(os.path.join(tmp, app_dir, name), 0o600)
        acp_session(exe, tmp, app_dir)
        t = (read_json(os.path.join(tmp, app_dir, os.path.basename(path))) or {}).get("token") or {}
        exp = parse_iso(t.get("expiry") or "") or 0
        return (t["access_token"], exp) if t.get("access_token") and exp > now() + 120 else None
    except Exception as e:
        log("renewing Gemini sign-in failed for", path, e)
        return None
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def gemini_live(cfg):
    """Antigravity's Google sign-in (what T3 Code uses). The file holds a short-lived
    access token that Antigravity renews while it runs. An account nothing has used for
    an hour has an expired one: renew_gemini gets a fresh token for the widget without
    touching the file (we can't renew it ourselves: the OAuth client secret isn't in it)."""
    best = {}
    for pat in cfg["gemini_tokens"]:
        for path in glob.glob(os.path.expanduser(pat)):
            d = read_json(path) or {}
            t = d.get("token") or {}
            email = d.get("id_token_email")
            if not t.get("access_token") or not email:
                continue
            exp = parse_iso(t.get("expiry") or "") or 0
            if email in best and best[email]["expires"] >= exp:
                continue
            best[email] = {
                "key": "gemini:" + email, "provider": "gemini", "email": email,
                "plan": "Antigravity", "source": "file:" + path,
                "access": t["access_token"], "refresh": None, "expires": exp,
            }
    stale = [g for g in best.values() if g["expires"] < now() + 120]
    due = [g for g in stale if (_gemini_renewed.get(g["email"]) or (0, 0))[1] < now() + 120 and
           now() - _renew_tried.get(g["source"], 0) > RENEW_RETRY]
    for g in due:
        _renew_tried[g["source"]] = now()

    def renew(g):
        got = renew_gemini(g["source"][len("file:"):])
        if got:
            _gemini_renewed[g["email"]] = got
        log("renewed Gemini sign-in" if got else "couldn't renew Gemini sign-in", "for", g["email"])
    threads = [threading.Thread(target=renew, args=(g,)) for g in due]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    for g in stale:
        got = _gemini_renewed.get(g["email"])
        if got and got[1] > now() + 120:
            g["access"], g["expires"] = got
    return list(best.values())


# ---------------------------------------------------------------- refresh (vault copies only)

def refresh(v):
    if v["provider"] == "gemini":
        raise RuntimeError("Antigravity sign-in expired; open Antigravity or T3 Code to renew")
    if not v.get("refresh"):
        raise RuntimeError("no refresh token")
    if v.get("dead"):
        raise RuntimeError("login revoked; log into this account again")
    try:
        _refresh(v)
    except urllib.error.HTTPError as e:
        if e.code in (400, 401, 403):
            # Never retry a rejected refresh token: repeated reuse can revoke the
            # whole login family. Cleared when the account is seen live again.
            v["dead"] = True
            vault_save(v)
        raise


def _refresh(v):
    if v["provider"] == "claude":
        r = http(CLAUDE_TOKEN, body={"grant_type": "refresh_token",
                                     "refresh_token": v["refresh"], "client_id": CLAUDE_CLIENT})
        v["access"] = r["access_token"]
        v["refresh"] = r.get("refresh_token") or v["refresh"]
        v["expires"] = now() + int(r.get("expires_in", 3600))
    else:
        r = http(CODEX_TOKEN, body={"client_id": CODEX_CLIENT, "grant_type": "refresh_token",
                                    "refresh_token": v["refresh"], "scope": "openid profile email"})
        v["access"] = r["access_token"]
        v["refresh"] = r.get("refresh_token") or v["refresh"]
        v["expires"] = jwt_claims(v["access"]).get("exp", now() + 3600)
    v["refreshed_at"] = now()
    vault_save(v)
    log("refreshed vault token for", v["email"])


# ---------------------------------------------------------------- usage fetch + normalize

def win_label(seconds):
    return {18000: "5h", 86400: "Day", 604800: "Week"}.get(seconds, "%dh" % round(seconds / 3600))


def fetch_claude(v):
    d = http(CLAUDE_USAGE, v["access"], headers={"anthropic-beta": "oauth-2025-04-20"})
    wins = []
    for l in d.get("limits") or []:
        if l.get("scope"):
            continue  # per-model sub-limits (e.g. "Fable") aren't shown
        label = {"session": "5h", "weekly_all": "Week"}.get(l.get("kind"), l.get("kind"))
        if any(w["label"] == label for w in wins):
            continue
        wins.append({"label": label, "pct": float(l.get("percent") or 0),
                     "resets_at": parse_iso(l.get("resets_at") or "")})
    if not wins:
        for k, label in (("five_hour", "5h"), ("seven_day", "Week")):
            w = d.get(k)
            if w and w.get("utilization") is not None:
                wins.append({"label": label, "pct": float(w["utilization"]),
                             "resets_at": parse_iso(w.get("resets_at") or "")})
    return wins, {}


def fetch_codex(v):
    d = http(CODEX_USAGE, v["access"], headers={"ChatGPT-Account-Id": v.get("account_id") or ""})
    wins = []
    rl = d.get("rate_limit") or {}
    for k in ("primary_window", "secondary_window"):
        w = rl.get(k)
        if w:
            wins.append({"label": win_label(w.get("limit_window_seconds") or 0),
                         "pct": float(w.get("used_percent") or 0), "resets_at": w.get("reset_at")})
    wins.sort(key=lambda w: w["label"] != "5h")
    extra = {}
    cr = d.get("credits") or {}
    if cr.get("has_credits") and cr.get("balance") is not None:
        extra["credits"] = round(float(cr["balance"]))
    if rl.get("limit_reached"):
        extra["limited"] = True
    return wins, extra


def fetch_gemini(v):
    """Gemini model-group 5h + weekly quota, the same call T3 Code makes. Per window the
    first endpoint that reports it wins (daily first: the other one reports unused defaults)."""
    seen = {}
    last_err = None
    for ep in GEMINI_ENDPOINTS:
        try:
            d = http(ep + "/v1internal:retrieveUserQuotaSummary", v["access"], body={},
                     headers={"User-Agent": GEMINI_UA})
        except urllib.error.HTTPError as e:
            last_err = e
            continue
        groups = d.get("groups") or [{"buckets": d.get("buckets")}]
        for g in groups:
            for b in g.get("buckets") or []:
                label = {"gemini-5h": "5h", "gemini-weekly": "Week"}.get(b.get("bucketId"))
                if not label or b.get("disabled") or label in seen or b.get("remainingFraction") is None:
                    continue
                seen[label] = {"label": label,
                               "pct": round((1 - max(0.0, min(1.0, float(b["remainingFraction"])))) * 100, 1),
                               "resets_at": parse_iso(b.get("resetTime") or "")}
    if not seen and last_err:
        raise last_err
    return sorted(seen.values(), key=lambda w: w["label"] != "5h"), {}


def poll(v):
    """Fetch usage for one vault entry. Returns an account record (no tokens)."""
    rec = {"key": v["key"], "provider": v["provider"], "email": v.get("email"),
           "plan": v.get("plan"), "host": HOST, "active_here": v.get("active", False)}
    fetch = {"claude": fetch_claude, "gemini": fetch_gemini}.get(v["provider"], fetch_codex)
    try:
        if v.get("expires", 0) < now() + 120:
            if v.get("active"):
                if v["provider"] == "gemini":
                    raise RuntimeError("Antigravity sign-in expired; open Antigravity or T3 Code on %s" % HOST)
                raise RuntimeError("login expired; run %s on %s to renew" % (v["provider"], HOST))
            refresh(v)
        try:
            wins, extra = fetch(v)
        except urllib.error.HTTPError as e:
            if e.code == 401 and not v.get("active"):
                refresh(v)
                wins, extra = fetch(v)
            else:
                raise
        rec.update(windows=wins, fetched_at=now(), error=None, **extra)
    except urllib.error.HTTPError as e:
        rec["error"] = "HTTP %d" % e.code
        if e.code == 429:
            rec["error"] = "rate limited, retrying"
            try:
                rec["retry_after"] = int(e.headers.get("Retry-After") or 0)
            except ValueError:
                rec["retry_after"] = 0
        if e.code in (400, 401) and not v.get("active"):
            rec["error"] = "login revoked; log into this account again"
    except Exception as e:
        rec["error"] = str(e)[:120]
    return rec


# ---------------------------------------------------------------- history

def db():
    c = sqlite3.connect(DB)
    c.execute("CREATE TABLE IF NOT EXISTS samples (ts REAL, key TEXT, label TEXT, pct REAL,"
              " PRIMARY KEY (key, label, ts))")
    return c


def record_history(c, rec):
    for w in rec.get("windows", []):
        c.execute("INSERT OR IGNORE INTO samples VALUES (?,?,?,?)",
                  (rec["fetched_at"], rec["key"], w["label"], w["pct"]))


def history(c, key, label, days=7, points=56):
    since = now() - days * 86400
    rows = c.execute("SELECT ts, pct FROM samples WHERE key=? AND label=? AND ts>? ORDER BY ts",
                     (key, label, since)).fetchall()
    step = days * 86400 / points
    buckets = {}
    for ts, pct in rows:
        buckets[int((ts - since) // step)] = pct
    return [[round(since + i * step), buckets[i]] for i in sorted(buckets)]


# ---------------------------------------------------------------- peers + server

def pull_peers(cfg):
    """Fetches every peer in parallel, so one dead address doesn't stall the cycle."""
    got = []
    threads = [threading.Thread(target=pull_peer, args=(cfg, url, got)) for url in cfg["peers"]]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    for gone in set(peer_status) - set(cfg["peers"]):
        peer_status.pop(gone, None)
    return got


def pull_peer(cfg, url, got):
    u = url.rstrip("/")
    if not u.startswith("http"):
        u = "http://" + u
    if not re.search(r":\d+$", u.split("//", 1)[1]):
        u += ":%d" % cfg["port"]
    try:
        d = http(u + "/usage.json", headers={"X-AIUsage-Key": cfg["peer_key"]}, timeout=8)
        got.extend(d.get("accounts", {}).values())
        peer_status[url] = {"ok": True, "error": None, "at": now(), "host": d.get("host"),
                            "accounts": len(d.get("accounts", {}))}
    except Exception as e:
        log("peer", url, "failed:", e)
        msg = str(e)
        if isinstance(e, urllib.error.HTTPError) and e.code == 403:
            msg = "rejected: shared key doesn't match, or sharing is off there"
        elif "refused" in msg.lower():
            msg = "connection refused: collector not running there"
        elif "timed out" in msg.lower():
            msg = "timed out: wrong address or firewall"
        peer_status[url] = {"ok": False, "error": msg[:120], "at": now(), "host": None,
                            "accounts": 0}


def config_state():
    cfg = current["cfg"]
    with lock:
        accts = [{"key": k, "provider": r.get("provider"), "email": r.get("email"),
                  "host": r.get("host"), "label": r.get("label")}
                 for k, r in served["accounts"].items()]
    vault = vault_load_all()
    for k in cfg["hidden"]:
        if not any(a["key"] == k for a in accts):
            accts.append({"key": k, "provider": k.split(":")[0],
                          "email": (vault.get(k) or {}).get("email"),
                          "host": None, "label": cfg["labels"].get(k)})
    shown = {k: cfg[k] for k in EDITABLE}
    if mqttpub:
        shown["mqtt"] = mqttpub.normalize(cfg["mqtt"])  # every field present for the app
    return {"host": HOST, "port": cfg["port"], "addresses": lan_addresses(),
            "config": shown, "peer_status": dict(peer_status), "accounts": accts,
            "mqtt_status": publisher.status() if publisher else
            {"state": "unavailable", "error": MQTT_PROBLEM, "since": None,
             "published_at": None, "device": None}}


def lan_addresses():
    out = []
    for iface in ("en0", "en1", "en2", "en3", "en4", "en5", "en6", "en7", "en8"):
        r = subprocess.run(["ipconfig", "getifaddr", iface], capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip():
            out.append(r.stdout.strip())
    return out


class Handler(BaseHTTPRequestHandler):
    def loopback(self):
        return self.client_address[0] == "127.0.0.1"

    def reply(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?")[0]
        cfg = current["cfg"]
        if path == "/config" and self.loopback():
            self.reply(config_state())
            return
        if path != "/usage.json":
            self.send_error(404)
            return
        # The widget reads from loopback; other Macs need sharing on (and the key, if set).
        if not self.loopback():
            if not cfg["serve"] or \
                    (cfg["peer_key"] and self.headers.get("X-AIUsage-Key") != cfg["peer_key"]):
                self.send_error(403)
                return
        with lock:
            self.reply(served)

    def do_POST(self):
        path = self.path.split("?")[0]
        if path not in ("/config", "/refresh") or not self.loopback():
            self.send_error(404)
            return
        if path == "/refresh":
            self.reply(request_refresh())
            return
        try:
            n = int(self.headers.get("Content-Length") or 0)
            changes = json.loads(self.rfile.read(n).decode() or "{}")
            err = update_config(changes) if isinstance(changes, dict) else "expected an object"
        except Exception as e:
            err = str(e)
        if err:
            self.reply({"error": err}, 400)
        else:
            self.reply(config_state())

    def log_message(self, *a):
        pass


def request_refresh():
    """The widget's refresh button: run a cycle now and wait for it, so the widget's
    reload right after the tap shows the result. It costs no extra API calls when
    tapped repeatedly: an early cycle skips accounts read in the last MANUAL_MIN_AGE
    seconds and accounts waiting out a 429."""
    t0 = now()
    with cycle_done:
        start = cycles[0]
        wake.set()
        finished = cycle_done.wait_for(lambda: cycles[0] > start, timeout=REFRESH_WAIT)
    log("refresh: %s in %.1fs" % ("done" if finished else "still running", now() - t0))
    with lock:
        return {"ok": True, "finished": bool(finished), "updated_at": served["updated_at"]}


def start_server(cfg):
    """Listens on all interfaces; requests from other Macs are refused unless sharing is on."""
    srv = ThreadingHTTPServer(("0.0.0.0", cfg["port"]), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    log("serving on port %d" % cfg["port"])


# ---------------------------------------------------------------- main loop

def cycle(cfg, c, last, early=False):
    vault = vault_load_all()
    live, unsure = [], set()
    try:
        found, unidentified = claude_live(vault)
        live.extend(found)
        if unidentified:
            unsure.add("claude")
    except Exception as e:
        log("claude discovery error:", e)
        unsure.add("claude")
    try:
        live.extend(codex_live(cfg))
    except Exception as e:
        log("codex discovery error:", e)
        unsure.add("codex")
    try:
        live.extend(gemini_live(cfg))
    except Exception as e:
        log("gemini discovery error:", e)
        unsure.add("gemini")
    live_keys = {l["key"] for l in live}
    live_refresh = {l["refresh"] for l in live if l.get("refresh")}
    # One account can be logged in in two places (~/.claude and a CLAUDE_CONFIG_DIR keep
    # separate keychain items). Its freshest login is used: the idle place's expired token
    # would otherwise mark an account that is in use as expired.
    newest = {}
    for l in live:
        if l["key"] not in newest or l["expires"] > newest[l["key"]]["expires"]:
            newest[l["key"]] = l
    for k, l in newest.items():
        v = vault.get(k, {})
        if not v.get("active"):
            log("captured login:", l["email"], "from", l["source"])
        v.update(l)
        # Every place's refresh token, hashed, so claude_live still knows whose the idle copy is.
        v.setdefault("sources", {}).update(
            (c["source"], digest(c["refresh"])) for c in live if c["key"] == k and c.get("refresh"))
        v.pop("dead", None)
        v["active"] = True
        v["captured_at"] = now()
        vault[k] = v
        vault_save(v)
    for k, v in vault.items():
        if v.get("refresh") in live_refresh:
            # Same token family as a live login: never refresh it ourselves.
            v["active"] = True
        elif k not in live_keys and v.get("active") and v["provider"] not in unsure:
            v["active"] = False
            vault_save(v)
            log("now logged out here, vault keeps it alive:", v["email"])

    accounts = {k: r for k, r in last.items() if k not in cfg["hidden"]}
    for k, v in vault.items():
        if k in cfg["hidden"]:
            continue
        retry_at, strikes = _backoff.get(k, (0, 0))
        if now() < retry_at and k in accounts:
            continue
        if now() - (accounts.get(k, {}).get("fetched_at") or 0) < (MANUAL_MIN_AGE if early else 60) and \
                accounts[k].get("host") == HOST:
            continue  # woken early (refresh tap, config change): don't re-poll a fresh reading
        rec = poll(v)
        if "retry_after" in rec:
            # Honor Retry-After, doubling from the poll interval on repeated 429s.
            strikes += 1
            wait = min(3600, max(rec.pop("retry_after"),
                                 cfg["interval_seconds"] * 2 ** (strikes - 1)))
            _backoff[k] = (now() + wait, strikes)
            log("rate limited:", v.get("email"), "retry in %ds" % wait)
            if accounts.get(k, {}).get("windows"):
                # Keep the last good reading (the widget marks it old). A 429 means the
                # login works, so any earlier error on the card no longer applies.
                accounts[k] = dict(accounts[k], error=None)
                continue
        else:
            _backoff.pop(k, None)
        if rec.get("error") and k in accounts and accounts[k].get("windows"):
            prev = dict(accounts[k])
            prev["error"] = rec["error"]
            rec = prev
        elif rec.get("fetched_at"):
            record_history(c, rec)
        accounts[k] = rec

    for rec in pull_peers(cfg):
        k = rec.get("key")
        if not k or k in cfg["hidden"] or not rec.get("windows"):
            continue
        rec.pop("history", None)
        mine = accounts.get(k)
        # A fresh local reading beats a peer's slightly newer copy of the same account,
        # so the card doesn't flip between local and remote every cycle.
        lead = cfg["interval_seconds"] if mine and mine.get("host") == HOST and \
            not mine.get("error") else 0
        if not mine or not mine.get("windows") or \
                (rec.get("fetched_at") or 0) > (mine.get("fetched_at") or 0) + lead:
            accounts[k] = rec
            record_history(c, rec)
    c.commit()

    for k, rec in accounts.items():
        rec["label"] = cfg["labels"].get(k) or cfg["labels"].get(rec.get("email") or "")
        rec["history"] = {w["label"]: history(c, k, w["label"]) for w in rec.get("windows", [])}
    return accounts


def publish_accounts(accounts):
    """Phone feed: every account the widget shows, other Macs' included, so one Mac
    carries the whole picture. Turn it on for one Mac only: a second Mac sharing the
    same accounts would show each of them twice."""
    if not publisher:
        return
    try:
        publisher.publish(accounts)
    except Exception as e:
        log("mqtt publish error:", e)


def main():
    global publisher
    for d in (BASE, VAULT):
        os.makedirs(d, exist_ok=True)
    os.chmod(VAULT, 0o700)
    for d in glob.glob(os.path.join(BASE, "gemini-renew-*")):  # left by a crash mid-renewal
        shutil.rmtree(d, ignore_errors=True)
    if mqttpub:
        publisher = mqttpub.Publisher(HOST, log, os.path.join(BASE, "mqtt-published.json"))
    else:
        log("mqtt off:", MQTT_PROBLEM)
    cfg = current["cfg"] = load_config()
    last = (read_json(OUT, {}) or {}).get("accounts") or {}
    served["accounts"] = json.loads(json.dumps(last))  # previous run's data until cycle 1 ends
    try:
        start_server(cfg)
    except OSError as e:
        log("server failed:", e)
    c = db()
    once = "--once" in sys.argv
    early = False
    while True:
        cfg = current["cfg"] = load_config()
        if publisher:
            publisher.configure(cfg.get("mqtt"), cfg.get("mqtt_prefix"))
        try:
            last = cycle(cfg, c, last, early)
            write_json(OUT, {"host": HOST, "updated_at": now(), "accounts": last}, 0o644)
            snapshot = json.loads(json.dumps(last))  # cycle() mutates records later
            with lock:
                served["updated_at"] = now()
                served["accounts"] = snapshot
            publish_accounts(snapshot)
        except Exception as e:
            log("cycle error:", e)
        with cycle_done:
            cycles[0] += 1
            cycle_done.notify_all()
        if once:
            if publisher:
                publisher.close()  # flushes the queue and says "offline" before exiting
            return
        early = wake.wait(max(60, int(cfg["interval_seconds"])))  # True: woken, not timed out
        wake.clear()


if __name__ == "__main__":
    main()
