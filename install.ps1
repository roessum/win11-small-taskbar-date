# install.ps1 - toggle ClockIt autostart (self-detecting: install if absent, uninstall if present).
#
# The hook lives only in the running explorer, so it must be re-applied whenever the shell (re)starts.
# This registers one scheduled task with TWO triggers that run clockit.exe (silently, no window):
#   - at logon (+15s), so the date is there every time you sign in
#   - on Windows event Winlogon/1002 "the shell stopped unexpectedly" (+5s), so it comes straight
#     back if explorer crashes or is restarted mid-session
# (Taskbar rebuilds that don't restart explorer are handled by clockit.dll's own self-healing.)
#
#   .\install.ps1              -> toggle (install if not installed, uninstall if installed)
#   .\install.ps1 -Install     -> force install
#   .\install.ps1 -Uninstall   -> force uninstall (also unloads the hook now)
#   .\install.ps1 -Elevated    -> on install, run the task elevated (only if injection needs admin)
#   .\install.ps1 -Silent      -> no console output (for automation)

[CmdletBinding()]
param([switch]$Install, [switch]$Uninstall, [switch]$Elevated, [switch]$Silent)

$ErrorActionPreference = 'Stop'
$taskName = 'ClockIt'
$dir      = $PSScriptRoot
$exe      = Join-Path $dir 'clockit.exe'

function Say($m) { if (-not $Silent) { Write-Host $m } }
function Test-Installed { [bool](Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) }

if ($Install -and $Uninstall) { throw "Pass only one of -Install / -Uninstall (or neither to toggle)." }

$installed = Test-Installed
if     ($Uninstall) { $action = 'uninstall' }
elseif ($Install)   { $action = 'install' }
else                { $action = if ($installed) { 'uninstall' } else { 'install' } }

Say ("ClockIt autostart is currently: {0}" -f $(if ($installed) { 'INSTALLED' } else { 'not installed' }))
Say ("-> {0}`n" -f $action.ToUpper())

# =====================  UNINSTALL  =====================
if ($action -eq 'uninstall') {
    if (Test-Path $exe) { Start-Process -FilePath $exe -ArgumentList '-u' -Wait | Out-Null }  # unload now
    try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop }
    catch {
        if (Test-Installed) {
            Say "WARNING: could not remove the task: $($_.Exception.Message)"
            Say "It was created by an ELEVATED process, so only an administrator can delete it."
            Say "Remove it once from an elevated PowerShell, then this script works without admin:"
            Say "    schtasks /delete /tn `"$taskName`" /f"
            Say "(The hook itself has already been unloaded.)"
            exit 1
        }
    }
    Say "ClockIt autostart removed and the hook unloaded."
    return
}

# =====================  INSTALL  =====================
if (-not (Test-Path $exe)) { throw "clockit.exe not found in $dir - run .\build.ps1 first." }

# Action: run clockit.exe (GUI, silent). It finds clockit.dll next to itself.
$taskAction = New-ScheduledTaskAction -Execute $exe -WorkingDirectory $dir

# Trigger 1: at logon for this user, delayed so the shell/clock is fully up.
$logon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$logon.Delay = 'PT15S'

# Trigger 2: on Winlogon event 1002 ("the shell stopped unexpectedly and ... was restarted").
$evtClass = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskEventTrigger'
$shellRestart = New-CimInstance -CimClass $evtClass -ClientOnly
$shellRestart.Enabled = $true
$shellRestart.Delay = 'PT5S'
$shellRestart.Subscription =
    "<QueryList><Query Id='0' Path='Application'>" +
    "<Select Path='Application'>*[System[(Provider[@Name='Microsoft-Windows-Winlogon'] or Provider[@EventSourceName='Winlogon']) and (EventID=1002)]]</Select>" +
    "</Query></QueryList>"

$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 1)

$runLevel = if ($Elevated) { 'Highest' } else { 'Limited' }
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel $runLevel

try {
    Register-ScheduledTask -TaskName $taskName -Action $taskAction -Trigger @($logon, $shellRestart) `
        -Settings $settings -Principal $principal -Force -ErrorAction Stop | Out-Null
}
catch {
    Say "WARNING: could not register the task: $($_.Exception.Message)"
    Say "A leftover task from an elevated run may be blocking it. Remove it once from an elevated"
    Say "PowerShell, then re-run this script (no admin needed afterwards):"
    Say "    schtasks /delete /tn `"$taskName`" /f"
    exit 1
}

# Apply it right now too, so the date shows without waiting for the next logon.
Start-Process -FilePath $exe -Wait | Out-Null

Say "ClockIt autostart installed (task '$taskName'):"
Say "  runs : $exe"
Say "  when : at logon (+15s) and on shell restart (Winlogon 1002, +5s)"
Say "  level: $runLevel"
Say "  and injected now - the date is on the clock already."
