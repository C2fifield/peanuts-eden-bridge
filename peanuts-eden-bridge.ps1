# peanuts-eden-bridge.ps1 - two-way save bridge: Peanuts Native (AYN Thor) <-> Eden.
# Runs on the always-on Windows Server, where syncthing already delivers both roots.
#
# Design (converged 2026-12-24, pilot-verified):
#   - Peanuts saves are raw Switch-format, byte-identical to Eden's (5/7 Unicorn Overlord
#     files hashed equal across the two platforms), so bridging = copying between layouts.
#   - Per-side hash state: a side is copied only when it changed since last observation.
#     The bridge's own writes therefore never echo back.
#   - Both sides changed at once => log + notify, never copy (no guessing). Resolves itself
#     as soon as exactly one side is played again.
#   - Working files (*.lock, *.work, ...) excluded everywhere; same list as the .stignore
#     in Peanuts' save folder.
# Requires: Windows PowerShell 5.1+, robocopy (both inbox).
#
# First run note: sets that exist on both sides with DIFFERENT content at first observation
# are logged and left alone until one side changes (or are resolved with -ForceFrom).
# Manual resolve:  .\peanuts-eden-bridge.ps1 -Once -ForceFrom peanuts -ForceTitle 010069401ADB8000

param(
    [switch]$Once,        # single pass (for Task Scheduler); default loops forever
    [string]$ForceFrom,   # manual resolve: 'peanuts' or 'eden'
    [string]$ForceTitle   # 16-hex titleid; applies to every save set of that title
)

$ErrorActionPreference = 'Stop'

# --- config ---------------------------------------------------------------
# Site-specific values live in config.ps1 next to this script; see README.md.
$configPath = Join-Path $PSScriptRoot 'config.ps1'
if (-not (Test-Path -LiteralPath $configPath)) {
    Write-Host "config.ps1 not found next to peanuts-eden-bridge.ps1 - edit it for your site first (see README.md)." -ForegroundColor Red
    exit 1
}
. $configPath

if ([string]::IsNullOrWhiteSpace($PeanutsRoot) -or [string]::IsNullOrWhiteSpace($EdenSaveRoot)) {
    Write-Host 'config: PeanutsRoot/EdenSaveRoot are empty - set them in config.ps1 first (see README.md).' -ForegroundColor Red
    exit 1
}

if (@('poll','watch','both') -notcontains $TriggerMode) {
    Write-Host "config: TriggerMode must be 'poll', 'watch' or 'both' (got '$TriggerMode')." -ForegroundColor Red
    exit 1
}
if ($TriggerMode -ne 'watch' -and $PollSeconds -le 0) {
    Write-Host "config: PollSeconds must be greater than 0 in '$TriggerMode' mode." -ForegroundColor Red
    exit 1
}
if ($BackstopSeconds -lt 0 -or $DebounceQuietSeconds -le 0 -or $DebounceMaxSeconds -le 0) {
    Write-Host 'config: BackstopSeconds must be >= 0; debounce intervals must be > 0.' -ForegroundColor Red
    exit 1
}

if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir | Out-Null }
$LogFile   = Join-Path $StateDir 'bridge.log'
$StateFile = Join-Path $StateDir 'state.txt'

# --- helpers --------------------------------------------------------------
function Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -LiteralPath $LogFile -Value $line
    Write-Host $line
}

function Is-Ignored([string]$name) {
    foreach ($p in $IgnorePatterns) { if ($name -like $p) { return $true } }
    return $false
}

# relative-path -> sha256 for every real save file under $dir (ignored dirs and files pruned)
function Get-SaveHashes([string]$dir) {
    $h = @{}
    if (-not (Test-Path -LiteralPath $dir)) { return $h }
    $ignDirs = @(Get-ChildItem -LiteralPath $dir -Recurse -Directory |
        Where-Object { Is-Ignored $_.Name } | ForEach-Object { $_.FullName + '\' })
    Get-ChildItem -LiteralPath $dir -Recurse -File | Where-Object {
        if (Is-Ignored $_.Name) { return $false }
        foreach ($d in $ignDirs) { if ($_.FullName.StartsWith($d)) { return $false } }
        return $true
    } | ForEach-Object {
        $rel = $_.FullName.Substring($dir.Length).TrimStart('\')
        $h[$rel] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    }
    return $h
}

# state.txt lines: side|prefix|relativepath|hash  (flat text: no JSON quirks on PS 5.1)
function Load-State {
    $s = @{ 'peanuts' = @{}; 'eden' = @{} }
    if (Test-Path -LiteralPath $StateFile) {
        Get-Content -LiteralPath $StateFile | ForEach-Object {
            $p = $_ -split '\|'
            if ($p.Count -ge 4 -and $s.ContainsKey($p[0])) { $s[$p[0]][$p[1] + '|' + $p[2]] = $p[3] }
        }
    }
    return $s
}
function Save-State($state) {
    $lines = @()
    foreach ($side in @('peanuts','eden')) {
        foreach ($k in @($state[$side].Keys | Sort-Object)) { $lines += "$side|$k|$($state[$side][$k])" }
    }
    Set-Content -LiteralPath $StateFile -Value $lines -Encoding UTF8
}

# replace one side's entries for a set, in place (hashtables are references; rebinding would lose it)
function Set-StateSide($state, [string]$side, [string]$prefix, $hashes) {
    $store = $state[$side]
    foreach ($k in @($store.Keys | Where-Object { $_.StartsWith("$prefix|") })) { $store.Remove($k) }
    foreach ($k in $hashes.Keys) { $store["$prefix|$k"] = $hashes[$k] }
}

# size+mtime stability probe: catches files a game is mid-writing
function Test-Stable([string]$path) {
    $a = Get-Item -LiteralPath $path
    Start-Sleep -Seconds 2
    $b = Get-Item -LiteralPath $path
    return ($a.Length -eq $b.Length -and $a.LastWriteTimeUtc -eq $b.LastWriteTimeUtc)
}

function Copy-Set([string]$from, [string]$to, [string]$why) {
    foreach ($f in (Get-ChildItem -LiteralPath $from -Recurse -File | Where-Object { -not (Is-Ignored $_.Name) })) {
        if (-not (Test-Stable $f.FullName)) { Log "skip (unstable, mid-write?) $($f.FullName)"; return $false }
    }
    $rcArgs = @($from, $to, '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/R:1', '/W:1', '/XF') +
              $IgnorePatterns + @('/XD') + $IgnorePatterns
    & robocopy @rcArgs | Out-Null
    if ($LASTEXITCODE -ge 8) { Log "ERROR robocopy exit $LASTEXITCODE copying $from -> $to"; return $false }
    Log "copied $(Split-Path $from -Leaf): $why"
    return $true
}

# eden dir + state key for a peanuts save-set name ("<titleid>" or "<titleid>_user_<uid>").
# The key carries the profile so two sets of one title (first user + other users) never share state.
function Get-EdenDir([string]$setName, [string]$titleId) {
    $prof = $DefaultProfile
    if ($setName -match '_user_(.+)$' -and $ProfileMap.ContainsKey($Matches[1])) { $prof = $ProfileMap[$Matches[1]] }
    return [pscustomobject]@{ Dir = (Join-Path (Join-Path $EdenSaveRoot $prof) $titleId); Key = "$prof@$titleId" }
}

# --- manual resolve mode ---------------------------------------------------
function Invoke-Force {
    $from = $null
    if ($ForceFrom -eq 'peanuts') { $from = 'peanuts' } elseif ($ForceFrom -eq 'eden') { $from = 'eden' }
    else { Log "force: -ForceFrom must be 'peanuts' or 'eden' (got '$ForceFrom')"; return }
    $state = Load-State
    Get-ChildItem -LiteralPath $PeanutsRoot -Directory | Where-Object {
        $_.Name.StartsWith($ForceTitle) -and -not (Is-Ignored $_.Name)
    } | ForEach-Object {
        $set = $_.Name
        if ($set -like '*_device') { Log "force: skip device set $set"; return }
        $ed = Get-EdenDir $set $ForceTitle
        if ($from -eq 'peanuts') {
            if (Copy-Set $_.FullName $ed.Dir "FORCED peanuts->eden $set") {
                $hp = Get-SaveHashes $_.FullName
                Set-StateSide $state 'peanuts' $set $hp; Set-StateSide $state 'eden' $ed.Key $hp
            }
        } else {
            if (Copy-Set $ed.Dir $_.FullName "FORCED eden->peanuts $set") {
                $he = Get-SaveHashes $ed.Dir
                Set-StateSide $state 'eden' $ed.Key $he; Set-StateSide $state 'peanuts' $set $he
            }
        }
    }
    Save-State $state
    Log "force resolve done ($ForceFrom $ForceTitle)"
}

# --- one bridge pass -------------------------------------------------------
function Invoke-BridgePass($state) {
    if (-not (Test-Path -LiteralPath $PeanutsRoot))  { Log "ERROR peanuts root missing: $PeanutsRoot";  return }
    if (-not (Test-Path -LiteralPath $EdenSaveRoot)) { Log "ERROR eden save root missing: $EdenSaveRoot"; return }

    $sets = @()
    Get-ChildItem -LiteralPath $PeanutsRoot -Directory | Where-Object {
        $_.Name -match '^[0-9A-Fa-f]{16}(_user_[0-9a-f]+)?(_device)?$' -and -not (Is-Ignored $_.Name) -and
            $SkipTitles -notcontains $_.Name.Substring(0, 16)
    } | ForEach-Object {
        $n = $_.Name
        if ($n -like '*_device') { Log "skip device-save set $n (no known eden equivalent)"; return }
        if ($n -match '_user_(.+)$' -and -not $ProfileMap.ContainsKey($Matches[1])) {
            Log "skip $n : unmapped peanuts user $($Matches[1]) (add to ProfileMap)"; return
        }
        $sets += [pscustomobject]@{ Name = $n; TitleId = $n.Substring(0,16) }
    }

    foreach ($set in $sets) {
        $pDir = Join-Path $PeanutsRoot $set.Name
        $ed = Get-EdenDir $set.Name $set.TitleId
        $hp = Get-SaveHashes $pDir
        $he = Get-SaveHashes $ed.Dir
        $sp = $state['peanuts']; $se = $state['eden']

        $chP = $false; $chE = $false
        foreach ($k in $hp.Keys) { if (-not $sp.ContainsKey("$($set.Name)|$k") -or $sp["$($set.Name)|$k"] -ne $hp[$k]) { $chP = $true } }
        foreach ($k in @($sp.Keys | Where-Object { $_.StartsWith("$($set.Name)|") })) {
            if (-not $hp.ContainsKey($k.Substring($set.Name.Length + 1))) { $chP = $true }
        }
        foreach ($k in $he.Keys) { if (-not $se.ContainsKey("$($ed.Key)|$k") -or $se["$($ed.Key)|$k"] -ne $he[$k]) { $chE = $true } }
        foreach ($k in @($se.Keys | Where-Object { $_.StartsWith("$($ed.Key)|") })) {
            if (-not $he.ContainsKey($k.Substring($ed.Key.Length + 1))) { $chE = $true }
        }

        if (-not $chP -and -not $chE) { continue }

        # State after a copy: destination gets its fresh post-copy re-hash, source keeps its
        # pre-copy snapshot. If syncthing was still writing the source mid-copy, the next pass
        # then sees one side changed and re-copies instead of a false both-changed CONFLICT.
        if ($hp.Count -eq 0 -and $he.Count -gt 0) {
            if (Copy-Set $ed.Dir $pDir "only eden side has data ($($set.Name))") { Set-StateSide $state 'eden' $ed.Key $he; $h = Get-SaveHashes $pDir; Set-StateSide $state 'peanuts' $set.Name $h }
        } elseif ($he.Count -eq 0 -and $hp.Count -gt 0) {
            if (Copy-Set $pDir $ed.Dir "only peanuts side has data ($($set.Name))") { Set-StateSide $state 'peanuts' $set.Name $hp; $h = Get-SaveHashes $ed.Dir; Set-StateSide $state 'eden' $ed.Key $h }
        } elseif ($chP -and -not $chE) {
            if (Copy-Set $pDir $ed.Dir "peanuts changed ($($set.Name))") { Set-StateSide $state 'peanuts' $set.Name $hp; $h = Get-SaveHashes $ed.Dir; Set-StateSide $state 'eden' $ed.Key $h }
        } elseif ($chE -and -not $chP) {
            if (Copy-Set $ed.Dir $pDir "eden changed ($($set.Name))") { Set-StateSide $state 'eden' $ed.Key $he; $h = Get-SaveHashes $pDir; Set-StateSide $state 'peanuts' $set.Name $h }
        } else {
            Log "CONFLICT $($set.Name): both sides changed since last observation - not copying. Play one side, or resolve with -Once -ForceFrom peanuts|eden -ForceTitle $($set.TitleId)"
            Set-StateSide $state 'peanuts' $set.Name $hp
            Set-StateSide $state 'eden' $ed.Key $he
        }
    }
}

# --- single-instance guard -------------------------------------------------
# Two concurrent bridges race on state.txt and can interleave copies of one save set.
# Lock file with owner PID instead of a named mutex: mutex namespaces split across
# accounts and elevation levels (Global\ vs Local\), so a SYSTEM task instance and a
# manual console run would not see each other. A lock whose owner is gone is taken over.
$lockFile = Join-Path $StateDir 'bridge.lock'
$stale = -not (Test-Path -LiteralPath $lockFile)
if (-not $stale) {
    $owner = 0
    $txt = (Get-Content -LiteralPath $lockFile -ErrorAction SilentlyContinue) -join ''
    # empty/unparseable/unreadable lock: assume a live writer, refuse to start.
    $stale = [int]::TryParse($txt, [ref]$owner) -and -not (Get-Process -Id $owner -ErrorAction SilentlyContinue)
}
if (-not $stale) {
    Log "another peanuts-eden-bridge instance is already running (lock: $lockFile) - exiting"
    return
}
Set-Content -LiteralPath $lockFile -Value $PID

# --- main -----------------------------------------------------------------
Log "=== bridge start (once=$Once force=$ForceFrom/$ForceTitle) ==="
if ($ForceFrom -or $ForceTitle) { Invoke-Force; Log "=== bridge stop ==="; return }

# One pass: fresh state from disk, hash/diff/copy/gate, save. Errors are logged and
# skipped rather than killing the loop - an unattended bridge must survive them.
function Invoke-PassOnce {
    try {
        $s = Load-State
        Invoke-BridgePass $s
        Save-State $s
    } catch {
        Log "ERROR pass failed: $($_.Exception.Message)"
    }
}

if ($Once) { Invoke-PassOnce; Log "=== bridge stop ==="; return }

# Trigger modes (config.ps1): 'poll' = timed passes only; 'watch' = watchers plus a slow
# verification sweep; 'both' = watchers plus a timed sweep at $PollSeconds.
$useWatch     = ($TriggerMode -ne 'poll')
$sweepSeconds = if ($TriggerMode -eq 'watch') { $BackstopSeconds } else { $PollSeconds }

if ($useWatch) {
    # Watchers need both roots to exist; at boot they may not (drive mount / syncthing race).
    while (-not (Test-Path -LiteralPath $PeanutsRoot) -or -not (Test-Path -LiteralPath $EdenSaveRoot)) {
        Log "roots not ready (peanuts=$(Test-Path -LiteralPath $PeanutsRoot), eden=$(Test-Path -LiteralPath $EdenSaveRoot)) - retry in 30s"
        Start-Sleep -Seconds 30
    }
    $filter = [System.IO.NotifyFilters]::FileName -bor [System.IO.NotifyFilters]::DirectoryName -bor
              [System.IO.NotifyFilters]::LastWrite -bor [System.IO.NotifyFilters]::Size
    $watchPeanuts = [System.IO.FileSystemWatcher]::new($PeanutsRoot)
    $watchEden    = [System.IO.FileSystemWatcher]::new($EdenSaveRoot)
    foreach ($w in @($watchPeanuts, $watchEden)) { $w.IncludeSubdirectories = $true; $w.NotifyFilter = $filter }
}
Log "trigger mode '$TriggerMode': timed=${sweepSeconds}s quiet=${DebounceQuietSeconds}s cap=${DebounceMaxSeconds}s"

$quantumMs  = 1000   # blocking kernel wait / sleep tick: idle cost is nothing
$pending    = $false
$firstEvent = $null
$lastEvent  = $null
$lastPass   = [datetime]::MinValue
while ($true) {
    try {
        if ($useWatch) {
            foreach ($w in @($watchPeanuts, $watchEden)) {
                $e = $w.WaitForChanged([System.IO.WatcherChangeTypes]::All, $quantumMs)
                if (-not $e.TimerExpired) {
                    if (-not $pending) { $firstEvent = Get-Date }
                    $pending   = $true
                    $lastEvent = Get-Date
                }
            }
        } else {
            Start-Sleep -Milliseconds $quantumMs
        }
        $now = Get-Date
        $trigger = ''
        if ($useWatch -and $pending) {
            if (($now - $lastEvent).TotalSeconds  -ge $DebounceQuietSeconds -or
                ($now - $firstEvent).TotalSeconds -ge $DebounceMaxSeconds) { $trigger = 'change' }
        }
        if (-not $trigger -and $sweepSeconds -gt 0 -and ($now - $lastPass).TotalSeconds -ge $sweepSeconds) {
            $trigger = 'timed'
        }
        if ($trigger) {
            Log "pass ($trigger)"
            Invoke-PassOnce
            $lastPass = Get-Date
            $pending  = $false; $firstEvent = $null; $lastEvent = $null
        }
    } catch {
        Log "ERROR loop: $($_.Exception.Message) - retry in 30s"
        Start-Sleep -Seconds 30
    }
}
