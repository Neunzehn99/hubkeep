# HubKeep

Configure a **Lian Li UNI HUB SL-INF** (the wired UNI FAN SL Infinity controller) at every boot on Windows, **without L-Connect running in the background**: fan counts, **motherboard RPM sync or a fixed speed per port**, and a lighting effect. HubKeep sends the settings once and exits.

> Not affiliated with or endorsed by Lian Li or ENE Technology; names are used only to describe compatibility. Licensed under GPL-3.0-or-later, provided **without warranty**; see [LICENSE](LICENSE) and [NOTICE](NOTICE). Read [Risks](#risks) and [Behaviour](#behaviour) before using it: fan control is cooling.

## Why

- **Fan curves belong in the BIOS.** The hub can pass each port's speed on to the motherboard fan header its PWM cable is plugged into ("MB RPM sync"). With that, the curve runs in the BIOS: no program has to keep running, and a crashed or hung program cannot leave the fans slow. L-Connect only offers one sync switch for the whole hub; the hub itself accepts it **per port**, so some ports can follow the BIOS curve while others keep a fixed speed.
- **The hub forgets after a power loss.** It keeps its settings through shutdowns, restarts and sleep (standby power), but a power cut, a switched-off power supply or an unplugged cable resets lighting to rainbow and every port to a fixed default speed, **sync included**.
- **No vendor suite needed.** One PowerShell script and a scheduled task that runs for a few seconds. No tray app, no service, no listener, no network access, no extra driver: Windows' own HID driver talks to the hub.
- **No flash writes.** HubKeep never uses a save command.

## What you get

| File | What it does |
|---|---|
| `hubkeep.ps1` | `-Probe` (default): read-only check of the hub, firmware ID and RPM per port. `-Apply -Config file.json`: sends the config, reads the RPM back and exits. `-Apply -DryRun`: prints every command without opening the hub |
| `hubkeep.example.json` | Example config |
| `install.ps1` | Copies HubKeep to `C:\Program Files\HubKeep` and runs the probe; with `-Config` also checks the config, applies it once and registers the scheduled task |
| `uninstall.ps1` | Removes the task and the install folder |

## Supported hardware

| Controller | Status |
|---|---|
| Lian Li UNI HUB SL-INF, wired (USB `0CF2:A102`, firmware ID `E0 50 80 C4`), firmware 1.4 | **Tested** |
| SL-INF hub with other firmware versions | Accepted if the firmware ID matches; the version is logged. Please report results in an issue |
| UNI HUB SL, AL, SL V2, AL V2 (`0CF2:A100`, `A101`, `A103`-`A105`) | **Not supported**: partly different commands. Listed by the probe, never written |
| UNI FAN SL-INF Wireless (receiver/dongle) | **Not supported**: different protocol |

## Requirements

- Windows 10 or 11, 64-bit, Windows PowerShell 5.1 (built in), an administrator account for the install
- **L-Connect stopped or uninstalled.** Its service rewrites the hub; HubKeep refuses to apply while it runs
- For ports in `sync` mode:
  - the hub's 4-pin motherboard cable connected to a fan header
  - that header set to **PWM mode** with a fan curve in the BIOS (on ASUS boards: Q-Fan Control). Choose the temperature source with care: some boards offer several CPU readings that differ by 10 °C or more
  - What the hub does with sync on but no cable connected is untested. HubKeep warns in its log if a synced port reads 0 RPM

## Config

```json
{
  "ports": [
    { "port": 1, "fans": 3, "speed": 50 },
    { "port": 2, "fans": 3, "speed": 50 },
    { "port": 3, "fans": 3, "speed": 50 },
    { "port": 4, "fans": 3, "speed": "sync" }
  ],
  "lighting": {
    "effect": "Static",
    "colors": [ "#FFFFFF" ],
    "speed": 2,
    "brightness": 4,
    "direction": "right"
  }
}
```

| Key | Values | Notes |
|---|---|---|
| `port` | 1-4 | Each port at most once. Ports not listed are not touched |
| `fans` | 0-4 | Fans chained on that port. Needed for lighting on every port; also improves the RPM reading |
| `speed` | `"sync"` or 0-100 | `sync` follows the motherboard header; a number is a fixed duty in percent. Leave it out to keep the port's speed unchanged |
| `lighting.effect` | `Static`, `Breathing`, `Runway`, `Meteor`, `ColorCycle`, `Rainbow`, `RainbowMorph`, `Off` | Leave `lighting` out to keep the current lighting. **Tested:** `Static`, `Runway`. The others follow lian-li-linux's effect numbers and are untested |
| `lighting.colors` | 1-4 colours `#RRGGBB` | `Static`/`Breathing`: one colour per fan, repeated. Others: a palette for every fan. Rainbow effects need none |
| `lighting.speed` | 0-4 | Like L-Connect's 0/25/50/75/100 % (default 2) |
| `lighting.brightness` | 0-4 | Like L-Connect's 0/25/50/75/100 % (default 4) |
| `lighting.direction` | `right`, `left` | Default `right` |

**Fixed speeds are a duty, not RPM.** The same percentage gives different speeds on 120 mm (up to 2,100 RPM) and 140 mm fans (up to 1,600 RPM). Example from the test system: 25 % gave 375-390 RPM and 50 % about 780 RPM on an SL-INF 140. Check with `-Probe` after applying and adjust.

## Install

In an **elevated** PowerShell, in the extracted release folder:

**1. Probe (read-only):**

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

This installs the files and checks the hub, for example:

```
HID 0CF2:A102 'LianLi-SL-infinity-v1.4' usage page FF72 in 65 out 353 feature 7 [SL-INF hub]
Firmware ID E0 50 80 C4, version byte 0D -> SL Infinity hub
Now: Port1 390 Port2 495 Port3 495 Port4 600 RPM
Probe done. Supported. Nothing was changed.
```

**2. Write your config** (start from `hubkeep.example.json`) and check it without touching the hub:

```powershell
powershell -ExecutionPolicy Bypass -File .\hubkeep.ps1 -Apply -Config .\my-hub.json -DryRun
```

**3. Apply and register the task:**

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Config .\my-hub.json
```

The output should end with `exit 0` and a test run result of `0`. From now on the scheduled task `\HubKeep\Apply` runs as SYSTEM 30 seconds after every boot, 10 seconds after every sign-in and 10 seconds after resume from sleep.

The extracted folder can be deleted afterwards.

```powershell
Get-Content 'C:\Program Files\HubKeep\logs\hubkeep.log' -Tail 10     # status (readable without admin)
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1              # remove
```

To change the settings, run step 3 again with the new config.

## Behaviour

Tested on firmware 1.4:

| Event | Hub state | HubKeep |
|---|---|---|
| Restart, shutdown, hard power-off | Kept (standby power) | Runs anyway, no visible change |
| Sleep | Kept; fan LEDs are off while asleep | Runs on resume |
| **Full power loss** (power cut, PSU switch, cable) | **Reset:** rainbow, every port at a fixed default speed, **sync off** | Restores everything 30 s after a full boot, or 10 s after sign-in when Windows resumes through Fast Startup |

**Until HubKeep has run after a full power loss, synced ports do not follow the BIOS curve.** In a test, the radiator fans stayed at about 600 RPM under full CPU load. This also applies when another operating system is booted first. Avoid heavy load in that window, and check the log if the lighting is still rainbow after sign-in.

## Risks

HubKeep controls fan speeds. A wrong config can make fans run too slowly, and a port set to `sync` depends entirely on the motherboard header's curve. Keep this narrow:

- talks only to `0CF2:A102` and only after the firmware ID matches; other Lian Li devices are listed and never written
- sends only fan count, RPM sync, fixed speed, lighting and commit commands; never a save command
- checks the config before sending anything, and reads the RPM back afterwards
- refuses to run while L-Connect's service is active

Start with the probe and `-DryRun`, check the speeds under load after installing, and stop if anything looks unexpected. Your CPU and GPU protect themselves by throttling, but that is a last line of defence, not a cooling plan.

## How it works

HID reports with report ID `0xE0`. Feature reports are 7 bytes, output reports 353 bytes (padded with zeros).

| Command | Bytes |
|---|---|
| Firmware ID | feature `E0 50 01`, then input report: customer, project, major, minor, version |
| RPM, all ports | feature `E0 50 00`, then input report: 4x 16-bit big-endian |
| Fan count | feature `E0 10 60 <port 1-4> <count> 00` |
| RPM sync | feature `E0 10 62 <byte> 00 00`: high nibble = ports affected, low nibble = sync on (one command per port) |
| Fixed speed | feature `E0 2<port 0-3> 00 <percent>` |
| Colours | output `E0 3<ring>` + 3 bytes per LED or palette slot in the order **red, blue, green**; ring = (port-1) x 2 (inner), +1 (outer) |
| Effect | feature `E0 1<ring> <effect> <speed> <direction> <brightness>` |
| Commit | feature `E0 60 00 01` |

## Credits

The protocol is documented by **[lian-li-linux](https://github.com/sgtaziz/lian-li-linux)** by sgtaziz (MIT) and cross-checked against **[uni-sync](https://github.com/EightB1ts/uni-sync)** by EightB1ts (MIT). HubKeep is written from scratch and includes no code from those projects. Sibling projects: [DimmKeep](https://github.com/Neunzehn99/dimmkeep) (ENE DDR5 RAM), [BarKeep](https://github.com/Neunzehn99/barkeep) (ASUS ROG Astral light bar).

## License

Copyright (C) 2026 Neunzehn99. GNU General Public License, version 3 or (at your option) any later version: see [LICENSE](LICENSE). Third-party and trademark notices: [NOTICE](NOTICE).
