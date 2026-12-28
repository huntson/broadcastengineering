<# : SwitcherOffload.bat - double-click to run - batch launcher, PowerShell code follows
@echo off
setlocal
title Switcher FTP Offload
set "SO_BAT=%~f0"
powershell -NoProfile -ExecutionPolicy Bypass -STA -Command "$s=[IO.File]::ReadAllText($env:SO_BAT); iex $s"
set "RC=%errorlevel%"
echo.
pause
exit /b %RC%
#>
# ============================================================================
#  Switcher FTP Offload
#
#  Interactive tool to copy files off a switcher frame's built-in FTP server
#  (Wind River / VxWorks "FTP server 6.5", e.g. a Pegasus frame).
#
#  - Goes BOTH ways: back up FROM a device, or restore a backup TO a device
#    (restore is resumable, never deletes, and needs you to type RESTORE)
#  - Asks for the switcher (frame) IP and checks it's reachable
#  - Optionally backs up the IMAGE STORE too (it lives at the frame address + 1)
#  - Finds an unfinished copy from an earlier run and offers to pick it up
#  - Scans the switcher and shows size / file count / time estimate per folder
#  - Lets you copy everything or pick folders
#  - Asks where to save (Enter = default, B = browse) and checks free space
#  - Copies with WinSCP over ONE connection, with progress bar + ETA
#  - Auto-retries (alternating passive/active FTP) and resumes on re-run
#  - Verifies every file afterwards and writes a manifest CSV
#
#  Why not Windows Explorer?  Explorer's FTP client opens several connections
#  at once; the embedded FTP server can't keep up and Explorer fails with
#  "No more Internet handles can be allocated" (WinINet error 12001).
#
#  Requires WinSCP (install:  winget install WinSCP.WinSCP)
# ============================================================================

$ErrorActionPreference = 'Stop'
try { $Host.UI.RawUI.WindowTitle = 'Switcher FTP Offload' } catch {}

# ---------------- tunables ----------------
$DefaultIP     = ''
$DefaultRemote = '/ahci00:2/user'
$FtpUser       = 'anonymous'
$FtpPass       = 'guest'
$SecPerFile    = 0.06      # per-file overhead measured on the Pegasus frame (~13 small files/s)
$BytesPerSec   = 4MB       # frame: sustained throughput on larger files
$ImageStoreBytesPerSec = 20MB   # image store: big image files, measured ~22 MB/s
$MaxAttempts   = 6
$FtpPort       = if ($env:SO_FTP_PORT) { [int]$env:SO_FTP_PORT } else { 21 }   # env override is for testing only
$SettingsDir   = Join-Path $env:APPDATA 'SwitcherOffload'
$SettingsFile  = Join-Path $SettingsDir 'settings.json'

# ---------------- helpers ----------------
function Write-Head($t) { Write-Host ''; Write-Host "=== $t ===" -ForegroundColor Cyan }
function Fmt-Size([double]$b) {
    if ($b -ge 1GB) { '{0:N2} GB' -f ($b / 1GB) } elseif ($b -ge 1MB) { '{0:N1} MB' -f ($b / 1MB) }
    elseif ($b -ge 1KB) { '{0:N0} KB' -f ($b / 1KB) } else { '{0:N0} B' -f $b }
}
function Fmt-Time([double]$s) {
    $t = [TimeSpan]::FromSeconds([math]::Max(0, $s))
    if ($t.TotalHours -ge 1) { '{0}h {1:00}m' -f [int][math]::Floor($t.TotalHours), $t.Minutes }
    elseif ($t.TotalMinutes -ge 1) { '{0}m {1:00}s' -f $t.Minutes, $t.Seconds } else { '{0}s' -f $t.Seconds }
}
function Est-Seconds([double]$files, [double]$bytes) { $files * $SecPerFile + $bytes / $global:BytesPerSecUsed }
function Ask($prompt, $default) {
    $a = Read-Host "$prompt [$default]"
    if ([string]::IsNullOrWhiteSpace($a)) { $default } else { $a.Trim() }
}
function Test-Port($h, $p = $FtpPort, $ms = 5000) {
    try { $c = New-Object Net.Sockets.TcpClient; $ok = $c.ConnectAsync($h, $p).Wait($ms) -and $c.Connected; $c.Close(); $ok } catch { $false }
}
function Pick-Folder($start) {
    Add-Type -AssemblyName System.Windows.Forms
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = 'Choose where to save the switcher offload'
    $d.ShowNewFolderButton = $true
    if ($start -and (Test-Path $start)) { $d.SelectedPath = $start }
    $owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true }
    $r = $d.ShowDialog($owner); $owner.Dispose()
    if ($r -eq [System.Windows.Forms.DialogResult]::OK) { $d.SelectedPath } else { $null }
}
function Parse-Selection($text, $max) {
    $set = New-Object 'System.Collections.Generic.SortedSet[int]'
    foreach ($part in ($text -split '[,\s]+')) {
        if ($part -match '^(\d+)-(\d+)$') { foreach ($n in ([int]$matches[1])..([int]$matches[2])) { if ($n -ge 1 -and $n -le $max) { [void]$set.Add($n) } } }
        elseif ($part -match '^\d+$') { $n = [int]$part; if ($n -ge 1 -and $n -le $max) { [void]$set.Add($n) } }
    }
    @($set)
}
function Local-PathFor($rel) { Join-Path $global:SO.Dest ($rel -replace '/', '\') }
function Get-NextIp($ip) {
    $p = $ip.Split('.'); $n = 0
    if ($p.Count -eq 4 -and [int]::TryParse($p[3], [ref]$n) -and $n -lt 254) { '{0}.{1}.{2}.{3}' -f $p[0], $p[1], $p[2], ($n + 1) } else { '' }
}
function Save-State($dir, $status, $selNames, $ip, $remote, $label) {
    try {
        $o = [ordered]@{ Label = $label; IP = $ip; Remote = $remote; Status = $status; Selected = $selNames; Updated = (Get-Date).ToString('s') }
        $o | ConvertTo-Json | Set-Content -Path (Join-Path $dir '_offload_logs\state.json')
    } catch {}
}
function Find-Unfinished($root, $label, $ip) {
    if (-not $root -or -not (Test-Path $root)) { return $null }
    $found = @(Get-ChildItem $root -Directory -Filter "${label}_${ip}_*" -ErrorAction SilentlyContinue | ForEach-Object {
        $sf = Join-Path $_.FullName '_offload_logs\state.json'
        if (Test-Path $sf) {
            try { $st = Get-Content $sf -Raw | ConvertFrom-Json } catch { $st = $null }
            if ($st -and $st.Status -ne 'Complete') { [pscustomobject]@{ Dir = $_.FullName; State = $st; Time = (Get-Item $sf).LastWriteTime } }
        }
    })
    if ($found.Count) { $found | Sort-Object Time -Descending | Select-Object -First 1 } else { $null }
}

# ---------------- settings (remembers last IP / folder / image store answer) ----------------
$cfg = [pscustomobject]@{
    IP       = $DefaultIP
    DestRoot = $(if ($env:SO_BAT) { Split-Path -Parent $env:SO_BAT } else { [Environment]::GetFolderPath('Desktop') })   # default: the folder this script is in
    Remote   = $DefaultRemote
    Backup   = 'N'
}
if (Test-Path $SettingsFile) {
    try { $saved = Get-Content $SettingsFile -Raw | ConvertFrom-Json; foreach ($k in 'IP', 'Remote', 'Backup') { if ($saved.$k) { $cfg.$k = $saved.$k } } } catch {}
}
function Save-Settings { try { New-Item -ItemType Directory -Force $SettingsDir | Out-Null; $cfg | ConvertTo-Json | Set-Content $SettingsFile } catch {} }

# ---------------- WinSCP ----------------
$wsDir = @("${env:ProgramFiles(x86)}\WinSCP", "$env:ProgramFiles\WinSCP", "$env:LOCALAPPDATA\Programs\WinSCP") |
    Where-Object { $_ -and (Test-Path (Join-Path $_ 'WinSCPnet.dll')) } | Select-Object -First 1
if (-not $wsDir) {
    Write-Host 'WinSCP was not found. Install it, then run this again:' -ForegroundColor Red
    Write-Host '    winget install WinSCP.WinSCP'
    exit 2
}
Add-Type -Path (Join-Path $wsDir 'WinSCPnet.dll')

function New-FtpSession($ip, [bool]$passive, $logPath, $onXfer = $null, $onProg = $null) {
    $o = New-Object WinSCP.SessionOptions
    $o.Protocol = [WinSCP.Protocol]::Ftp
    $o.HostName = $ip
    $o.PortNumber = $FtpPort
    $o.UserName = $FtpUser
    $o.Password = $FtpPass
    $o.FtpMode  = if ($passive) { [WinSCP.FtpMode]::Passive } else { [WinSCP.FtpMode]::Active }
    $o.Timeout  = [TimeSpan]::FromSeconds(60)
    $s = New-Object WinSCP.Session
    $s.ExecutablePath = Join-Path $wsDir 'WinSCP.exe'
    try { $s.ReconnectTime = [TimeSpan]::FromMinutes(5) } catch {}
    if ($logPath) { $s.SessionLogPath = $logPath }
    if ($onXfer) { $s.add_FileTransferred($onXfer) }
    if ($onProg) { $s.add_FileTransferProgress($onProg) }
    $s.Open($o)
    $s
}

# $true = exists, $false = definitely not there, $null = could not tell
function Test-RemoteDir($ip, $remote) {
    foreach ($passive in $true, $false) {
        $sess = $null
        try {
            $sess = New-FtpSession $ip $passive $null
            if ($sess.FileExists($remote)) { return $true }
            $parent = $remote.Substring(0, [math]::Max(0, $remote.LastIndexOf('/')))
            if (-not $parent) { $parent = '/' }
            $names = @()
            try { $names = @($sess.ListDirectory($parent).Files | Where-Object { $_.IsDirectory -and $_.Name -ne '.' -and $_.Name -ne '..' } | ForEach-Object { $_.Name } | Sort-Object) } catch {}
            $global:RemoteDirHint = @{ Parent = $parent; Names = $names }
            return $false
        } catch { } finally { if ($sess) { $sess.Dispose() } }
    }
    $null
}
function Ask-RemoteFolder($ip, $prompt, $default) {
    while ($true) {
        $r = '/' + (Ask $prompt $default).Trim('/')
        Write-Host '  Checking the folder ...' -NoNewline
        $ex = Test-RemoteDir $ip $r
        if ($ex -ne $false) { Write-Host $(if ($ex) { ' found' } else { ' (could not check, continuing)' }) -ForegroundColor Green; return $r }
        Write-Host ' NOT FOUND' -ForegroundColor Red
        $h = $global:RemoteDirHint
        if ($h -and $h.Names.Count) {
            Write-Host "  Folders that exist in $($h.Parent):" -ForegroundColor Yellow
            $h.Names | Select-Object -First 40 | ForEach-Object { Write-Host "    $_" }
            if ($h.Names.Count -gt 40) { Write-Host "    ... and $($h.Names.Count - 40) more" }
        }
        $default = $h.Parent
    }
}

function Invoke-Offload($Label, $ip, $remote, $fixedRoot, $bps) {
    $global:BytesPerSecUsed = $bps
    $global:Result = @{ Rc = 1; Root = $fixedRoot; Dest = $null }

    # ---- Step 2: scan + size estimate ----
    Write-Head "$Label - Step 2 of 5: Scanning (size estimate)"
    $files = $null; $passive = $true
    for ($i = 1; $i -le 4 -and $null -eq $files; $i++) {
        $sess = $null
        try {
            $sess = New-FtpSession $ip $passive $null
            $list = New-Object System.Collections.Generic.List[object]
            foreach ($f in $sess.EnumerateRemoteFiles($remote, $null, [WinSCP.EnumerationOptions]::AllDirectories)) {
                $list.Add($f)
                if ($list.Count % 500 -eq 0) { Write-Host ("`r  found {0:N0} files ..." -f $list.Count) -NoNewline }
            }
            $files = $list
            Write-Host ("`r  found {0:N0} files.        " -f $files.Count)
        } catch {
            Write-Host ''
            Write-Host "  Scan attempt $i failed: $($_.Exception.Message)" -ForegroundColor Yellow
            $passive = -not $passive
            Start-Sleep -Seconds 5
        } finally { if ($sess) { $sess.Dispose() } }
    }
    if ($null -eq $files) { Write-Host "  Could not list the $Label. Power-cycle its FTP/CPU or try again later." -ForegroundColor Red; return }
    if ($files.Count -eq 0) { Write-Host "  No files found under $remote." -ForegroundColor Yellow; $global:Result.Rc = 0; return }

    $rows = @(); $byTop = @{}
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($remote.Length).TrimStart('/')
        $top = if ($rel.Contains('/')) { $rel.Split('/')[0] } else { '(files in top folder)' }
        if (-not $byTop.ContainsKey($top)) { $byTop[$top] = New-Object System.Collections.Generic.List[object] }
        $byTop[$top].Add([pscustomobject]@{ Rel = $rel; Remote = $f.FullName; Size = [int64]$f.Length })
    }
    $idx = 0
    foreach ($k in ($byTop.Keys | Sort-Object)) {
        $idx++
        $b = ($byTop[$k] | Measure-Object Size -Sum).Sum
        $rows += [pscustomobject]@{ '#' = $idx; Folder = $k; Files = $byTop[$k].Count; Size = (Fmt-Size $b); EstTime = (Fmt-Time (Est-Seconds $byTop[$k].Count $b)); Bytes = [int64]$b }
    }
    $rows | Format-Table '#', Folder, @{n = 'Files'; e = { '{0:N0}' -f $_.Files }; a = 'right' }, @{n = 'Size'; e = { $_.Size }; a = 'right' }, @{n = 'Est. time'; e = { $_.EstTime }; a = 'right' } -AutoSize | Out-String -Width 200 | Write-Host
    $allBytes = ($rows | Measure-Object Bytes -Sum).Sum
    Write-Host ("  TOTAL: {0:N0} files, {1}, estimated {2}" -f $files.Count, (Fmt-Size $allBytes), (Fmt-Time (Est-Seconds $files.Count $allBytes))) -ForegroundColor Green

    # ---- unfinished copy from an earlier run? ----
    $resumeDest = $null; $prevSel = $null
    $unf = Find-Unfinished ($(if ($fixedRoot) { $fixedRoot } else { $cfg.DestRoot })) $Label $ip
    if ($unf) {
        Write-Host ''
        Write-Host ("  Found an UNFINISHED {0} copy from {1:g} ({2}):" -f $Label, $unf.Time, $unf.State.Status) -ForegroundColor Yellow
        Write-Host "    $($unf.Dir)"
        if ((Ask '  Pick it up where it stopped? (Y/n)' 'Y') -match '^[yY]') { $resumeDest = $unf.Dir; $prevSel = @($unf.State.Selected) }
    }

    # ---- Step 3: what to copy ----
    Write-Head "$Label - Step 3 of 5: What to copy"
    $sel = $rows
    if ($prevSel -and $prevSel[0] -ne 'ALL') {
        $sel = @($rows | Where-Object { $prevSel -contains $_.Folder })
        Write-Host ("  Using the same {0} folder(s) as the unfinished copy." -f $sel.Count)
    } elseif ($prevSel) {
        Write-Host '  Using the same selection as the unfinished copy (all folders).'
    } else {
        $c = Ask '(A)ll folders, or (S)elect folders' 'A'
        if ($c -match '^[sS]') {
            $picked = $null
            try { $picked = @($rows | Select-Object '#', Folder, Files, Size, EstTime | Out-GridView -Title 'Select folders to copy (Ctrl/Shift-click), then click OK' -PassThru) } catch { $picked = $null }
            if ($picked -and $picked.Count -gt 0) {
                $nums = $picked | ForEach-Object { $_.'#' }
            } else {
                $nums = @()
                while ($nums.Count -eq 0) { $nums = Parse-Selection (Read-Host '  Enter folder numbers, e.g. 1,4,7-12') $rows.Count }
            }
            $sel = @($rows | Where-Object { $nums -contains $_.'#' })
        }
    }
    $selNames = if ($sel.Count -eq $rows.Count) { @('ALL') } else { @($sel | ForEach-Object { $_.Folder }) }
    $selFiles = New-Object System.Collections.Generic.List[object]
    foreach ($r in $sel) { $selFiles.AddRange($byTop[$r.Folder]) }
    $selBytes = [int64](($selFiles | Measure-Object Size -Sum).Sum)
    Write-Host ("  Selected {0} folder(s): {1:N0} files, {2}" -f $sel.Count, $selFiles.Count, (Fmt-Size $selBytes))

    # ---- Step 4: where to save ----
    Write-Head "$Label - Step 4 of 5: Where to save"
    if ($resumeDest) {
        $dest = $resumeDest; $root = Split-Path $dest -Parent
        Write-Host "  Resuming in: $dest"
    } else {
        $sub = '{0}_{1}_{2}' -f $Label, $ip, (Get-Date -Format 'yyyy-MM-dd')
        if ($fixedRoot) {
            $root = $fixedRoot
            Write-Host "  Same location as the frame copy: $root"
        } else {
            while ($true) {
                Write-Host "  Files will go into a '$sub' folder inside the location you choose."
                $a = Read-Host "  Location [$($cfg.DestRoot)]  (Enter = accept, B = browse, or type a path)"
                $root = $cfg.DestRoot
                if ($a -match '^[bB]$') { $p = Pick-Folder $cfg.DestRoot; if (-not $p) { continue }; $root = $p }
                elseif (-not [string]::IsNullOrWhiteSpace($a)) { $root = $a.Trim().Trim('"') }
                try { New-Item -ItemType Directory -Force $root | Out-Null } catch { Write-Host "  Can't create/use '$root': $($_.Exception.Message)" -ForegroundColor Red; continue }
                break
            }
            $cfg.DestRoot = $root
        }
        $dest = Join-Path $root $sub
    }
    $global:Result.Root = $root; $global:Result.Dest = $dest
    $global:SO = @{ Dest = $dest }

    $haveFiles = 0; $haveBytes = [int64]0
    foreach ($f in $selFiles) {
        $fi = New-Object IO.FileInfo (Local-PathFor $f.Rel)
        if ($fi.Exists -and $fi.Length -eq $f.Size) { $haveFiles++; $haveBytes += $f.Size }
    }
    $needFiles = $selFiles.Count - $haveFiles; $needBytes = $selBytes - $haveBytes
    if ($haveFiles -gt 0) { Write-Host ("  Resuming: {0:N0} files ({1}) already copied here; {2:N0} files ({3}) to go." -f $haveFiles, (Fmt-Size $haveBytes), $needFiles, (Fmt-Size $needBytes)) -ForegroundColor Yellow }

    try {
        New-Item -ItemType Directory -Force $root | Out-Null
        $drv = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot((Resolve-Path $root).ProviderPath))
        $free = $drv.AvailableFreeSpace
        Write-Host ("  Free space on {0}: {1}   needed: ~{2}" -f $drv.Name, (Fmt-Size $free), (Fmt-Size ($needBytes * 1.05)))
        if ($free -lt $needBytes * 1.05) {
            Write-Host '  WARNING: not enough free space!' -ForegroundColor Red
            if ((Ask '  Continue anyway? (y/N)' 'N') -notmatch '^[yY]') { $global:Result.Rc = 3; return }
        }
    } catch { Write-Host '  (Could not check free space for this location.)' -ForegroundColor DarkGray }

    # ---- Step 5: confirm + copy ----
    Write-Head "$Label - Step 5 of 5: Copy"
    Write-Host "  From : ftp://$ip$remote"
    Write-Host "  To   : $dest"
    Write-Host ("  What : {0} folder(s), {1:N0} files, {2}" -f $sel.Count, $needFiles, (Fmt-Size $needBytes))
    Write-Host ("  Est. : {0}" -f (Fmt-Time (Est-Seconds $needFiles $needBytes)))
    if ((Ask '  Start copy? (Y/n)' 'Y') -notmatch '^[yY]') { $global:Result.Rc = 3; return }
    Save-Settings

    $logDir = Join-Path $dest '_offload_logs'
    New-Item -ItemType Directory -Force $logDir | Out-Null
    Save-State $dest 'InProgress' $selNames $ip $remote $Label
    $sizes = @{}; foreach ($f in $selFiles) { $sizes[$f.Remote] = $f.Size }
    $global:SO = @{
        Dest = $dest; IP = $ip; Label = $Label; Sizes = $sizes; Counted = @{}
        TotalFiles = $selFiles.Count; TotalBytes = $selBytes
        DoneFiles = $haveFiles; DoneBytes = $haveBytes
        Start = [DateTime]::Now; LastDraw = [DateTime]::MinValue; Current = ''; CurFrac = 0.0; Errors = 0
    }
    $global:SO.TotalW = Est-Seconds $global:SO.TotalFiles $global:SO.TotalBytes
    $global:SO.StartW = Est-Seconds $haveFiles $haveBytes

    $jobs = @()
    if ($sel.Count -eq $rows.Count) {
        $jobs += [pscustomobject]@{ Kind = 'dir'; Remote = $remote; Local = $dest; Done = $false }
    } else {
        foreach ($r in $sel) {
            if ($r.Folder -eq '(files in top folder)') {
                foreach ($f in $byTop[$r.Folder]) { $jobs += [pscustomobject]@{ Kind = 'file'; Remote = $f.Remote; Local = $dest; Done = $false } }
            } else {
                $jobs += [pscustomobject]@{ Kind = 'dir'; Remote = "$remote/$($r.Folder)"; Local = (Join-Path $dest $r.Folder); Done = $false }
            }
        }
    }
    $topt = New-Object WinSCP.TransferOptions
    $topt.TransferMode = [WinSCP.TransferMode]::Binary

    $attempt = 0; $passive = $true; $ok = $false
    while (-not $ok -and $attempt -lt $MaxAttempts) {
        $attempt++
        $mode = if ($passive) { 'passive' } else { 'active' }
        Write-Host ("  Attempt {0} of {1} ({2} FTP) ... (Ctrl+C to stop; run this again to resume)" -f $attempt, $MaxAttempts, $mode)
        $sess = $null
        try {
            $sess = New-FtpSession $ip $passive (Join-Path $logDir ("winscp_{0:yyyyMMdd_HHmmss}_attempt{1}.log" -f (Get-Date), $attempt)) $onTransferred $onProgress
            foreach ($j in ($jobs | Where-Object { -not $_.Done })) {
                if ($j.Kind -eq 'file') {
                    $res = $sess.GetFiles([WinSCP.RemotePath]::EscapeFileMask($j.Remote), ($j.Local.TrimEnd('\') + '\'), $false, $topt)
                } else {
                    New-Item -ItemType Directory -Force $j.Local | Out-Null
                    $res = $sess.SynchronizeDirectories([WinSCP.SynchronizationMode]::Local, $j.Local, $j.Remote, $false, $false, [WinSCP.SynchronizationCriteria]::Size, $topt)
                }
                $res.Check()
                $j.Done = $true
            }
            $ok = $true
        } catch {
            Write-Host "  Attempt $attempt failed: $($_.Exception.Message)" -ForegroundColor Yellow
            $passive = -not $passive
            if ($attempt -lt $MaxAttempts) { Write-Host '  Retrying in 15 s (already-copied files are skipped) ...'; Start-Sleep -Seconds 15 }
        } finally { if ($sess) { $sess.Dispose() } }
    }
    Update-Prog -Force
    Write-Progress -Activity 'Copying' -Completed

    # ---- Verify + report ----
    Write-Head "$Label - Verifying"
    $manifest = New-Object System.Collections.Generic.List[object]
    $bad = 0
    foreach ($f in $selFiles) {
        $lp = Local-PathFor $f.Rel; $fi = New-Object IO.FileInfo $lp
        $st = if (-not $fi.Exists) { 'MISSING' } elseif ($fi.Length -ne $f.Size) { 'SIZE MISMATCH' } else { 'OK' }
        if ($st -ne 'OK') { $bad++ }
        $manifest.Add([pscustomobject]@{ Status = $st; RemotePath = $f.Remote; RemoteBytes = $f.Size; LocalPath = $lp; LocalBytes = $(if ($fi.Exists) { $fi.Length } else { $null }) })
    }
    $manPath = Join-Path $logDir ('manifest_{0:yyyyMMdd_HHmmss}.csv' -f (Get-Date))
    $manifest | Export-Csv -NoTypeInformation -Path $manPath
    $el = ([DateTime]::Now - $global:SO.Start).TotalSeconds
    Write-Host ("  Files checked : {0:N0}   OK: {1:N0}   problems: {2:N0}" -f $selFiles.Count, ($selFiles.Count - $bad), $bad)
    Write-Host ("  Copied this run: {0:N0} files, {1} in {2}" -f ($global:SO.DoneFiles - $haveFiles), (Fmt-Size ($global:SO.DoneBytes - $haveBytes)), (Fmt-Time $el))
    Write-Host "  Saved to      : $dest"
    Write-Host "  Manifest      : $manPath"
    if ($bad -eq 0 -and $ok) {
        Write-Host "  RESULT ($Label): COMPLETE - every file copied and size-verified." -ForegroundColor Green
        Save-State $dest 'Complete' $selNames $ip $remote $Label
        $global:Result.Rc = 0
    } else {
        Write-Host "  RESULT ($Label): INCOMPLETE - run this again and say Y to pick it up (only missing files are fetched)." -ForegroundColor Red
        Write-Host '          If it keeps failing, reboot the device CPU/FTP and retry.' -ForegroundColor Red
        $manifest | Where-Object Status -ne 'OK' | Select-Object -First 15 Status, RemotePath | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
        Save-State $dest 'Incomplete' $selNames $ip $remote $Label
        $global:Result.Rc = 1
    }
}

# progress plumbing (shared by every offload)
function Update-Prog([switch]$Force) {
    $S = $global:SO; $now = [DateTime]::Now
    if (-not $Force -and ($now - $S.LastDraw).TotalMilliseconds -lt 500) { return }
    $S.LastDraw = $now
    $partial = 0.0
    if ($S.Current -and $S.Sizes.ContainsKey($S.Current) -and -not $S.Counted.ContainsKey($S.Current)) { $partial = [double]$S.Sizes[$S.Current] * [double]$S.CurFrac }
    $dBytes = $S.DoneBytes + $partial
    $doneW = Est-Seconds $S.DoneFiles $dBytes
    $pct = if ($S.TotalW -gt 0) { [math]::Min(100, [math]::Max(0, 100 * $doneW / $S.TotalW)) } else { 100 }
    $el = ($now - $S.Start).TotalSeconds; $runW = $doneW - $S.StartW
    $eta = if ($runW -gt 0 -and $el -gt 10) { ($S.TotalW - $doneW) * $el / $runW } else { $S.TotalW - $doneW }
    $status = '{0:N0} / {1:N0} files   {2} / {3}   elapsed {4}   ETA {5}' -f $S.DoneFiles, $S.TotalFiles, (Fmt-Size $dBytes), (Fmt-Size $S.TotalBytes), (Fmt-Time $el), (Fmt-Time $eta)
    Write-Progress -Activity "Copying $($S.Label) $($S.IP)" -Status $status -CurrentOperation $S.Current -PercentComplete $pct
}
$onTransferred = {
    param($sender, $e)
    try {
        $S = $global:SO
        if ($null -eq $e.Error) {
            if (-not $S.Counted.ContainsKey($e.FileName)) {
                $S.Counted[$e.FileName] = $true; $S.DoneFiles++
                if ($S.Sizes.ContainsKey($e.FileName)) { $S.DoneBytes += $S.Sizes[$e.FileName] }
            }
        } else { $S.Errors++ }
        Update-Prog
    } catch {}
}
$onProgress = { param($sender, $e) try { $global:SO.Current = $e.FileName; $global:SO.CurFrac = $e.FileProgress; Update-Prog } catch {} }

function Invoke-Restore {
    Write-Head 'RESTORE - Step 1 of 5: Which device to restore TO'
    while ($true) {
        $ip = Ask 'Device IP address (Q to quit)' $cfg.IP
        if ($ip -match '^[qQ]$') { $global:Result = @{ Rc = 3 }; return }
        if (-not $ip) { Write-Host '  Please enter the device IP address.' -ForegroundColor Yellow; continue }
        Write-Host "  Checking $ip (FTP port $FtpPort) ..." -NoNewline
        if (Test-Port $ip) { Write-Host ' reachable' -ForegroundColor Green; break }
        Write-Host ' NOT answering' -ForegroundColor Red
        Write-Host '  Check the IP, the network, and that the device is powered/booted.'
    }
    $kind = Ask 'Is this the (F)rame or the (I)mage store' 'F'
    $Label = if ($kind -match '^[iI]') { 'ImageStore' } else { 'Frame' }
    $global:BytesPerSecUsed = if ($Label -eq 'ImageStore') { $ImageStoreBytesPerSec } else { $BytesPerSec }
    $remote = '/' + (Ask 'Folder on the device to restore into' $cfg.Remote).Trim('/')
    $cfg.IP = $ip; $cfg.Remote = $remote

    # ---- Step 2: which backup ----
    Write-Head 'RESTORE - Step 2 of 5: Which backup'
    $cands = @()
    if (Test-Path $cfg.DestRoot) {
        $cands = @(Get-ChildItem $cfg.DestRoot -Directory -Filter "${Label}_*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | ForEach-Object {
            $st = ''
            $sf = Join-Path $_.FullName '_offload_logs\state.json'
            if (Test-Path $sf) { try { $st = (Get-Content $sf -Raw | ConvertFrom-Json).Status } catch {} }
            [pscustomobject]@{ Name = $_.Name; Path = $_.FullName; Date = $_.LastWriteTime; BackupStatus = $st }
        })
    }
    $n = 0
    foreach ($c in $cands) { $n++; Write-Host ("  {0,2}. {1}   {2:g}   [{3}]" -f $n, $c.Name, $c.Date, $c.BackupStatus) }
    if (-not $cands.Count) { Write-Host "  (no $Label backups found in $($cfg.DestRoot))" -ForegroundColor DarkGray }
    $src = $null
    while (-not $src) {
        $a = Read-Host '  Number, or type/paste a folder path (B = browse, Q = quit)'
        if ($a -match '^[qQ]$') { $global:Result = @{ Rc = 3 }; return }
        if ($a -match '^[bB]$') { $p = Pick-Folder $cfg.DestRoot; if ($p) { $src = $p }; continue }
        if ($a -match '^\d+$' -and [int]$a -ge 1 -and [int]$a -le $cands.Count) { $src = $cands[[int]$a - 1].Path; continue }
        $a = $a.Trim().Trim('"')
        if ($a -and (Test-Path $a -PathType Container)) { $src = $a } else { Write-Host '  Not a valid choice.' -ForegroundColor Yellow }
    }
    $bk = Get-ChildItem $src -Directory | Where-Object { $_.Name -ne '_offload_logs' }
    $bkFiles = @(Get-ChildItem $src -Recurse -File -Force | Where-Object { $_.FullName -notlike (Join-Path $src '_offload_logs\*') })
    if (-not $bkFiles.Count) { Write-Host '  That folder has no files to restore.' -ForegroundColor Yellow; $global:Result = @{ Rc = 1 }; return }

    # group by top-level folder
    $byTop = @{}
    foreach ($f in $bkFiles) {
        $rel = $f.FullName.Substring($src.Length).TrimStart('\')
        $top = if ($rel.Contains('\')) { $rel.Split('\')[0] } else { '(files in top folder)' }
        if (-not $byTop.ContainsKey($top)) { $byTop[$top] = New-Object System.Collections.Generic.List[object] }
        $byTop[$top].Add([pscustomobject]@{ Rel = ($rel -replace '\\', '/'); Local = $f.FullName; Size = [int64]$f.Length })
    }
    $rows = @(); $idx = 0
    foreach ($k in ($byTop.Keys | Sort-Object)) {
        $idx++; $b = ($byTop[$k] | Measure-Object Size -Sum).Sum
        $rows += [pscustomobject]@{ '#' = $idx; Folder = $k; Files = $byTop[$k].Count; Size = (Fmt-Size $b); EstTime = (Fmt-Time (Est-Seconds $byTop[$k].Count $b)); Bytes = [int64]$b }
    }
    Write-Host "  Backup: $src"
    $rows | Format-Table '#', Folder, @{n = 'Files'; e = { '{0:N0}' -f $_.Files }; a = 'right' }, @{n = 'Size'; e = { $_.Size }; a = 'right' }, @{n = 'Est. time'; e = { $_.EstTime }; a = 'right' } -AutoSize | Out-String -Width 200 | Write-Host

    # ---- Step 3: what to restore ----
    Write-Head 'RESTORE - Step 3 of 5: What to restore'
    $sel = $rows
    $c = Ask '(A)ll folders, or (S)elect folders' 'A'
    if ($c -match '^[sS]') {
        $nums = @()
        while ($nums.Count -eq 0) { $nums = Parse-Selection (Read-Host '  Enter folder numbers, e.g. 1,4,7-12') $rows.Count }
        $sel = @($rows | Where-Object { $nums -contains $_.'#' })
    }
    $selFiles = New-Object System.Collections.Generic.List[object]
    foreach ($r in $sel) { $selFiles.AddRange($byTop[$r.Folder]) }
    $selBytes = [int64](($selFiles | Measure-Object Size -Sum).Sum)
    Write-Host ("  Selected {0} folder(s): {1:N0} files, {2}" -f $sel.Count, $selFiles.Count, (Fmt-Size $selBytes))

    # ---- Step 4: compare with what is already on the device ----
    Write-Head 'RESTORE - Step 4 of 5: Checking what is already on the device'
    $remoteSizes = $null; $passive = $true
    for ($i = 1; $i -le 4 -and $null -eq $remoteSizes; $i++) {
        $sess = $null
        try {
            $sess = New-FtpSession $ip $passive $null
            $remoteSizes = @{}
            if ($sess.FileExists($remote)) {
                foreach ($f in $sess.EnumerateRemoteFiles($remote, $null, [WinSCP.EnumerationOptions]::AllDirectories)) { $remoteSizes[$f.FullName.Substring($remote.Length).TrimStart('/')] = [int64]$f.Length }
            }
        } catch {
            $remoteSizes = $null
            Write-Host "  Attempt $i failed: $($_.Exception.Message)" -ForegroundColor Yellow
            $passive = -not $passive; Start-Sleep -Seconds 5
        } finally { if ($sess) { $sess.Dispose() } }
    }
    if ($null -eq $remoteSizes) { Write-Host '  Could not read the device. Nothing was changed.' -ForegroundColor Red; $global:Result = @{ Rc = 1 }; return }
    $haveFiles = 0; $haveBytes = [int64]0; $overwrite = 0
    foreach ($f in $selFiles) {
        if ($remoteSizes.ContainsKey($f.Rel)) { if ($remoteSizes[$f.Rel] -eq $f.Size) { $haveFiles++; $haveBytes += $f.Size } else { $overwrite++ } }
    }
    $needFiles = $selFiles.Count - $haveFiles; $needBytes = $selBytes - $haveBytes
    Write-Host ("  Already on the device (same size, skipped): {0:N0} files ({1})" -f $haveFiles, (Fmt-Size $haveBytes))
    if ($overwrite -gt 0) { Write-Host ("  Same name but DIFFERENT size (will be OVERWRITTEN): {0:N0} files" -f $overwrite) -ForegroundColor Red }
    $sf = Join-Path $src '_offload_logs'; New-Item -ItemType Directory -Force $sf | Out-Null
    $rsf = Join-Path $sf ("restore_{0}.json" -f $ip)
    if (Test-Path $rsf) {
        try { $prev = Get-Content $rsf -Raw | ConvertFrom-Json; if ($prev.Status -ne 'Complete') { Write-Host ("  An earlier restore to {0} ({1}) did not finish - this run picks up where it stopped." -f $ip, $prev.Updated) -ForegroundColor Yellow } } catch {}
    }

    # ---- Step 5: confirm + restore ----
    Write-Head 'RESTORE - Step 5 of 5: Restore'
    Write-Host "  From : $src"
    Write-Host "  To   : ftp://$ip$remote   ($Label)"
    Write-Host ("  What : {0} folder(s), {1:N0} files to send, {2}" -f $sel.Count, $needFiles, (Fmt-Size $needBytes))
    Write-Host ("  Est. : {0}" -f (Fmt-Time (Est-Seconds $needFiles $needBytes)))
    Write-Host '  WARNING: this WRITES to the device. Files already there are never deleted.' -ForegroundColor Red
    if ($needFiles -eq 0) { Write-Host '  Nothing to send - the device already has every file.' -ForegroundColor Green; $global:Result = @{ Rc = 0 }; return }
    if ((Read-Host '  Type RESTORE to start (anything else cancels)') -cne 'RESTORE') { Write-Host '  Cancelled. Nothing was changed.'; $global:Result = @{ Rc = 3 }; return }
    Save-Settings

    $selNames = if ($sel.Count -eq $rows.Count) { @('ALL') } else { @($sel | ForEach-Object { $_.Folder }) }
    $setRestoreState = { param($status) try { ([ordered]@{ IP = $ip; Remote = $remote; Label = $Label; Status = $status; Selected = $selNames; Updated = (Get-Date).ToString('s') } | ConvertTo-Json) | Set-Content -Path $rsf } catch {} }
    & $setRestoreState 'InProgress'
    $sizes = @{}; foreach ($f in $selFiles) { $sizes[$f.Local] = $f.Size }
    $global:SO = @{
        Dest = $src; IP = $ip; Label = "(restore) $Label"; Sizes = $sizes; Counted = @{}
        TotalFiles = $selFiles.Count; TotalBytes = $selBytes
        DoneFiles = $haveFiles; DoneBytes = $haveBytes
        Start = [DateTime]::Now; LastDraw = [DateTime]::MinValue; Current = ''; CurFrac = 0.0; Errors = 0
    }
    $global:SO.TotalW = Est-Seconds $global:SO.TotalFiles $global:SO.TotalBytes
    $global:SO.StartW = Est-Seconds $haveFiles $haveBytes

    $jobs = @()
    foreach ($r in $sel) {
        if ($r.Folder -eq '(files in top folder)') {
            foreach ($f in $byTop[$r.Folder]) { $jobs += [pscustomobject]@{ Kind = 'file'; Local = $f.Local; Remote = $remote; Done = $false } }
        } else {
            $jobs += [pscustomobject]@{ Kind = 'dir'; Local = (Join-Path $src $r.Folder); Remote = "$remote/$($r.Folder)"; Done = $false }
        }
    }
    $topt = New-Object WinSCP.TransferOptions
    $topt.TransferMode = [WinSCP.TransferMode]::Binary
    $logDir = $sf

    $attempt = 0; $passive = $true; $ok = $false
    while (-not $ok -and $attempt -lt $MaxAttempts) {
        $attempt++
        $mode = if ($passive) { 'passive' } else { 'active' }
        Write-Host ("  Attempt {0} of {1} ({2} FTP) ... (Ctrl+C to stop; run Restore again to resume)" -f $attempt, $MaxAttempts, $mode)
        $sess = $null
        try {
            $sess = New-FtpSession $ip $passive (Join-Path $logDir ("winscp_restore_{0:yyyyMMdd_HHmmss}_attempt{1}.log" -f (Get-Date), $attempt)) $onTransferred $onProgress
            if (-not $sess.FileExists($remote)) { $sess.CreateDirectory($remote) }
            foreach ($j in ($jobs | Where-Object { -not $_.Done })) {
                if ($j.Kind -eq 'file') {
                    $res = $sess.PutFiles($j.Local, ($j.Remote.TrimEnd('/') + '/'), $false, $topt)
                } else {
                    if (-not $sess.FileExists($j.Remote)) { $sess.CreateDirectory($j.Remote) }
                    $res = $sess.SynchronizeDirectories([WinSCP.SynchronizationMode]::Remote, $j.Local, $j.Remote, $false, $false, [WinSCP.SynchronizationCriteria]::Size, $topt)
                }
                $res.Check()
                $j.Done = $true
            }
            $ok = $true
        } catch {
            Write-Host "  Attempt $attempt failed: $($_.Exception.Message)" -ForegroundColor Yellow
            $passive = -not $passive
            if ($attempt -lt $MaxAttempts) { Write-Host '  Retrying in 15 s (already-sent files are skipped) ...'; Start-Sleep -Seconds 15 }
        } finally { if ($sess) { $sess.Dispose() } }
    }
    Update-Prog -Force
    Write-Progress -Activity 'Copying' -Completed

    # ---- verify against the device ----
    Write-Head 'RESTORE - Verifying (reading the device back)'
    $after = $null; $passive = $true
    for ($i = 1; $i -le 3 -and $null -eq $after; $i++) {
        $sess = $null
        try {
            $sess = New-FtpSession $ip $passive $null
            $after = @{}
            if ($sess.FileExists($remote)) {
                foreach ($f in $sess.EnumerateRemoteFiles($remote, $null, [WinSCP.EnumerationOptions]::AllDirectories)) { $after[$f.FullName.Substring($remote.Length).TrimStart('/')] = [int64]$f.Length }
            }
        } catch { $after = $null; $passive = -not $passive; Start-Sleep -Seconds 5 } finally { if ($sess) { $sess.Dispose() } }
    }
    $manifest = New-Object System.Collections.Generic.List[object]; $bad = 0
    foreach ($f in $selFiles) {
        $st = if ($null -eq $after) { 'NOT CHECKED' } elseif (-not $after.ContainsKey($f.Rel)) { 'MISSING' } elseif ($after[$f.Rel] -ne $f.Size) { 'SIZE MISMATCH' } else { 'OK' }
        if ($st -ne 'OK') { $bad++ }
        $manifest.Add([pscustomobject]@{ Status = $st; LocalPath = $f.Local; Bytes = $f.Size; RemotePath = "$remote/$($f.Rel)" })
    }
    $manPath = Join-Path $sf ('restore_manifest_{0:yyyyMMdd_HHmmss}.csv' -f (Get-Date))
    $manifest | Export-Csv -NoTypeInformation -Path $manPath
    Write-Host ("  Files checked : {0:N0}   OK: {1:N0}   problems: {2:N0}" -f $selFiles.Count, ($selFiles.Count - $bad), $bad)
    Write-Host "  Manifest      : $manPath"
    if ($bad -eq 0 -and $ok) {
        Write-Host '  RESULT (restore): COMPLETE - every file is on the device at the right size.' -ForegroundColor Green
        & $setRestoreState 'Complete'; $rc = 0
    } else {
        Write-Host '  RESULT (restore): INCOMPLETE - run Restore again with the same backup and it picks up where it stopped.' -ForegroundColor Red
        $manifest | Where-Object Status -ne 'OK' | Select-Object -First 15 Status, RemotePath | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
        & $setRestoreState 'Incomplete'; $rc = 1
    }
    $global:Result = @{ Rc = $rc }
}

# ============================================================================
# Main
# ============================================================================
Write-Host ''
Write-Host '  SWITCHER FTP OFFLOAD' -ForegroundColor White
Write-Host '  Tip: close any Windows Explorer windows browsing ftp://<switcher> first.' -ForegroundColor DarkGray

Write-Head 'Direction'
$mode = Ask '(B)ack up FROM a device, or (R)estore TO a device' 'B'
if ($mode -match '^[rR]') {
    Invoke-Restore
    Save-Settings
    $rc = if ($global:Result.Rc -is [int]) { $global:Result.Rc } else { 1 }
    exit $rc
}

Write-Head 'Switcher address'
while ($true) {
    $ip = Ask 'Switcher (frame) IP address (Q to quit)' $cfg.IP
    if ($ip -match '^[qQ]$') { exit 3 }
    if (-not $ip) { Write-Host '  Please enter the frame IP address.' -ForegroundColor Yellow; continue }
    Write-Host "  Checking $ip (FTP port 21) ..." -NoNewline
    if (Test-Port $ip) { Write-Host ' reachable' -ForegroundColor Green; break }
    Write-Host ' NOT answering' -ForegroundColor Red
    Write-Host '  Check the IP, the network, and that the frame is powered/booted.'
}
$remote = Ask-RemoteFolder $ip 'Folder on the switcher (Enter for the usual one)' $cfg.Remote
$cfg.IP = $ip; $cfg.Remote = $remote

# optional image store backup: it sits at the frame address + 1
$storeIp = ''; $storeRemote = $remote
$def = Get-NextIp $ip
if ($def) {
    $b = Ask "Also back up the IMAGE STORE ($def)? (y/N)" $cfg.Backup
    $cfg.Backup = if ($b -match '^[yY]') { 'Y' } else { 'N' }
    if ($cfg.Backup -eq 'Y') {
        while ($true) {
            $storeIp = Ask 'Image store IP address (S to skip it)' $def
            if ($storeIp -match '^[sS]$') { $storeIp = ''; break }
            Write-Host "  Checking $storeIp (FTP port 21) ..." -NoNewline
            if (Test-Port $storeIp) { Write-Host ' reachable' -ForegroundColor Green; break }
            Write-Host ' NOT answering' -ForegroundColor Red
            Write-Host '  Check the IP and that the image store is powered/booted.'
        }
        if ($storeIp) { $storeRemote = Ask-RemoteFolder $storeIp 'Folder on the image store (Enter for the same)' $remote }
    }
}

$rc = 0
Invoke-Offload 'Frame' $ip $remote $null $BytesPerSec | Out-Null
$r1 = $global:Result
$rc = $r1.Rc
if ($storeIp) {
    if ($r1.Rc -eq 3) {
        Write-Host '  Frame copy was cancelled - skipping the image store.' -ForegroundColor Yellow
    } else {
        Invoke-Offload 'ImageStore' $storeIp $storeRemote $r1.Root $ImageStoreBytesPerSec | Out-Null
        if ($global:Result.Rc -ne 0) { $rc = [math]::Max($rc, $global:Result.Rc) }
    }
}
Save-Settings

Write-Head 'Summary'
if ($rc -eq 0) { Write-Host '  ALL DONE - everything copied and size-verified.' -ForegroundColor Green }
else { Write-Host '  Something is incomplete. Run this again and answer Y to "pick it up where it stopped".' -ForegroundColor Red }
if ($r1.Root -and (Ask '  Open the folder now? (Y/n)' 'Y') -match '^[yY]') { Start-Process explorer.exe -ArgumentList "`"$($r1.Root)`"" }
exit $rc
