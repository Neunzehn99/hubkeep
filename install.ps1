<#
.SYNOPSIS
    Installs HubKeep: copies it to an admin-only folder, probes the hub and (with -Config)
    registers the scheduled task.

.DESCRIPTION
    Run in an elevated PowerShell from the extracted release folder. Two stages:

      1. Without -Config: install hubkeep.ps1, run the read-only probe and stop. Nothing is
         sent to the hub except the two read requests.
      2. With -Config: check the config, install it as hubkeep.json, apply it once, and
         register the scheduled task \HubKeep\Apply (SYSTEM) with three triggers:
           - at startup (+30s): full boots
           - at any user's sign-in (+10s): boots with Fast Startup, which are no startup
             for Task Scheduler
           - on resume from sleep (+10s): the hub loses power in standby

    Lian Li L-Connect must be stopped or uninstalled; its service would overwrite the hub.

    Copyright (C) 2026 Neunzehn99. GPL-3.0-or-later, see LICENSE and NOTICE.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install.ps1
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install.ps1 -Config .\my-hub.json
#>
param(
    [string] $Config,
    [string] $InstallDir = (Join-Path $env:ProgramFiles 'HubKeep'),
    [switch] $NoTask
)

$ErrorActionPreference = 'Stop'
$TaskPath = '\HubKeep\'
$TaskName = 'Apply'

function Stop-Install([string] $Message) { Write-Host "ERROR: $Message" -ForegroundColor Red; exit 1 }

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Stop-Install 'run this in an elevated PowerShell (Run as administrator).'
}

$src = Join-Path $PSScriptRoot 'hubkeep.ps1'
if (-not (Test-Path $src)) { Stop-Install "hubkeep.ps1 not found next to install.ps1 ($PSScriptRoot)." }
if ($Config -and -not (Test-Path $Config)) { Stop-Install "Config not found: $Config" }

# Admin-only install folder (the task runs these files as SYSTEM)
$pf = [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\') + '\'
if (-not ([IO.Path]::GetFullPath($InstallDir).StartsWith($pf, [StringComparison]::OrdinalIgnoreCase))) {
    Stop-Install "InstallDir must be below $pf, where standard users cannot change files."
}
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
# Users, Everyone, Authenticated Users must not have any write, delete or permission rights
# (checked by SID, so it works on any Windows display language)
$untrusted = @('S-1-5-32-545', 'S-1-1-0', 'S-1-5-11')
$writeMask = 0x2 -bor 0x4 -bor 0x10 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
$rules = (Get-Acl $InstallDir).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
$writable = $rules | Where-Object {
    $_.AccessControlType -eq 'Allow' -and ($untrusted -contains $_.IdentityReference.Value) -and
    (([int64][int]$_.FileSystemRights -band $writeMask) -ne 0)
}
if ($writable) { Stop-Install "$InstallDir is writable by non-administrators. Fix its permissions first." }

$hk = Join-Path $InstallDir 'hubkeep.ps1'
# Copy content instead of moving, so the files get the install folder's permissions
Set-Content -Path $hk -Value (Get-Content -Raw -Path $src) -Encoding UTF8 -NoNewline
Write-Host "Installed hubkeep.ps1 to $InstallDir"

if (-not $Config) {
    Write-Host ''
    Write-Host 'Stage 1: read-only probe' -ForegroundColor Cyan
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $hk -Probe
    Write-Host ''
    Write-Host 'Nothing was changed on the hub. If the probe says "Supported", write a config (see hubkeep.example.json) and run install.ps1 again with -Config.'
    exit 0
}

Write-Host ''
Write-Host 'Stage 2: check the config' -ForegroundColor Cyan
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $hk -Apply -Config $Config -DryRun
if ($LASTEXITCODE -ne 0) { Stop-Install "the config check failed (exit $LASTEXITCODE). Nothing was sent to the hub." }

$cfgDest = Join-Path $InstallDir 'hubkeep.json'
Set-Content -Path $cfgDest -Value (Get-Content -Raw -Path $Config) -Encoding UTF8 -NoNewline
Write-Host "Installed the config as $cfgDest"

Write-Host ''
Write-Host 'Stage 2: apply once' -ForegroundColor Cyan
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $hk -Apply
if ($LASTEXITCODE -ne 0) { Stop-Install "hubkeep.ps1 exited with $LASTEXITCODE; no task registered. See $InstallDir\logs\hubkeep.log." }

if ($NoTask) { Write-Host 'Done (no scheduled task, -NoTask).'; exit 0 }

$argLine  = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Apply' -f $hk
$action   = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argLine
$startup  = New-ScheduledTaskTrigger -AtStartup
$startup.Delay = 'PT30S'
$logon    = New-ScheduledTaskTrigger -AtLogOn
$logon.Delay = 'PT10S'
# Resume from sleep: Power-Troubleshooter event 1 (S3) and Kernel-Power 507 (modern standby exit)
$evClass  = Get-CimClass -ClassName MSFT_TaskEventTrigger -Namespace 'Root/Microsoft/Windows/TaskScheduler'
$resume   = New-CimInstance -CimClass $evClass -ClientOnly
$resume.Enabled = $true
$resume.Delay = 'PT10S'
$resume.Subscription = @'
<QueryList><Query Id="0" Path="System">
<Select Path="System">*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]</Select>
<Select Path="System">*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=507]]</Select>
</Query></QueryList>
'@
$taskUser = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 3) -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Action $action -Trigger @($startup, $logon, $resume) -Principal $taskUser -Settings $settings `
    -Description 'HubKeep: sets fan counts, RPM sync / fixed speeds and lighting on the Lian Li SL-INF hub at boot, sign-in and resume, then exits.' -Force | Out-Null

Start-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName
Start-Sleep -Seconds 25
$info = Get-ScheduledTaskInfo -TaskPath $TaskPath -TaskName $TaskName
Write-Host ("Scheduled task {0}{1} registered; test run result {2} (0 = OK)." -f $TaskPath, $TaskName, $info.LastTaskResult)
Get-Content (Join-Path $InstallDir 'logs\hubkeep.log') -Tail 6
