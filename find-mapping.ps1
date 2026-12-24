# find-mapping.ps1 - derive config.ps1's $ProfileMap / $DefaultProfile by cross-hashing.
# Read-only: hashes save files on both sides and prints matching pairs; writes nothing,
# touches no state, registers nothing. Safe to re-run any time.
#
# Method = the README's "Deriving the profile mapping" proof, automated: a peanuts save
# set and an eden <profile>/<title> directory whose files hash byte-identical prove that
# pairing. Run it AFTER config.ps1 points at your two roots and BEFORE the bridge's first
# pass - a set the bridge already copied would match its own copy (circular proof).
#
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File .\find-mapping.ps1

$ErrorActionPreference = 'Stop'

# --- config -------------------------------------------------------------------
$configPath = Join-Path $PSScriptRoot 'config.ps1'
if (-not (Test-Path -LiteralPath $configPath)) {
    Write-Host 'config.ps1 not found next to find-mapping.ps1 - run this from the package folder.' -ForegroundColor Red
    exit 1
}
. $configPath

if (-not (Test-Path -LiteralPath $PeanutsRoot)) {
    Write-Host "PeanutsRoot not found: $PeanutsRoot - set it in config.ps1 first." -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $EdenSaveRoot)) {
    Write-Host "EdenSaveRoot not found: $EdenSaveRoot - set it in config.ps1 first." -ForegroundColor Red
    exit 1
}

# --- helpers (mirror peanuts-eden-bridge.ps1; keep ignore list and hashing in parity) ---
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

# 'match' when the two file maps are byte-identical, else why not (for reporting)
function Compare-Sides($peanuts, $eden) {
    if ($peanuts.Count -eq 0 -or $eden.Count -eq 0) { return 'one side has no files' }
    $onlyP = @($peanuts.Keys | Where-Object { -not $eden.ContainsKey($_) })
    $onlyE = @($eden.Keys | Where-Object { -not $peanuts.ContainsKey($_) })
    if ($onlyP.Count -or $onlyE.Count) {
        return ('file lists differ (peanuts-only: {0}, eden-only: {1})' -f $onlyP.Count, $onlyE.Count)
    }
    $diff = @($peanuts.Keys | Where-Object { $peanuts[$_] -ne $eden[$_] })
    if ($diff.Count) {
        return ('content differs in {0}/{1} file(s): {2}' -f $diff.Count, $peanuts.Count, (($diff | Select-Object -First 3) -join ', '))
    }
    return 'match'
}

Write-Host "peanuts root : $PeanutsRoot"
Write-Host "eden root    : $EdenSaveRoot  (profiles = directories directly under it)"
Write-Host ''

# --- peanuts save sets ----------------------------------------------------------
$allDirs = @(Get-ChildItem -LiteralPath $PeanutsRoot -Directory | Where-Object {
    $_.Name -match '^[0-9A-Fa-f]{16}(_user_[0-9a-f]+)?(_device)?$' -and -not (Is-Ignored $_.Name)
})
$sets = @(); $deviceCount = 0
foreach ($d in $allDirs) {
    if ($d.Name -like '*_device') { $deviceCount++; continue }
    $uid = $null
    if ($d.Name -match '_user_(.+)$') { $uid = $Matches[1] }
    $hh = $null
    try { $hh = Get-SaveHashes $d.FullName } catch {
        Write-Host ("WARNING: could not hash {0}: {1} - comparison skipped" -f $d.Name, $_.Exception.Message) -ForegroundColor Yellow
        $hh = $null
    }
    $sets += [pscustomobject]@{ Name = $d.Name; Title = $d.Name.Substring(0, 16); Uid = $uid; Hashes = $hh; HashFailed = ($null -eq $hh) }
}
if ($deviceCount) { Write-Host ("skipped {0} _device set(s) - no known eden equivalent" -f $deviceCount) }
if (-not $sets.Count) { Write-Host 'no peanuts save sets found - nothing to derive.' -ForegroundColor Yellow; exit 0 }

# --- eden candidates (hashed lazily, cached per profile\title) --------------------
$profiles = @(Get-ChildItem -LiteralPath $EdenSaveRoot -Directory | ForEach-Object { $_.Name } | Sort-Object)
if (-not $profiles.Count) {
    Write-Host "no profile directories under $EdenSaveRoot - is EdenSaveRoot pointing at the right level?" -ForegroundColor Red
    exit 1
}
Write-Host ("scanned {0} peanuts save set(s) against {1} eden profile(s): {2}" -f $sets.Count, $profiles.Count, ($profiles -join ', '))
Write-Host ''

$edenCache = @{}
function Get-EdenTitleHashes([string]$profile, [string]$title) {
    $key = "$profile\$title"
    if (-not $edenCache.ContainsKey($key)) {
        $dir = Join-Path (Join-Path $EdenSaveRoot $profile) $title
        try { $edenCache[$key] = Get-SaveHashes $dir } catch {
            Write-Host ("WARNING: could not hash eden {0}\{1}: {2}" -f $profile, $title, $_.Exception.Message) -ForegroundColor Yellow
            $edenCache[$key] = @{}
        }
    }
    return $edenCache[$key]
}

# --- compare every set against every profile dir with that title -------------------
$results = @()
foreach ($s in $sets) {
    $rec = [pscustomobject]@{ Set = $s.Name; Uid = $s.Uid; Matched = @(); Notes = @() }
    if ($s.HashFailed) { $rec.Notes += 'hashing failed - see WARNING above'; $results += $rec; continue }
    if ($s.Hashes.Count -eq 0) { $rec.Notes += 'peanuts set is empty - nothing to compare'; $results += $rec; continue }
    $nearMiss = @()
    foreach ($p in $profiles) {
        $eh = Get-EdenTitleHashes $p $s.Title
        if ($eh.Count -eq 0) { continue }   # no such title dir (or no real files) under this profile
        $verdict = Compare-Sides $s.Hashes $eh
        if ($verdict -eq 'match') { $rec.Matched += $p } else { $nearMiss += ('profile {0}: {1}' -f $p, $verdict) }
    }
    if (-not $rec.Matched.Count) {
        $rec.Notes = if ($nearMiss.Count) { $nearMiss } else { @('eden has no copy of this title under any profile') }
    }
    $results += $rec
}

Write-Host '== per-set results =='
foreach ($r in $results) {
    if ($r.Matched.Count) {
        Write-Host ("  {0}: byte-identical to eden profile(s) {1}" -f $r.Set, ($r.Matched -join ', ')) -ForegroundColor Green
    } else {
        Write-Host ("  {0}: NO byte-identical eden candidate" -f $r.Set) -ForegroundColor Yellow
        foreach ($n in $r.Notes) { Write-Host "      $n" }
    }
}

# --- aggregate: peanuts user -> eden profile ---------------------------------------
$uidMap = @{}
foreach ($r in @($results | Where-Object { $_.Uid -and $_.Matched.Count })) {
    foreach ($p in $r.Matched) {
        if (-not $uidMap.ContainsKey($r.Uid)) { $uidMap[$r.Uid] = @{} }
        if (-not $uidMap[$r.Uid].ContainsKey($p)) { $uidMap[$r.Uid][$p] = @() }
        $uidMap[$r.Uid][$p] += $r.Set.Substring(0, 16)
    }
}

Write-Host ''
Write-Host '== derived user mappings =='
foreach ($uid in (@($uidMap.Keys) | Sort-Object)) {
    $profs = @($uidMap[$uid].Keys | Sort-Object)
    foreach ($p in $profs) {
        Write-Host ("  {0} -> {1}   (titles: {2})" -f $uid, $p, (@($uidMap[$uid][$p]) -join ', '))
    }
    if ($profs.Count -gt 1) {
        Write-Host "  ^ this peanuts user matched MULTIPLE profiles (duplicate content on the eden side?) - verify manually." -ForegroundColor Yellow
    }
    if ($ProfileMap.ContainsKey($uid) -and $profs.Count -eq 1 -and $ProfileMap[$uid] -ne $profs[0]) {
        Write-Host ("  ^ config.ps1 currently maps this user to {0} - contradicts the evidence." -f $ProfileMap[$uid]) -ForegroundColor Yellow
    }
}
$unproven = @($results | Where-Object { $_.Uid } | ForEach-Object { $_.Uid } | Select-Object -Unique |
    Where-Object { -not $uidMap.ContainsKey($_) })
if ($unproven.Count) {
    Write-Host ('  no byte-identical eden content for peanuts user(s): ' + ($unproven -join ', ')) -ForegroundColor Yellow
}

# --- first-user sets: evidence for $DefaultProfile -----------------------------------
Write-Host ''
Write-Host "== first-user sets (evidence for the configured DefaultProfile: $DefaultProfile) =="
$defaultRecommend = $null
$fuSets = @($results | Where-Object { -not $_.Uid })
if (-not $fuSets.Count) {
    Write-Host ('  none found - $DefaultProfile stays an unverified assumption.')
} else {
    $evidence = @()
    foreach ($r in $fuSets) {
        if ($r.Matched.Count -eq 1) { $evidence += $r.Matched[0] }
        elseif ($r.Matched.Count -gt 1) { $evidence += 'AMBIGUOUS' }
    }
    $distinct = @($evidence | Where-Object { $_ -ne 'AMBIGUOUS' } | Select-Object -Unique)
    if ($evidence -contains 'AMBIGUOUS' -or $distinct.Count -gt 1) {
        Write-Host '  evidence inconsistent (a set matched multiple profiles, or sets disagree) - keep the configured value and investigate manually.' -ForegroundColor Yellow
    } elseif ($distinct.Count -eq 1) {
        $defaultRecommend = $distinct[0]
        if ($defaultRecommend -eq $DefaultProfile) {
            Write-Host "  confirms the configured profile: $DefaultProfile" -ForegroundColor Green
        } else {
            Write-Host ("  evidence points to '{0}', config says '{1}' - verify, then update config.ps1." -f $defaultRecommend, $DefaultProfile) -ForegroundColor Yellow
        }
    } else {
        Write-Host '  no first-user set matched any eden profile - nothing to confirm; keep configured value.' -ForegroundColor Yellow
    }
    Write-Host ('  configured DefaultProfile directory exists: ' + (Test-Path -LiteralPath (Join-Path $EdenSaveRoot $DefaultProfile)))
}

# --- paste-ready ---------------------------------------------------------------------
Write-Host ''
Write-Host '== paste-ready config.ps1 lines =='
if ($uidMap.Count) {
    Write-Host '$ProfileMap = @{'
    foreach ($uid in (@($uidMap.Keys) | Sort-Object)) {
        $profs = @($uidMap[$uid].Keys | Sort-Object)
        if ($profs.Count -gt 1) {
            Write-Host ("    # AMBIGUOUS user ${uid}: matched $($profs -join ' and ') - verify, then pick one:")
            foreach ($p in $profs) { Write-Host ("    #   '{0}' = '{1}'" -f $uid, $p) }
        } else {
            Write-Host ("    '{0}' = '{1}'" -f $uid, $profs[0])
        }
    }
    Write-Host '}'
} else {
    Write-Host '# no user mappings could be proven - see results above'
}
if ($defaultRecommend) {
    Write-Host ("`$DefaultProfile = '{0}'" -f $defaultRecommend)
} else {
    Write-Host ("# `$DefaultProfile: keep '$DefaultProfile' (no conclusive evidence)")
}
Write-Host ''
Write-Host 'note: nothing was written or modified. Treat matches for sets the bridge already'
Write-Host 'copied as circular - run this before its first pass, or re-derive from untouched titles.'