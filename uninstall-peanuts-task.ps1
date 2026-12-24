# uninstall-peanuts-task.ps1 - one-shot: stop and remove the peanuts-eden-bridge scheduled task.
# Run from the package folder as Administrator:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\uninstall-peanuts-task.ps1
# Touches only the task registration and any running bridge process. Deliberately left
# alone: your saves, the package's state/ folder (log/state/lock), and the scripts here.

$ErrorActionPreference = 'Stop'
$TaskName = 'peanuts-eden-bridge'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'NOT ELEVATED - close this, open Windows PowerShell as Administrator (right-click Start), and re-run the same command.' -ForegroundColor Red
    exit 1
}

$configPath = Join-Path $PSScriptRoot 'config.ps1'
if (-not (Test-Path -LiteralPath $configPath)) { Write-Host "Missing: $configPath" -ForegroundColor Red; exit 1 }
. $configPath   # provides $StateDir

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $task) {
    Write-Host "No task named '$TaskName' is registered - nothing to remove."
} else {
    try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch { }
    Start-Sleep -Seconds 2
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Task '$TaskName' stopped and removed."
}

# Safety net: a bridge process Task Scheduler lost track of would still be alive,
# holding bridge.lock. Kill it only if its command line really is the bridge -
# PIDs get reused, and machines have other long-lived PowerShell instances.
$lock = Join-Path $StateDir 'bridge.lock'
if (Test-Path -LiteralPath $lock) {
    $ownerPid = 0
    $txt = (Get-Content -LiteralPath $lock -ErrorAction SilentlyContinue) -join ''
    if ([int]::TryParse($txt, [ref]$ownerPid) -and (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)) {
        $cl = ''
        try { $cl = (Get-CimInstance Win32_Process -Filter "ProcessId=$ownerPid" -ErrorAction Stop).CommandLine } catch { }
        if ($cl -like '*peanuts-eden-bridge*') {
            Stop-Process -Id $ownerPid -Force
            Write-Host "Killed stray bridge process PID $ownerPid."
        } else {
            Write-Host "Warning: lock names live PID $ownerPid but it is not a peanuts-eden-bridge process (reused PID?) - left alone." -ForegroundColor Yellow
        }
    }
}

Write-Host 'Uninstall complete. Saves and the package folder (including state/) were not touched.'