"""Optional MQTT publishing for the AI Usage collector (README: "Phone (MQTT)").

Sends the accounts the widget shows (other Macs' included) to an MQTT broker,
with Home Assistant discovery, so the widget's numbers can be read on a phone.
Usage numbers only: tokens never leave the collector.

Topics:
  <prefix>/<device>/status                             online | offline (retained; offline = Last Will)
  <prefix>/<device>/aiusage/<account>/state            flat JSON (retained)
  homeassistant/<component>/<device>/<object>/config   HA discovery (retained)
<device> is the MQTT username, so a broker ACL can let each Mac write only under its
own name. <prefix> is config.json's top-level "mqtt_prefix" (default "aiusage"); it
also starts every Home Assistant unique_id, so changing it creates new entities.
"""
import hashlib
import json
import os
import re
import threading
import time
import urllib.parse
from datetime import datetime, timezone

import paho.mqtt.client as mqtt

FIELDS = {"enabled": bool, "url": str, "username": str, "password": str,
          "access_id": str, "access_secret": str}
DEFAULTS = {"enabled": False, "url": "", "username": "", "password": "",
            "access_id": "", "access_secret": ""}
SCHEMES = {"mqtt": (1883, "tcp", False), "mqtts": (8883, "tcp", True),
           "ws": (80, "websockets", False), "wss": (443, "websockets", True)}
NAME_OK = re.compile(r"^[A-Za-z0-9_-]+$")
DEFAULT_PREFIX = "aiusage"
# Every account gets these windows, so one that comes and goes (the 5-hour window
# only exists during a session) keeps its entity and history.
ALWAYS = ("5h", "Week")
ORIGIN = {"name": "ai-usage-collector"}
# provider -> (product, manufacturer) on the account's Home Assistant device. A provider
# not listed shows its own name, never another product's.
PRODUCTS = {"claude": ("Claude", "Anthropic"), "codex": ("Codex", "OpenAI"),
            "gemini": ("Gemini", "Google")}


# ---------------------------------------------------------------- settings

def normalize(s):
    out = dict(DEFAULTS)
    if isinstance(s, dict):
        out.update({k: v for k, v in s.items() if k in FIELDS and isinstance(v, FIELDS[k])})
    out["url"] = out["url"].strip()
    out["username"] = out["username"].strip()
    return out


def clean_prefix(p):
    """The first topic segment (config.json "mqtt_prefix"). Unset or not topic-safe
    falls back to the default."""
    p = (p if isinstance(p, str) else "").strip().strip("/")
    return p if NAME_OK.match(p) else DEFAULT_PREFIX


def parse_url(url):
    u = urllib.parse.urlsplit(url or "")
    if u.scheme not in SCHEMES or not u.hostname:
        raise ValueError("broker URL must look like mqtt://homeassistant.local:1883 or wss://mqtt.example.com")
    port, transport, tls = SCHEMES[u.scheme]
    try:
        port = u.port or port
    except ValueError:
        raise ValueError("bad port in the broker URL")
    return {"host": u.hostname, "port": port, "transport": transport, "tls": tls,
            "path": u.path or "/"}


def validate(s):
    """Error string for settings sent by the app, or None."""
    if not isinstance(s, dict):
        return "mqtt settings must be an object"
    for k, v in s.items():
        if k not in FIELDS:
            return "unknown mqtt setting: %s" % k
        if not isinstance(v, FIELDS[k]):
            return "bad value for mqtt %s" % k
    s = normalize(s)
    if not s["enabled"]:
        return None
    try:
        parse_url(s["url"])
    except ValueError as e:
        return str(e)
    if not NAME_OK.match(s["username"]):
        return "MQTT username: letters, digits, - and _ only (it names this Mac's topics)"
    if bool(s["access_id"]) != bool(s["access_secret"]):
        return "enter both the Access client ID and secret, or neither"
    if s["access_id"] and not s["url"].startswith(("ws://", "wss://")):
        return "Cloudflare Access needs a ws:// or wss:// broker URL"
    return None


# ---------------------------------------------------------------- payloads

def iso(ts):
    try:
        return datetime.fromtimestamp(float(ts), timezone.utc).isoformat(timespec="seconds") if ts else None
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def window_key(label):
    return re.sub(r"[^a-z0-9]+", "_", str(label).lower()).strip("_") or "window"


def account_id(rec):
    """Short, stable, topic-safe id: provider + hash of the collector's account key."""
    return "%s_%s" % (window_key(rec.get("provider") or "account"),
                      hashlib.sha1(rec["key"].encode()).hexdigest()[:8])


def is_window_topic(aid, topic):
    """True for a window sensor's discovery topic (.../<aid>_pct_<w>/config or
    .../<aid>_resets_<w>/config)."""
    if not topic.endswith("/config"):
        return False
    return topic.split("/")[-2][len(aid) + 1:].startswith(("pct_", "resets_"))


def pretty_plan(raw):
    """Same as Usage.prettyPlan in the app: "default_claude_max_20x" -> "Max 20x"."""
    s = (raw or "").replace("default_claude_", "").replace("_", " ")
    return (s[:1].upper() + s[1:]) or None


def display_name(rec):
    return rec.get("label") or rec.get("email") or rec["key"]


def flat_state(rec):
    st = {"account": rec["key"], "provider": rec.get("provider"), "email": rec.get("email"),
          "name": display_name(rec), "plan": pretty_plan(rec.get("plan")),
          "host": rec.get("host"), "fetched_at": iso(rec.get("fetched_at")),
          "error": rec.get("error"), "credits": rec.get("credits"),
          "limited": bool(rec.get("limited"))}
    for w in rec.get("windows") or []:
        k = window_key(w.get("label"))
        st["pct_" + k] = w.get("pct")
        st["resets_" + k] = iso(w.get("resets_at"))
    return st


def entity_key(dev):
    return re.sub(r"[^a-z0-9]+", "_", dev.lower()).strip("_")


def collector_discovery(prefix, dev, host):
    return {"homeassistant/binary_sensor/%s/collector_online/config" % dev: {
        "name": "Online", "unique_id": "%s_%s_collector_online" % (prefix, dev),
        "default_entity_id": "binary_sensor.ai_collector_%s_online" % entity_key(dev),
        "state_topic": "%s/%s/status" % (prefix, dev), "payload_on": "online", "payload_off": "offline",
        "device_class": "connectivity",
        "device": {"identifiers": ["%s_%s_collector" % (prefix, dev)],
                   "name": "AI Usage collector (%s)" % host,
                   "manufacturer": "AI Usage", "model": "ai-usage collector"},
        "origin": ORIGIN}}


def account_discovery(prefix, dev, rec, state_topic):
    """Config topic -> payload for one account's sensors. Entity ids are fixed
    (sensor.ai_<account>_<metric>), so dashboards and alerts can rely on them
    whatever the account is named."""
    aid = account_id(rec)
    provider = rec.get("provider") or "account"
    product, maker = PRODUCTS.get(provider, (provider.capitalize(), None))
    device = {"identifiers": ["%s_%s_%s" % (prefix, dev, aid)],
              "name": "%s (%s)" % (display_name(rec), product),
              "model": " ".join(x for x in (product, pretty_plan(rec.get("plan"))) if x),
              "via_device": "%s_%s_collector" % (prefix, dev)}
    if maker:
        device["manufacturer"] = maker
    out = {}

    def add(obj, entity, cfg):
        cfg.update(unique_id="%s_%s_%s_%s" % (prefix, dev, aid, obj), state_topic=state_topic,
                   default_entity_id="sensor.ai_%s_%s" % (aid, entity),
                   device=device, origin=ORIGIN)
        out["homeassistant/sensor/%s/%s_%s/config" % (dev, aid, obj)] = cfg

    labels = list(ALWAYS) + [w.get("label") for w in rec.get("windows") or []
                             if w.get("label") not in ALWAYS]
    for label in labels:
        k = window_key(label)
        add("pct_" + k, k + "_used",
            {"name": "%s used" % label, "unit_of_measurement": "%",
             "state_class": "measurement", "suggested_display_precision": 0,
             "icon": "mdi:gauge", "value_template": "{{ value_json.get('pct_%s') }}" % k})
        add("resets_" + k, k + "_resets",
            {"name": "%s resets" % label, "device_class": "timestamp",
             "value_template": "{{ value_json.get('resets_%s') }}" % k})
    add("plan", "plan", {"name": "Plan", "icon": "mdi:card-account-details-outline",
                         "value_template": "{{ value_json.get('plan') }}"})
    add("updated", "updated", {"name": "Updated", "device_class": "timestamp",
                               "value_template": "{{ value_json.get('fetched_at') }}"})
    add("error", "error", {"name": "Error", "icon": "mdi:alert-circle-outline",
                           "value_template": "{{ value_json.get('error') or 'OK' }}"})
    if provider == "codex":  # only Codex reports a credit balance
        add("credits", "credits", {"name": "Credits", "icon": "mdi:cash",
                                   "state_class": "measurement",
                                   "value_template": "{{ value_json.get('credits') }}"})
    return out


# ---------------------------------------------------------------- connection

class Publisher:
    """Keeps one MQTT connection open (paho reconnects on its own), so the broker
    publishes the Last Will ("offline") when this Mac sleeps or drops off."""

    def __init__(self, host, log, store_path):
        self.host, self.log, self.store_path = host, log, store_path
        self.lock = threading.RLock()
        self.client = None
        self.dev = None
        self.settings = dict(DEFAULTS)
        self.prefix = DEFAULT_PREFIX
        self.connected = False
        self.accounts = None   # accounts from the last cycle; None until the first one
        self.sent = {}         # discovery topic -> payload already sent on this connection
        self.info = {"state": "off", "error": None, "since": time.time(), "published_at": None}
        self.generation = 0    # bumped per configure(); the newest call wins

    def configure(self, settings, prefix=None):
        """Applies settings and the topic prefix; reconnects only when either changed.
        Called from the main loop and the settings server, so two calls can overlap: only
        the newest one starts a client (two clients with one client ID would kick each
        other off). Every caller passes the prefix, or the calls would flip it back and forth."""
        s = normalize(settings)
        p = clean_prefix(prefix)
        with self.lock:
            if s == self.settings and p == self.prefix and (self.client is not None or not s["enabled"]):
                return
            old, old_dev, old_prefix, was_connected = self.client, self.dev, self.prefix, self.connected
            self.client, self.dev, self.connected, self.settings, self.prefix = None, None, False, s, p
            self.generation += 1
            gen = self.generation
        if old is not None:
            self._shutdown(old, old_dev, old_prefix, was_connected)
        with self.lock:
            if gen != self.generation:
                return  # a newer configure() took over while we were shutting down
            if not s["enabled"]:
                self._set("off")
                return
            err = validate(s)
            if err:
                self._set("error", err)
                return
            try:
                self._start(s)
            except Exception as e:
                self.client = None
                self._set("error", str(e)[:160])

    def close(self):
        self.configure(None, self.prefix)

    def publish(self, accounts):
        """Called after every collector cycle with the accounts the widget shows."""
        own = {k: {f: v for f, v in r.items() if f != "history"} for k, r in accounts.items()}
        with self.lock:
            self.accounts = own
            if self.connected:
                self._publish_all()

    def status(self):
        with self.lock:
            return dict(self.info, device=self.settings["username"] if self.settings["enabled"] else None)

    # ---- internals (self.lock held unless noted)

    def _set(self, state, error=None):
        if self.info["state"] != state or self.info["error"] != error:
            self.info.update(state=state, error=error, since=time.time())

    def _start(self, s):
        u = parse_url(s["url"])
        dev = s["username"]
        c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="aiusage-" + dev,
                        transport=u["transport"], protocol=mqtt.MQTTv311)
        if u["transport"] == "websockets":
            headers = None
            if s["access_id"]:  # Cloudflare Access service token
                headers = {"CF-Access-Client-Id": s["access_id"],
                           "CF-Access-Client-Secret": s["access_secret"]}
            c.ws_set_options(path=u["path"], headers=headers)
        if u["tls"]:
            c.tls_set()
        c.username_pw_set(dev, s["password"])
        c.will_set("%s/%s/status" % (self.prefix, dev), "offline", qos=1, retain=True)
        c.reconnect_delay_set(5, 300)
        c.on_connect = self._on_connect
        c.on_disconnect = self._on_disconnect
        c.on_connect_fail = self._on_connect_fail
        self.client, self.dev, self.sent = c, dev, {}
        self._set("connecting")
        c.connect_async(u["host"], u["port"], keepalive=60)
        c.loop_start()
        self.log("mqtt: connecting to %s:%d as %s" % (u["host"], u["port"], dev))

    def _shutdown(self, c, dev, prefix, was_connected):
        """Lock NOT held: loop_stop() waits for the network thread, whose callbacks take it."""
        try:
            if was_connected:  # a clean disconnect skips the Last Will, so say it ourselves
                c.publish("%s/%s/status" % (prefix, dev), "offline", qos=1, retain=True).wait_for_publish(2)
            c.disconnect()
        except Exception:
            pass
        c.loop_stop()

    def _on_connect(self, client, userdata, flags, rc, props):
        with self.lock:
            if client is not self.client:
                return
            if rc.is_failure:
                self._set("error", "broker refused the login: %s" % rc)
                return
            self.connected = True
            self.sent = {}
            self._set("connected")
            client.publish("%s/%s/status" % (self.prefix, self.dev), "online", qos=1, retain=True)
            self._publish_all()
            self.log("mqtt: connected as", self.dev)

    def _on_disconnect(self, client, userdata, flags, rc, props):
        with self.lock:
            if client is not self.client:
                return
            was, self.connected = self.connected, False
            if was:
                self._set("connecting", "connection lost: %s" % rc)
                self.log("mqtt: connection lost:", rc)

    def _on_connect_fail(self, client, userdata):
        with self.lock:
            if client is self.client:
                self._set("error", "can't reach the broker")

    def _publish_all(self):
        c, dev = self.client, self.dev
        configs = collector_discovery(self.prefix, dev, self.host)
        states, current = {}, {}
        for rec in (self.accounts or {}).values():
            aid = account_id(rec)
            st = "%s/%s/aiusage/%s/state" % (self.prefix, dev, aid)
            acc = account_discovery(self.prefix, dev, rec, st)
            configs.update(acc)
            states[st] = flat_state(rec)
            current[aid] = sorted(acc) + [st]
        for topic, cfg in configs.items():
            body = json.dumps(cfg, sort_keys=True)
            if self.sent.get(topic) != body:
                c.publish(topic, body, qos=1, retain=True)
                self.sent[topic] = body
        for topic, st in states.items():
            c.publish(topic, json.dumps(st, sort_keys=True), qos=1, retain=True)
        if self.accounts is not None:  # before the first cycle we don't know what's gone
            self._forget_gone(c, dev, current)
            self.info["published_at"] = time.time()

    def _forget_gone(self, c, dev, current):
        """Empty retained messages make HA drop entities. Sent for every topic of an
        account published before that this Mac no longer has (hidden here, or now polled
        on another Mac), and for a sensor an account still here no longer gets (e.g.
        Credits on a Gemini account). A window that comes and goes keeps its sensors."""
        try:
            with open(self.store_path) as f:
                store = json.load(f)
        except Exception:
            store = {}
        old = store.get(dev) or {}
        for aid, tops in old.items():
            if aid in current:
                keep = set(current[aid])
                for t in sorted(set(tops) - keep):
                    if is_window_topic(aid, t):
                        keep.add(t)
                    else:
                        self._clear(c, t)
                        self.log("mqtt: removed sensor", t.split("/")[-2])
                current[aid] = sorted(keep)
            else:
                for t in tops:
                    self._clear(c, t)
                self.log("mqtt: removed account", aid)
        if old != current:
            store[dev] = current
            tmp = self.store_path + ".tmp"
            with open(tmp, "w") as f:
                json.dump(store, f, indent=1)
            os.replace(tmp, self.store_path)

    def _clear(self, c, topic):
        c.publish(topic, b"", qos=1, retain=True)
        # Forget it was sent, or a sensor that comes back on this connection (an account
        # hidden, then shown again) would never be announced to HA again.
        self.sent.pop(topic, None)
