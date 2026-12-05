<#
.SYNOPSIS
    Removes HubKeep: the scheduled task \HubKeep\Apply and the install folder.

.DESCRIPTION
    Run in an elevated PowerShell. The hub keeps its current settings while it has power and
    starts with its built-in defaults (rainbow lighting, its own speeds) after the next full
    power loss. If ports were on motherboard RPM sync, they stay on it until then.

    Copyright (C) 2026 Neunzehn99. GPL-3.0-or-later, see LICENSE and NOTICE.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
#>
param(
    [string] $InstallDir = (Join-Path $env:ProgramFiles 'HubKeep')
)

$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'ERROR: run this in an elevated PowerShell (Run as administrator).' -ForegroundColor Red
    exit 1
}

$task = Get-ScheduledTask -TaskPath '\HubKeep\' -TaskName 'Apply' -ErrorAction SilentlyContinue
if ($task) {
    Unregister-ScheduledTask -TaskPath '\HubKeep\' -TaskName 'Apply' -Confirm:$false
    Write-Host 'Removed scheduled task \HubKeep\Apply.'
} else {
    Write-Host 'Scheduled task \HubKeep\Apply not found.'
}

# Remove the now empty task folder (ignored if other tasks still live there)
try {
    $svc = New-Object -ComObject 'Schedule.Service'
    $svc.Connect()
    $svc.GetFolder('\').DeleteFolder('HubKeep', 0)
} catch { }

if (Test-Path (Join-Path $InstallDir 'hubkeep.ps1')) {
    Remove-Item -LiteralPath $InstallDir -Recurse -Force
    Write-Host "Removed $InstallDir (including config and logs)."
} elseif (Test-Path $InstallDir) {
    Write-Host "$InstallDir exists but does not contain hubkeep.ps1; left untouched."
} else {
    Write-Host "$InstallDir not found."
}
