# PC Setup & Daily Use

**English** | [简体中文](PC-SETUP_zh.md)

The installer sets up the VD-PicoEnhance headset module and patches the PC's Virtual Desktop driver so SteamVR can show PICO controller battery levels.

Hot-switching between Valve Index controllers (Knuckles) and PICO optical hand tracking is now maintained in [PicoIndexBridge](https://github.com/WolalaQAQ/PicoIndexBridge).

## Prerequisites

- Rooted **PICO 4** or **PICO 4 Pro** with Zygisk enabled and unmodified Android Virtual Desktop **1.34.22.0** or **1.34.25.0**.
- For PC controller battery support: Windows x64 PC with Virtual Desktop Streamer **1.34.22.0** or **1.34.25.0** and SteamVR (not required when using `-HeadsetOnly`).
- Android platform-tools (`adb`) on the PC, with USB/wireless debugging and shell root authorized on the headset.

## Installation

1. Download and extract the full `VD-PicoEnhance-v<version>.zip` release archive on your PC.
2. Exit **Virtual Desktop** and **SteamVR**, then connect the headset over USB or authorized wireless ADB.
3. Open a regular PowerShell window under the Windows account that runs SteamVR, change into the extracted folder, and run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-vd-picoenhance.ps1
```

Approve the Windows administrator prompt when requested for PC file operations; the terminal itself does not need to be elevated.

The installer auto-detects Virtual Desktop Streamer from SteamVR or standard install paths, patches the local PC copy of VD's driver, installs the headset module (Magisk, KernelSU, or APatch) and missing hand mesh, and reboots the headset once.

### Common Installer Options

| Parameter | Purpose |
|---|---|
| `-Adb <path>` | Path to `adb.exe` if not on `PATH`, next to the script, or in Android SDK `platform-tools` |
| `-Serial <id>` | Target device serial or wireless ADB endpoint when multiple devices are connected |
| `-DriverPath <dll>` | Full path to `driver_VirtualDesktop.dll` if Streamer is not auto-detected |
| `-NoReboot` | Skip the automatic headset reboot at the end (changes apply on next boot) |
| `-MeshPath <file>` | Replace an existing `hand_mesh_fb.bin` instead of preserving it |
| `-HeadsetOnly` | Install or uninstall only the headset module without modifying the PC |
| `-Mode 1` | Set injection-only smoke-test mode instead of full mode (`2`) |

## Daily Use

Start Virtual Desktop and SteamVR normally. When the PC patch is installed (default install without `-HeadsetOnly`), PICO controller battery appears in SteamVR automatically with no extra steps.

## Management Commands

Run these from the extracted release folder. Connect the headset via ADB for every action except `Status`.

| Command | Effect |
|---|---|
| `.\install-vd-picoenhance.ps1 -Action Status` | Shows local PC battery patch status; no headset connection needed. |
| `.\install-vd-picoenhance.ps1 -Action Uninstall` | Restores the original PC VD driver (when patched), removes `vdhs_zygisk`, and reboots if an active module was removed |

Prefix any command with `powershell -NoProfile -ExecutionPolicy Bypass -File` when running from standard Windows PowerShell, and pass `-Adb` / `-Serial` if needed.

### Upgrading

Exit Virtual Desktop and SteamVR, then run `install-vd-picoenhance.ps1` from the new release bundle. The PC battery patch is rebuilt cleanly from the saved original backup, and the headset reboots once.

If you are upgrading from an older release that still has a legacy MixedVR tracking baseline (`/data/adb/vdhs_mixedvr`), restore it before updating headset firmware—the legacy recovery helper only runs on PICO OS 5.13.7.

## Troubleshooting

| Symptom | What to Check |
|---|---|
| Installer refuses to patch PC driver | Exit SteamVR completely (`vrserver.exe` must not be running) and verify Virtual Desktop Streamer is version `1.34.22.0` or `1.34.25.0`. |
| Controller battery stops showing after a Streamer update | Streamer overwrote `driver_VirtualDesktop.dll`. Exit SteamVR and re-run the installer from a release matching the updated Streamer version. |

## What the Installer Modifies

- **VD PC Driver**: Patches only `OpenVRDriver/bin/win64/driver_VirtualDesktop.dll` inside Virtual Desktop Streamer for battery reporting, storing the exact original binary and a receipt beside it. Unsupported versions and external modifications are refused, and future Streamer updates are never overwritten with an old backup. The patched DLL is generated locally on your PC and unsigned; no Windows security-policy change is needed.
- **Android APK**: Never modified. No original or patched Virtual Desktop DLL is shipped in the release bundle.
