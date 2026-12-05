<#
.SYNOPSIS
    HubKeep: configures a Lian Li UNI HUB SL-INF (wired UNI FAN SL Infinity controller, USB
    0CF2:A102) once - fan counts, motherboard RPM sync or fixed speed per port, and a lighting
    effect - then exits.

.DESCRIPTION
    The hub keeps its settings only while it has power. After a full power loss it starts with
    its built-in rainbow effect and its own default speeds. HubKeep sends the configured state
    and exits; install.ps1 sets up a scheduled task that runs it at every boot, sign-in and
    resume from standby.

    Fan curves are not HubKeep's job. A port in "sync" mode follows the motherboard fan header
    the hub's PWM cable is plugged into, so the curve runs in the BIOS (or in any software that
    controls that header) and keeps working when no program runs at all.

    Modes:
      -Probe  (default) Lists Lian Li HID devices, and on a supported hub reads the firmware ID
              and the RPM of all four ports. Sends only the two read requests. Changes nothing.
      -Apply  Reads -Config (JSON, see hubkeep.example.json), checks it, sends it to the hub
              and reads the RPM back.
              With -DryRun: checks the config and prints every command it would send, without
              opening the hub.

    Never: sends any command outside fan count, RPM sync, fixed speed, lighting colours, lighting
    effect and the lighting commit; talks to any other device than 0CF2:A102 with the expected
    firmware ID; runs while Lian Li L-Connect's service is active (it would overwrite the state).

    No administrator rights are needed for the hub itself; the scheduled task runs as SYSTEM.

    Copyright (C) 2026 Neunzehn99. GPL-3.0-or-later, see LICENSE and NOTICE.

.EXAMPLE
    .\hubkeep.ps1 -Probe
.EXAMPLE
    .\hubkeep.ps1 -Apply -Config .\hubkeep.json
#>
[CmdletBinding(DefaultParameterSetName = 'Probe')]
param(
    [Parameter(ParameterSetName = 'Probe')] [switch] $Probe,
    [Parameter(ParameterSetName = 'Apply', Mandatory)] [switch] $Apply,
    [Parameter(ParameterSetName = 'Apply')] [string] $Config,
    [Parameter(ParameterSetName = 'Apply')] [switch] $DryRun,
    [int] $WaitSeconds = 60
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 has no $PSScriptRoot in param() defaults, so the default is set here
if (-not $Config) { $Config = Join-Path $PSScriptRoot 'hubkeep.json' }
$Version = '0.1.0'
$LogDir  = Join-Path $PSScriptRoot 'logs'
$LogFile = Join-Path $LogDir 'hubkeep.log'

$VID = 0x0CF2
$PID_SLINF = 0xA102
$REPORT_ID = 0xE0
# Firmware ID of the SL Infinity hub: customer, project, major, minor (the fifth byte is the version)
$FW_EXPECTED = @(0xE0, 0x50, 0x80, 0xC4)
$MAX_FANS = 4          # per port on this hub
$PALETTE = 4           # colour slots per fan for palette effects
$LEDS_INNER = 8        # per fan
$LEDS_OUTER = 12       # per fan
$CMD_DELAY_MS = 100

# Lighting effects on the SL-INF hub (mode byte). Runway is tested on hardware; the others follow
# the mapping in sgtaziz/lian-li-linux and are marked untested in the README.
$Effects = [ordered]@{
    'Off' = 0; 'Static' = 1; 'Breathing' = 2; 'RainbowMorph' = 4; 'Rainbow' = 5
    'ColorCycle' = 24; 'Meteor' = 25; 'Runway' = 26
}
$PerFanColourEffects = @('Static', 'Breathing')
$SpeedBytes = @(2, 1, 0, 255, 254)       # level 0..4 (L-Connect 0/25/50/75/100 %)
$BrightnessBytes = @(4, 3, 2, 1, 0)      # level 0..4 (L-Connect 0/25/50/75/100 %)

# --- logging -------------------------------------------------------------------------
function Write-Log([string] $Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    try {
        if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir | Out-Null }
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch { }
}
function Limit-Log {
    try {
        if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 256KB)) {
            $keep = Get-Content $LogFile -Tail 1000
            Set-Content -Path $LogFile -Value $keep -Encoding UTF8
        }
    } catch { }
}

# --- config --------------------------------------------------------------------------
function Read-HubConfig([string] $Path) {
    if (-not (Test-Path $Path)) { throw "Config not found: $Path" }
    $c = Get-Content -Raw -Path $Path | ConvertFrom-Json
    $ports = @{}
    if (-not $c.ports) { throw 'Config: "ports" is missing.' }
    foreach ($p in @($c.ports)) {
        $n = [int]$p.port
        if ($n -lt 1 -or $n -gt 4) { throw "Config: port $n out of range (1-4)." }
        if ($ports.ContainsKey($n)) { throw "Config: port $n listed twice." }
        $entry = @{ Port = $n; Fans = $null; Mode = $null; Percent = $null }
        if ($null -ne $p.fans) {
            $f = [int]$p.fans
            if ($f -lt 0 -or $f -gt $MAX_FANS) { throw "Config: port $n fans $f out of range (0-$MAX_FANS)." }
            $entry.Fans = $f
        }
        if ($null -ne $p.speed) {
            if ("$($p.speed)" -eq 'sync') { $entry.Mode = 'sync' }
            elseif ("$($p.speed)" -match '^\d{1,3}$' -and [int]$p.speed -le 100) { $entry.Mode = 'fixed'; $entry.Percent = [int]$p.speed }
            else { throw "Config: port $n speed must be ""sync"" or 0-100 (percent), got '$($p.speed)'." }
        }
        $ports[$n] = $entry
    }
    $light = $null
    if ($c.lighting) {
        $l = $c.lighting
        $eff = "$($l.effect)"
        $key = @($Effects.Keys | Where-Object { $_ -eq $eff })
        if ($key.Count -ne 1) { throw "Config: lighting effect '$eff' unknown. Known: $($Effects.Keys -join ', ')." }
        $cols = @()
        foreach ($hex in @($l.colors)) {
            if ("$hex" -notmatch '^#?[0-9A-Fa-f]{6}$') { throw "Config: colour '$hex' is not #RRGGBB." }
            $h = "$hex".TrimStart('#')
            $cols += ,@([Convert]::ToByte($h.Substring(0, 2), 16), [Convert]::ToByte($h.Substring(2, 2), 16), [Convert]::ToByte($h.Substring(4, 2), 16))
        }
        if ($eff -ne 'Off' -and $eff -notlike 'Rainbow*' -and $cols.Count -eq 0) { throw "Config: effect $eff needs at least one colour." }
        if ($cols.Count -gt 4) { throw 'Config: at most 4 colours.' }
        $speed = 2; if ($null -ne $l.speed) { $speed = [int]$l.speed }
        $bright = 4; if ($null -ne $l.brightness) { $bright = [int]$l.brightness }
        if ($speed -lt 0 -or $speed -gt 4) { throw 'Config: lighting speed must be 0-4.' }
        if ($bright -lt 0 -or $bright -gt 4) { throw 'Config: lighting brightness must be 0-4.' }
        $dir = 0
        if ($l.direction) {
            switch ("$($l.direction)") { 'right' { $dir = 0 } 'left' { $dir = 1 } default { throw 'Config: lighting direction must be "right" or "left".' } }
        }
        $light = @{ Effect = $key[0]; Mode = $Effects[$key[0]]; Colors = $cols; Speed = $speed; Brightness = $bright; Direction = $dir }
    }
    if ($light) {
        foreach ($n in 1..4) {
            if (-not $ports.ContainsKey($n) -or $null -eq $ports[$n].Fans) { throw "Config: lighting needs ""fans"" for every port (port $n missing)." }
        }
    }
    return @{ Ports = $ports; Lighting = $light }
}

# --- HID interop ---------------------------------------------------------------------
if (-not ('HubKeep.Hid' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace HubKeep {
    public class HidInfo {
        public string Path; public ushort Vid; public ushort Pid; public string Product;
        public ushort UsagePage; public ushort Usage; public ushort InLen; public ushort OutLen; public ushort FeatLen;
    }
    public static class Hid {
        [DllImport("hid.dll")] static extern void HidD_GetHidGuid(out Guid g);
        [DllImport("setupapi.dll", SetLastError = true)] static extern IntPtr SetupDiGetClassDevs(ref Guid g, IntPtr e, IntPtr hwnd, uint flags);
        [StructLayout(LayoutKind.Sequential)] struct SP_DEVICE_INTERFACE_DATA { public int cbSize; public Guid g; public int Flags; public IntPtr Reserved; }
        [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiEnumDeviceInterfaces(IntPtr h, IntPtr d, ref Guid g, uint i, ref SP_DEVICE_INTERFACE_DATA did);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool SetupDiGetDeviceInterfaceDetail(IntPtr h, ref SP_DEVICE_INTERFACE_DATA did, IntPtr detail, int size, out int req, IntPtr dev);
        [DllImport("setupapi.dll")] static extern bool SetupDiDestroyDeviceInfoList(IntPtr h);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern SafeFileHandle CreateFile(string n, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteFile(SafeFileHandle h, byte[] b, int len, out int written, IntPtr ovl);
        [StructLayout(LayoutKind.Sequential)] struct HIDD_ATTRIBUTES { public int Size; public ushort VendorID; public ushort ProductID; public ushort VersionNumber; }
        [DllImport("hid.dll")] static extern bool HidD_GetAttributes(SafeFileHandle h, ref HIDD_ATTRIBUTES a);
        [DllImport("hid.dll", CharSet = CharSet.Unicode)] static extern bool HidD_GetProductString(SafeFileHandle h, byte[] b, int len);
        [DllImport("hid.dll")] static extern bool HidD_GetPreparsedData(SafeFileHandle h, out IntPtr p);
        [DllImport("hid.dll")] static extern bool HidD_FreePreparsedData(IntPtr p);
        [StructLayout(LayoutKind.Sequential)] struct HIDP_CAPS {
            public ushort Usage, UsagePage, InputReportByteLength, OutputReportByteLength, FeatureReportByteLength;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 17)] public ushort[] Reserved;
            public ushort NumberLinkCollectionNodes, NumberInputButtonCaps, NumberInputValueCaps, NumberInputDataIndices,
                NumberOutputButtonCaps, NumberOutputValueCaps, NumberOutputDataIndices,
                NumberFeatureButtonCaps, NumberFeatureValueCaps, NumberFeatureDataIndices;
        }
        [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr p, ref HIDP_CAPS c);
        [DllImport("hid.dll", SetLastError = true)] static extern bool HidD_SetFeature(SafeFileHandle h, byte[] b, int len);
        [DllImport("hid.dll", SetLastError = true)] static extern bool HidD_GetInputReport(SafeFileHandle h, byte[] b, int len);

        public static List<HidInfo> Find(ushort vid) {
            var list = new List<HidInfo>();
            Guid g; HidD_GetHidGuid(out g);
            IntPtr set = SetupDiGetClassDevs(ref g, IntPtr.Zero, IntPtr.Zero, 0x12); // PRESENT | DEVICEINTERFACE
            try {
                for (uint i = 0; ; i++) {
                    var did = new SP_DEVICE_INTERFACE_DATA(); did.cbSize = Marshal.SizeOf(did);
                    if (!SetupDiEnumDeviceInterfaces(set, IntPtr.Zero, ref g, i, ref did)) break;
                    int req; SetupDiGetDeviceInterfaceDetail(set, ref did, IntPtr.Zero, 0, out req, IntPtr.Zero);
                    IntPtr buf = Marshal.AllocHGlobal(req);
                    try {
                        Marshal.WriteInt32(buf, IntPtr.Size == 8 ? 8 : 6);
                        if (!SetupDiGetDeviceInterfaceDetail(set, ref did, buf, req, out req, IntPtr.Zero)) continue;
                        string path = Marshal.PtrToStringUni(new IntPtr(buf.ToInt64() + 4));
                        using (var h = CreateFile(path, 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
                            if (h.IsInvalid) continue;
                            var a = new HIDD_ATTRIBUTES(); a.Size = Marshal.SizeOf(a);
                            if (!HidD_GetAttributes(h, ref a) || a.VendorID != vid) continue;
                            var info = new HidInfo { Path = path, Vid = a.VendorID, Pid = a.ProductID };
                            var ps = new byte[256];
                            if (HidD_GetProductString(h, ps, ps.Length)) info.Product = System.Text.Encoding.Unicode.GetString(ps).TrimEnd('\0');
                            IntPtr pp;
                            if (HidD_GetPreparsedData(h, out pp)) {
                                var c = new HIDP_CAPS();
                                HidP_GetCaps(pp, ref c);
                                HidD_FreePreparsedData(pp);
                                info.UsagePage = c.UsagePage; info.Usage = c.Usage;
                                info.InLen = c.InputReportByteLength; info.OutLen = c.OutputReportByteLength; info.FeatLen = c.FeatureReportByteLength;
                            }
                            list.Add(info);
                        }
                    } finally { Marshal.FreeHGlobal(buf); }
                }
            } finally { SetupDiDestroyDeviceInfoList(set); }
            return list;
        }

        public static SafeFileHandle Open(string path) {
            var h = CreateFile(path, 0xC0000000u, 3, IntPtr.Zero, 3, 0, IntPtr.Zero); // GENERIC_READ | GENERIC_WRITE
            if (h.IsInvalid) throw new Exception("Cannot open the hub: Win32 error " + Marshal.GetLastWin32Error());
            return h;
        }
        public static void SetFeature(SafeFileHandle h, int len, byte[] cmd) {
            var buf = new byte[len]; Array.Copy(cmd, buf, Math.Min(cmd.Length, len));
            if (!HidD_SetFeature(h, buf, len)) throw new Exception("SetFeature " + BitConverter.ToString(cmd) + " failed: Win32 error " + Marshal.GetLastWin32Error());
        }
        public static void Write(SafeFileHandle h, int len, byte[] data) {
            if (data.Length > len) throw new Exception("Output report too long: " + data.Length + " > " + len);
            var buf = new byte[len]; Array.Copy(data, buf, data.Length);
            int written;
            if (!WriteFile(h, buf, len, out written, IntPtr.Zero)) throw new Exception("Output report failed: Win32 error " + Marshal.GetLastWin32Error());
            if (written != len) throw new Exception("Output report incomplete: " + written + "/" + len);
        }
        public static byte[] GetInput(SafeFileHandle h, int len, byte reportId) {
            var buf = new byte[len]; buf[0] = reportId;
            if (!HidD_GetInputReport(h, buf, len)) throw new Exception("GetInputReport failed: Win32 error " + Marshal.GetLastWin32Error());
            return buf;
        }
    }
}
'@
}

# --- hub commands --------------------------------------------------------------------
function Format-Hex([byte[]] $b) { ($b | ForEach-Object { '{0:X2}' -f $_ }) -join ' ' }
function Send-Feature([byte[]] $Cmd) {
    if ($DryRun) { Write-Log ("  feature: " + (Format-Hex $Cmd)); return }
    [HubKeep.Hid]::SetFeature($script:h, $script:dev.FeatLen, $Cmd)
    Start-Sleep -Milliseconds $CMD_DELAY_MS
}
function Read-Firmware {
    Send-Feature ([byte[]]($REPORT_ID, 0x50, 0x01))
    $b = [HubKeep.Hid]::GetInput($script:h, $script:dev.InLen, $REPORT_ID)
    return [byte[]]$b[1..5]
}
function Read-Rpm {
    Send-Feature ([byte[]]($REPORT_ID, 0x50, 0x00))
    $b = [HubKeep.Hid]::GetInput($script:h, $script:dev.InLen, $REPORT_ID)
    return @(for ($i = 0; $i -lt 4; $i++) { ([int]$b[1 + 2 * $i] -shl 8) -bor $b[2 + 2 * $i] })
}
function Format-Rpm($r) { 'Port1 {0} Port2 {1} Port3 {2} Port4 {3} RPM' -f $r[0], $r[1], $r[2], $r[3] }

function Set-FanCount([int] $Port, [int] $Fans) {
    Send-Feature ([byte[]]($REPORT_ID, 0x10, 0x60, $Port, $Fans, 0x00))
}
function Set-Sync([int] $Port, [bool] $On) {
    $bit = $Port - 1
    $b = [byte]((0x10 -shl $bit) -bor $(if ($On) { 1 -shl $bit } else { 0 }))
    Send-Feature ([byte[]]($REPORT_ID, 0x10, 0x62, $b, 0x00, 0x00))
}
function Set-FixedSpeed([int] $Port, [int] $Percent) {
    Send-Feature ([byte[]]($REPORT_ID, (0x20 -bor ($Port - 1)), 0x00, $Percent))
}
function Get-RingColours($Light, [int] $LedsPerFan) {
    # Returns a flat list of [r,g,b] for all $MAX_FANS fans of a port.
    $out = New-Object System.Collections.Generic.List[object]
    $cols = $Light.Colors
    if ($PerFanColourEffects -contains $Light.Effect) {
        for ($fan = 0; $fan -lt $MAX_FANS; $fan++) {
            $c = $cols[$fan % $cols.Count]
            for ($led = 0; $led -lt $LedsPerFan; $led++) { $out.Add($c) }
        }
    } else {
        for ($fan = 0; $fan -lt $MAX_FANS; $fan++) {
            for ($slot = 0; $slot -lt $PALETTE; $slot++) {
                if ($slot -lt $cols.Count) { $out.Add($cols[$slot]) } else { $out.Add(@([byte]0, [byte]0, [byte]0)) }
            }
        }
    }
    return $out
}
function Send-Ring([int] $Channel, $Light, [int] $LedsPerFan) {
    $data = New-Object System.Collections.Generic.List[byte]
    $data.Add([byte]$REPORT_ID); $data.Add([byte](0x30 -bor $Channel))
    foreach ($c in (Get-RingColours $Light $LedsPerFan)) {
        # The hub expects red, blue, green
        $data.Add([byte]$c[0]); $data.Add([byte]$c[2]); $data.Add([byte]$c[1])
    }
    if ($DryRun) { Write-Log ("  output:  " + (Format-Hex $data.ToArray()) + " ({0} bytes)" -f $data.Count) }
    else {
        [HubKeep.Hid]::Write($script:h, $script:dev.OutLen, $data.ToArray())
        Start-Sleep -Milliseconds $CMD_DELAY_MS
    }
    Send-Feature ([byte[]]($REPORT_ID, (0x10 -bor $Channel), $Light.Mode, $SpeedBytes[$Light.Speed], $Light.Direction, $BrightnessBytes[$Light.Brightness]))
}
function Set-Lighting([int] $Port, [int] $Fans, $Light) {
    $inner = ($Port - 1) * 2
    Send-Ring $inner $Light $LEDS_INNER
    Send-Ring ($inner + 1) $Light $LEDS_OUTER
    Set-FanCount $Port $Fans
    Send-Feature ([byte[]]($REPORT_ID, 0x60, 0x00, 0x01))   # commit
}

function Invoke-Config($cfg) {
    # 1. Fan counts
    foreach ($n in 1..4) {
        if ($cfg.Ports.ContainsKey($n) -and $null -ne $cfg.Ports[$n].Fans) { Set-FanCount $n $cfg.Ports[$n].Fans }
    }
    # 2. Speeds: sync first, fixed speeds after sync is off
    foreach ($n in 1..4) {
        if (-not $cfg.Ports.ContainsKey($n)) { continue }
        $e = $cfg.Ports[$n]
        if ($e.Mode -eq 'sync') { Set-Sync $n $true }
        elseif ($e.Mode -eq 'fixed') { Set-Sync $n $false; Set-FixedSpeed $n $e.Percent }
    }
    # 3. Lighting
    if ($cfg.Lighting) {
        foreach ($n in 1..4) { Set-Lighting $n $cfg.Ports[$n].Fans $cfg.Lighting }
    }
}

# --- main ----------------------------------------------------------------------------
Limit-Log
$who = try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { $env:USERNAME }
Write-Log ("HubKeep {0} start, mode {1}{2}, user {3}" -f $Version, $PSCmdlet.ParameterSetName, $(if ($DryRun) { ' (dry run)' } else { '' }), $who)
$exit = 0
$script:h = $null
try {
    $cfg = $null
    if ($Apply) {
        $cfg = Read-HubConfig $Config
        $summary = foreach ($n in 1..4) {
            if ($cfg.Ports.ContainsKey($n)) {
                $e = $cfg.Ports[$n]
                $mode = $(if ($e.Mode -eq 'sync') { 'sync' } elseif ($e.Mode -eq 'fixed') { "$($e.Percent)%" } else { 'speed unchanged' })
                "Port$n fans=$(if ($null -ne $e.Fans) { $e.Fans } else { '-' }) $mode"
            } else { "Port$n untouched" }
        }
        Write-Log ("Config {0}: {1}; lighting {2}" -f $Config, ($summary -join ', '), $(if ($cfg.Lighting) { "$($cfg.Lighting.Effect), $($cfg.Lighting.Colors.Count) colour(s), speed $($cfg.Lighting.Speed), brightness $($cfg.Lighting.Brightness)" } else { 'untouched' }))
    }

    if ($DryRun) {
        Write-Log 'Dry run: commands that -Apply would send (the hub is not opened):'
        Invoke-Config $cfg
        Write-Log 'Dry run done. Nothing was sent.'
        return
    }

    $lc = @(Get-Service -Name 'LConnectService', 'LConnectServiceWatcher' -ErrorAction SilentlyContinue | Where-Object { $_.Status -ne 'Stopped' })
    if ($lc.Count -gt 0) {
        $msg = "Lian Li L-Connect service is running ($($lc.Name -join ', ')); it would overwrite the hub's state."
        if ($Apply) { throw "$msg Stop or uninstall L-Connect first. Nothing was sent." }
        Write-Log "WARNING: $msg"
    }

    # Wait for the hub (USB enumeration after boot or resume)
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
        $all = [HubKeep.Hid]::Find($VID)
        $hub = @($all | Where-Object { $_.Pid -eq $PID_SLINF -and $_.FeatLen -gt 0 -and $_.InLen -gt 0 })
        if ($hub.Count -gt 0 -or (Get-Date) -ge $deadline) { break }
        Start-Sleep -Seconds 2
    } while ($true)
    foreach ($d in $all) {
        Write-Log ("HID {0:X4}:{1:X4} '{2}' usage page {3:X4} in {4} out {5} feature {6} {7}" -f $d.Vid, $d.Pid, $d.Product, $d.UsagePage, $d.InLen, $d.OutLen, $d.FeatLen, $(if ($d.Pid -eq $PID_SLINF) { '[SL-INF hub]' } else { '[not supported, will not be touched]' }))
    }
    if ($hub.Count -ne 1) { throw "Expected exactly one SL-INF hub (0CF2:A102) with feature and input reports, found $($hub.Count). Nothing was sent." }
    $script:dev = $hub[0]
    $script:h = [HubKeep.Hid]::Open($script:dev.Path)

    $fw = Read-Firmware
    $fwOk = ($fw[0] -eq $FW_EXPECTED[0] -and $fw[1] -eq $FW_EXPECTED[1] -and $fw[2] -eq $FW_EXPECTED[2] -and $fw[3] -eq $FW_EXPECTED[3])
    Write-Log ("Firmware ID {0:X2} {1:X2} {2:X2} {3:X2}, version byte {4:X2} -> {5}" -f $fw[0], $fw[1], $fw[2], $fw[3], $fw[4], $(if ($fwOk) { 'SL Infinity hub' } else { 'UNEXPECTED' }))
    Write-Log ("Now: " + (Format-Rpm (Read-Rpm)))

    if (-not $Apply) {
        if ($fwOk) { Write-Log 'Probe done. Supported. Nothing was changed.' }
        else { Write-Log 'Probe done. Firmware ID not supported; -Apply will refuse.'; $exit = 7 }
    } elseif (-not $fwOk) {
        throw 'Firmware ID does not match the SL Infinity hub. Nothing was changed.'
    } else {
        Invoke-Config $cfg
        Write-Log 'Sent. Reading back in 8 seconds.'
        Start-Sleep -Seconds 8
        $r = Read-Rpm
        Write-Log ("After: " + (Format-Rpm $r))
        foreach ($n in 1..4) {
            if (-not $cfg.Ports.ContainsKey($n)) { continue }
            $e = $cfg.Ports[$n]
            $expectSpin = ($e.Fans -ne 0) -and ($e.Mode -eq 'sync' -or ($e.Mode -eq 'fixed' -and $e.Percent -gt 0))
            if ($expectSpin -and $r[$n - 1] -eq 0) {
                Write-Log ("WARNING: Port{0} reads 0 RPM. {1}" -f $n, $(if ($e.Mode -eq 'sync') { 'Check the hub''s motherboard cable and the BIOS curve on that header.' } else { 'Check the fans on this port.' }))
                $exit = 4
            }
        }
    }
} catch {
    Write-Log ("ERROR: {0}" -f $_.Exception.Message)
    $exit = 1
} finally {
    if ($script:h) { $script:h.Dispose() }
    Write-Log "HubKeep end, exit $exit"
}
exit $exit
