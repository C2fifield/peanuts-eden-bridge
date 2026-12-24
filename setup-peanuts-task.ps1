# setup-peanuts-task.ps1 - (re)create the peanuts-eden-bridge scheduled task from this folder's location.
# Run as Administrator:  powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-peanuts-task.ps1
# Registers: at startup, SYSTEM, no execution-time limit, single instance. The task points at
# peanuts-eden-bridge.ps1 in THIS folder, so the package can live anywhere on the machine.
# Before registering: stops any existing instance (never two loops), and carries over
# state.txt from config's $LegacyStateDir once. Then starts the task and prints the verdict.

$ErrorActionPreference = 'Stop'
$TaskName = 'peanuts-eden-bridge'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'NOT ELEVATED - close this, open Windows PowerShell as Administrator (right-click Start), and re-run the same command.' -ForegroundColor Red
    exit 1
}

$BridgeScript = Join-Path $PSScriptRoot 'peanuts-eden-bridge.ps1'
$configPath   = Join-Path $PSScriptRoot 'config.ps1'
foreach ($f in @($BridgeScript, $configPath)) {
    if (-not (Test-Path -LiteralPath $f)) { Write-Host "Missing: $f" -ForegroundColor Red; exit 1 }
}
if (-not (Select-String -Path $BridgeScript -Pattern 'lockFile' -Quiet)) {
    Write-Host "$BridgeScript has no lock-file guard - old or wrong copy of the package?" -ForegroundColor Red
    exit 1
}
. $configPath   # provides $StateDir and $LegacyStateDir

# Stop any tracked instance first: re-registering under a running loop would leave two bridges.
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch { }
    Start-Sleep -Seconds 2
    Write-Host "Stopped existing instance of '$TaskName'."
}

# One-time state carryover from an older deployment. Keeps today's converged hashes;
# a cold start would instead log one harmless round of bootstrap CONFLICT lines.
if ($LegacyStateDir) {
    if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir | Out-Null }
    $old = Join-Path $LegacyStateDir 'state.txt'
    $new = Join-Path $StateDir 'state.txt'
    if ((Test-Path -LiteralPath $old) -and -not (Test-Path -LiteralPath $new)) {
        Copy-Item -LiteralPath $old -Destination $new
        Write-Host "Carried over state.txt from $LegacyStateDir."
    }
}

$action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $BridgeScript)
$trigger   = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount
# ExecutionTimeLimit Zero = no limit: the bridge loops forever and must never be killed at 72h.
$settings  = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Write-Host "Task '$TaskName' registered: at startup, SYSTEM, no time limit -> $BridgeScript"

Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 12
$log = Join-Path $StateDir 'bridge.log'
if (Test-Path -LiteralPath $log) {
    Write-Host '--- bridge.log tail ---'
    Get-Content -LiteralPath $log | Select-Object -Last 6
} else {
    Write-Host "No $log yet - check Task Scheduler for '$TaskName' status." -ForegroundColor Yellow
}