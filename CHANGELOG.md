# Changelog

English | [简体中文](CHANGELOG_zh.md)

## 1.3.3 — 2026-12-15

### Changes & Fixes
- Parameterize the headset target package name for opt-in source builds while keeping official releases pinned to unmodified `VirtualDesktop.Android`:
  - Pass `-DVDHS_TARGET_PACKAGE=<package>` through CMake for `zygisk/jni`, `mod/native`, and `mixedvr/headset`, and log the bound target package when the Shell gesture hook installs.
  - Extract `CapabilityTarget.PACKAGE` in `coldstart/` and allow `coldstart/build.ps1 -TargetPackage <package> -OutputPath <dir>` to override it in the build directory without modifying tracked source files.
  - Add `-TargetPackage <package>` to `zygisk/build.ps1`: validate the Android package name, build in an isolated temporary directory, write `targetPackage=<package>` into staged `module.prop`, update `service.sh` and `customize.sh` via exact line anchors, and output artifacts to `zygisk/dist/custom/<package>/` without touching default `zygisk/dist/vdhs_zygisk.zip`.
- Update the unified installer (`tools/install-vd-picoenhance.ps1`): read and validate optional `targetPackage=` from `module.prop` (defaulting to `VirtualDesktop.Android`), verify it against the installed module on device, route mesh staging to `/data/data/<targetPackage>/vdhs/`, and include a `-HeadsetOnly` hint when the `pc/` payload is absent.
- Switch ShadowHook 2.0.1 from an in-tree vendored copy to the `mod/native/third_party/shadowhook` Git submodule and allow `pc/driver/build.ps1` to pick up local OpenVR headers from `OPENVR_ROOT`.
- Expand CI regression tests: cover arm64 `libc++` long-string (`> 22` bytes) Shell package matching and secondary-process isolation (`test_live_shell.py`, `test_memory_staging.py`), add end-to-end target-package build and isolation checks (`test_target_package.py`), and add custom `targetPackage` / missing-`pc/` installer checks (`test-unified-installer.ps1`).
- Link the PicoEnhance suite portal in both READMEs and credit `YukinoStuki2` for [PR #3](https://github.com/WolalaQAQ/VD-PicoEnhance/pull/3).

### Design Rationale
- Parameterizing the package name directly through CMake, generated Java constants, and module metadata avoids bundling third-party package presets or relying on fragile full-file source replacements, while keeping every default release build isolated and unchanged.
- Reading `targetPackage=` from `module.prop` in `install-vd-picoenhance.ps1` lets one unmodified installer handle both official and custom headset builds without maintaining rewritten script copies.

### Notes & Caveats
- Official releases and project support remain limited to unmodified `VirtualDesktop.Android`. Custom `-TargetPackage` builds are experimental, require building from source, and do not guarantee compatibility with other package names.
- Existing PC Virtual Desktop Streamer `1.34.25.0` battery patches do not need to be re-applied; saved `streaming_limits.txt`, `system_gestures.txt`, and `hand_mesh_fb.bin` are preserved.
- Verified with the full offline test suite (272 tool checks, 3 native checks, module ZIP checks, Windows PowerShell 5.1 + `pwsh` installer checks, and release bundle hash verification); custom long-package (`> 22` bytes) builds were verified on PICO 4 Pro / PICO OS 5.13.7 (Magisk + Zygisk) with client `1.34.25.0` (`10723`) by `YukinoStuki2`.

## 1.3.2 — 2026-12-04

### Changes & Fixes
- Fix Zygisk injection failing under ReZygisk (`v1.0.0` / `515-333d423` and `main`) on non-USAP launches (`nativeForkAndSpecialize`): ReZygisk's `api_exempt_fd(int)` returns `void` instead of `bool`, causing `api->exemptFd(fd)` to read the uninitialized return register (`w0`) and reject even file descriptors.
- Replace cross-specialization payload FD carrying and `api->exemptFd()` with memory-based payload staging in `zygisk/jni/module.cpp`:
  - Read present payload files into memory during `preAppSpecialize` (`O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK`, validating regular files, non-empty required/mesh payloads, exact-size EOF, 16 MiB per-file cap, and 32 MiB per-launch budget) and close every module FD immediately.
  - Write buffered payloads atomically in `postAppSpecialize` (`mkostemp(..., O_CLOEXEC)` + `rename`), use atomic no-overwrite `link()` + `unlink()` for `hand_mesh_fb.bin` without ever unlinking an existing user mesh, and free all staged buffers on every exit path.
  - Preserve the primary `dlerror()` across the `__loader_dlopen` anonymous-namespace fallback and keep `RTLD_NOLOAD` handles alive through the fallback call.
- Harden `zygisk/jni/vd_capability.cpp` and `zygisk/build.ps1`: add `O_NONBLOCK` and size bounds to module/payload opens, scope `-DANDROID_STL=none` + `-fno-threadsafe-statics` cleanly to the Zygisk injector (shrinking `arm64-v8a.so` from ~270 KB to ~29 KB with zero `libc++abi` exports), validate staged payload sizes before packaging, and add freestanding host unit tests (`tools/checks/test_memory_staging.py`).

### Design Rationale
- Buffering ~426 KB of VD payloads (or ~70 KB for Shell) in memory during `preAppSpecialize` eliminates all reliance on `exemptFd()` and Zygote FD sanitization across Magisk Zygisk, ReZygisk, NeoZygisk, and Zygisk Next, regardless of whether USAP is enabled or disabled.
- Using `link()` + `unlink()` for `hand_mesh_fb.bin` guarantees an existing or concurrently created user mesh is never overwritten or removed.

### Notes & Caveats
- This update changes the Zygisk injector (`arm64-v8a.so`), so reboot the headset once after installing.
- Existing PC Virtual Desktop Streamer `1.34.25.0` battery patches do not need to be re-applied; saved `streaming_limits.txt`, `system_gestures.txt`, and `hand_mesh_fb.bin` are preserved.
- Verified on PICO 4 Pro / PICO OS 5.13.7 (SELinux Enforcing) with ReZygisk `v1.0.0 (515-333d423-release)` and Virtual Desktop `1.34.25.0` (`10728`) under both default USAP enabled and forced USAP disabled (`nativeForkAndSpecialize`) paths.

## 1.3.1 — 2026-12-03

### Changes & Fixes
- Harden the unified Windows installer (`install-vd-picoenhance.ps1`) and PC driver patcher (`pc/driver/install.ps1`):
  - Auto-discover Virtual Desktop Streamer from SteamVR (`openvrpaths.vrpath`), default install paths, and the Windows uninstall registry; support Magisk, KernelSU (`ksud`), and APatch (`apd`) with active `ksud` kernel-version probing and a Zygisk reminder during module flashing.
  - Fix Windows PowerShell 5.1 compatibility (pure ASCII script, quote-free remote shell commands, and visible elevated UAC error reporting).
  - Validate target PICO 4 / 4 Pro device identity, the complete module archive, and hand mesh records before modifying PC or headset state; write `mode.txt` to the pending `modules_update` payload on first install, verify installed SHA-256 checksums, and clean temporary headset uploads before rebooting.
  - Keep headset uninstallation working even when PC Streamer was updated, removed, or has a missing/damaged backup; cancel a pending first-install module without rebooting while preserving recovery scripts on active installs.
- Broaden hand-mode coldstart compatibility: keep verified PICO OS 5.13.7 enabled by default while allowing other PICO 4 / 4 Pro Android 10 builds (including global firmware) to opt in via `coldstart.sh enable`; read Android `Build` metadata via JNI before loading the DEX and latch incompatible PMS layouts to `unsupported` instead of retrying continuously.
- Improve managed and native mod resilience: decouple bitrate/quality slider unlocking from system-gesture checkbox errors, switch `StreamingLimits` persistence to atomic temp-file overwrite via `File.Move(..., true)` without referencing `File.Replace`, preserve newer user slider edits across late reads/UI rebuilds, add `ui_localize = 0` in `hand_gesture.txt` to disable Chinese UI localization, and handle UTF-8 BOM config files.
- Bundle `assets/mesh/README_zh.md` in the release archive, align `config/hand_gesture.example.txt` and README defaults with runtime behavior, and run Windows PowerShell 5.1 installer and PC package checks in release CI.

### Design Rationale
- Checking device identity, archive completeness, and mesh validity before elevating or writing keeps non-default PC installs, multiple ADB devices, and interrupted installs from leaving partial state.
- Separating verified default-on firmware from opt-in PICO 4 / 4 Pro Android 10 builds lets non-5.13.7 users try hand-mode coldstart explicitly without risking startup loops on untested PMS layouts.
- Using `File.Move(string, string, bool)` via reflection avoids referencing `File.Replace` on VD's trimmed Mono runtime while preserving existing preferences if a save fails.

### Notes & Caveats
- This update changes the Zygisk injector (`arm64-v8a.so`) and capability helper (`classes.dex`), so reboot the headset once after installing.
- Existing PC Virtual Desktop Streamer `1.34.25.0` battery patches do not need to be re-applied; saved `streaming_limits.txt`, `system_gestures.txt`, and `hand_mesh_fb.bin` are preserved.
- Verified on PICO 4 Pro / PICO OS 5.13.7 (SELinux Enforcing) with Virtual Desktop `1.34.25.0` (`10728`) using Windows PowerShell 5.1 over wireless ADB.

## 1.3.0 — 2026-12-01

### Changes & Fixes
- Adapt to Virtual Desktop `1.34.25.0` (`versionCode 10728`): add Chinese localization entries for the updated Streaming tab labels (`Track controllers in PCVR games`, `Track hands in PCVR games`) and the updated confirmation dialog, while retaining entries for `1.34.22.0` and `1.34.25.0` (`10722`).
- Reset hand-pinch hysteresis state when entering palm-facing or fist modes, on `xrLocateHandJointsEXT` failure, or on `xrDestroyHandTrackerEXT` so tracking recovery in the `0.4–0.8 cm` band does not re-emit a stale press edge; mark the digital `IndexPinching` bit (`!`) in `hj_diag()` logs.
- Move Valve Index controller (Knuckles) <-> PICO optical hand tracking hot-switching out of this repository into [PicoIndexBridge](https://github.com/WolalaQAQ/PicoIndexBridge); the `knuckles/` components and `-WithKnuckles` installer flag are no longer bundled here.
- Rewrite user and developer documentation (`README`, `docs/PC-SETUP`, `docs/ARCHITECTURE`) with full English/Chinese parity, and update the SteamVR hand-trigger troubleshooting note for VD `1.34.25.0` (`10728`).

### Design Rationale
- VD `1.34.25.0` (`10728`) switches PCVR raw hand triggers from finger-curl estimation to `aimState.PinchStrengthIndex` and `IndexPinching`. Clearing per-hand pinch hysteresis across non-normal hand modes and tracking interruptions prevents stale trigger edges without altering the normal `pinch_on_cm` / `pinch_off_cm` feel.
- Separating `PicoIndexBridge` keeps VD-PicoEnhance focused on Virtual Desktop runtime enhancements and avoids bundling an independent SteamVR driver/daemon inside VD updates.

### Notes & Caveats
- Virtual Desktop Streamer on PC remains `1.34.25.0`; existing PC controller battery patches do not need to be re-applied.
- The Zygisk injector (`arm64-v8a.so`) is unchanged from `v1.2.2`; upgrading the module payloads takes effect on the next Virtual Desktop launch without rebooting the headset.
- Verified on PICO 4 Pro / PICO OS 5.13.7 (SELinux Enforcing) with Virtual Desktop `1.34.25.0` (`10728`).

## 1.2.2 — 2026-11-21

### Fixes
- Fix Zygisk injection failing under standalone Zygisk implementations (such as ReZygisk and NeoZygisk) when apps launch from the Android USAP pool: skip `api->exemptFd()` when `args->fds_to_ignore` is null, since USAP specialization does not sanitize open file descriptors.
- Fix staged payload `dlopen()` failing when standalone Zygisk hides the module library from the linker `soinfo` list: fall back to bionic's `__loader_dlopen` with a default-namespace caller (`liblog.so`) so `libvdhs.so` and `libvdhs_shell.so` load in the default linker namespace.

### Design Rationale
- Keep plain `exemptFd()` and `dlopen()` unchanged on built-in Magisk Zygisk and non-USAP launches, applying the guards only when `fds_to_ignore` is null or plain `dlopen()` is blocked by the anonymous linker namespace.
- Loading payloads in the default linker namespace preserves `dladdr()` staged paths and existing xDL symbol resolution without changing payload binaries or SELinux policy.

### Notes & Caveats
- This update changes the Zygisk injector (`arm64-v8a.so`), so reboot the headset after installing for Zygote to load the updated binary.
- Verified on PICO 4 Pro / PICO OS 5.13.7 with SELinux Enforcing and ReZygisk v1.0.0: Shell gesture-switch payload injection (`com.picoxr.xrshell`) and VD startup capability helper both load cleanly; Virtual Desktop's payload shares the same staging and loader path.

## 1.2.1 — 2026-11-10

### Fixes
- Restore saved quality tiers silently at startup and when rebuilding the UI, instead of replaying sounds such as “Rampage”.

### Design Rationale
- Keep native settings/UI updates and sounds for manual tier changes; silence only programmatic restoration.

### Notes & Caveats
- Saved bitrate/quality selections are preserved. Verified on PICO 4 Pro with VD 1.34.25.0.

## 1.2.0 — 2026-11-10

### Features

- Extend the original desktop/VR bitrate sliders to roughly 3x stock ceilings and expose VD's existing higher quality tiers directly, without extra switches. Preserve selections across UI recreation and app restarts.
- Align the performance overlay's maximum bitrate with the extended range while retaining measured bandwidth limits and VD's adjacent bitrate data.

### Design Rationale

- Extend native slider bounds and reuse the original shared formulas, settings synchronization and quality tables. No additional native hooks, APK changes or Streamer helper are added.
- Keep measured bandwidth and automatic bitrate behavior rather than advertising a fabricated speed-test result.
- Exposing a larger selectable range does not raise the current selection, so an additional enablement switch is unnecessary.
- Correct only the maximum-bitrate label during its original UI event, without another polling thread or changes to telemetry.

### Notes & Caveats

- Current selections and lower stock values remain available; full mode opens the extended ranges automatically.
- To use a manually selected extended bitrate, disable Automatically adjust bitrate in Streamer on the PC. Measured bandwidth and encoder/decoder capability still affect actual results.
- Restart VR streaming as prompted by VD after changing resolution. The overlay's render-resolution percentage is relative to the active quality tier, not a fixed 130% ceiling.
- Slider ranges and the maximum-bitrate display were verified on PICO 4 Pro with VD 1.34.25.0.

## 1.1.0 — 2026-11-05

### Features and fixes

- Adapt to VD / Streamer 1.34.25.0 while retaining the 1.34.22.0 PC battery patch.
- Allocate PICO extension values after the stock enum, avoiding a collision with the new HTC passthrough extension.
- Select PC battery call targets by exact official driver identity. Keep separate originals across Streamer updates and restore the current version on uninstall.
- Preserve dynamic Ethernet information during localization and translate the new server-unreachable message.
- Keep the optional headset module's version and version code in sync with the base module when packaging.

### Design Rationale

- Start the 1.1 feature line with semantic versioning: incompatible changes increment MAJOR, backward-compatible features increment MINOR, and fixes increment PATCH. Reset lower components when incrementing a higher one; use `-dev.N` and `-rc.N` for prereleases. Published versions retain their original numbers.
- Reuse the original OpenXR and battery transport paths without modifying the APK or changing the independent Knuckles protocol and pickup rules.

### Notes & Caveats

- Functionally verified on PICO 4 Pro / PICO OS 5.13.7 with SELinux Enforcing and VD 1.34.25.0: UI, system-gesture suppression, hand passthrough, gaze input, PICO controller battery, bilateral Knuckles hot switching and the SteamVR menu.
- VD 1.34.25 makes its automatic hand-hiding timer take effect. To keep idle hands visible, turn off Automatically hide hands in VD's Input tab; this behavior is not tracking loss and needs no module patch.
- A Streamer auto-update replaces the PC battery patch. Exit SteamVR and rerun the installer from the matching bundle afterwards.

### Upgrade

- Download `VD-PicoEnhance-v1.1.0.zip`, exit VD and SteamVR, and run the bundled installer. It upgrades the headset modules and PC battery patch, then reboots the headset once.
- An existing PicoHand<->Knuckles installation is upgraded automatically, preserving pairing, settings and its enabled/disabled choice. On a first installation it remains optional with `-WithKnuckles`.

## 1.0.10 — 2026-10-25

### Fixes

- Restore hand-mode VD startup with SELinux Enforcing. The startup helper now reads its saved enable/disable choice through the root Zygisk companion, instead of trying to traverse root-private storage during system-server specialization.
- Fix a false-success status in the optional PicoHand<->Knuckles headset daemon. If the system hand-tracking configuration cannot be read, STATUS now reports an error rather than allowing the PC to treat the backend as ready.

### Design Rationale

- The companion reads one fixed setting and returns only missing, off, on or error. A saved choice takes priority; only a genuinely missing setting uses the existing module default. Read or connection errors do not enable the helper.
- No SELinux rules are added. Boot deferral, the VD-only metadata declaration, controller pickup/putdown rules, pairing and recovery behavior are unchanged.

### Upgrade and verification

- Download `VD-PicoEnhance-v1.0.10.zip`, exit VD and SteamVR, then run the included installer as before. Installed optional modules are upgraded, and settings, pairing and enabled/disabled choices are preserved. The headset reboots once.
- Verified on PICO 4 Pro / PICO OS 5.13.7 with VD 1.34.22.0 and SELinux Enforcing: hand-mode launch, hand tracking, hand passthrough, both controllers' pickup/putdown switching, and menu recovery. The existing firmware-matching requirements still apply.

## 1.0.9 — 2026-10-24

This version shows PICO controller battery in SteamVR and adds **PicoHand<->Knuckles**, an optional module that switches between Valve Index controllers (Knuckles) and PICO optical hand tracking as you pick the controllers up and put them down. One installer sets up both.

### Features

- **Controller battery in SteamVR.** PICO controller battery levels travel in VD's existing controller data and reach SteamVR through a patch applied to your own copy of VD's PC driver. The patch carries battery only. When a controller temporarily loses its reading, the battery is marked unavailable instead of being reported as 0%; a real 0% still shows.
- **PicoHand<->Knuckles (optional).** Pick up an Index controller and the system's hand tracking turns off, including its hand gestures; put it down and your hands come back. A pickup is a trackpad touch plus motion on the same controller. A putdown is every present controller released, with one second of stillness. The PC decides when that happens, and an independent root daemon on the headset applies it over your local network. Switching does not rely on Virtual Desktop's video stream, on hooks inside VD, on the face-tracking Bridge or on ADB, and the PC side is a small SteamVR driver that starts and stops with SteamVR.
- **Automatic discovery and reconnection.** After a one-time pairing, the PC driver finds the headset on the local network, keeps finding it when either address changes within the same LAN, and reconnects after a short network drop or SteamVR standby. A saved Stop or Disable stays stopped.
- **Newer SteamVR.** Trackpad input is also read through SteamVR's DriverInput 005 interface; 003 and 004 support is kept for older versions.
- **One installer.** `install-vd-picoenhance.ps1` installs VD-PicoEnhance and battery display by default, and on a first installation adds PicoHand<->Knuckles with its pairing only when you pass `-WithKnuckles`. The same script offers `-Action Disable`, `Enable`, `Status`, `Configure` (refresh the pairing), `UninstallKnuckles` and `Uninstall`. An already installed module is kept and upgraded, with its enabled or disabled choice, whether or not the flag is repeated.
- **Steadier boot and upgrades.** The headset module now does its own startup work only after Android reports that boot is complete. Upgrades from 1.0.8 are covered, and any earlier test build of the Knuckles switcher is retired in order before the new service starts.
- **Hand-priority restore.** The PC driver sets the optical hands' priority only after a real switching decision, and puts the original priority back on Stop. If that restore has not finished, the original value stays saved, and a last attempt runs before SteamVR unloads the driver.

### Install and upgrade

Download `VD-PicoEnhance-v1.0.9.zip`; it holds the installer, the module packages and the hand mesh, so nothing else is needed. Extract it, exit VD and SteamVR, connect the headset with debugging and root authorized, and run from the extracted folder:

```powershell
# VD-PicoEnhance and PICO controller battery
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-vd-picoenhance.ps1

# the same, plus PicoHand<->Knuckles
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-vd-picoenhance.ps1 -WithKnuckles
```

The headset reboots once at the end. After that, start VD and SteamVR as usual. To upgrade from 1.0.8, run the same command from this bundle; an installed PicoHand<->Knuckles is upgraded along with it. [Installation and use](https://github.com/WolalaQAQ/VD-PicoEnhance/blob/v1.0.9/docs/PC-SETUP.md) covers daily use, disabling and removal.

### Design Rationale

- PicoHand<->Knuckles is its own SteamVR driver and its own headset daemon, connected directly over the local network. Keeping it apart from Virtual Desktop leaves the PC patch with battery only.
- It is opt-in. The base installation never changes the headset's hand-tracking setting; only people who choose the module get a root daemon that does.
- The daemon reuses the headset's existing system hand-tracking backend. It saves the original setting before changing it, and restores it on Stop, a lost connection, a three-second control lease running out, or a crash.
- Without Index controllers the module only asks the headset for its status. It writes no hand-tracking preference and no system setting. A missing reading is never treated as a release, and when every controller disappears the original state is restored.
- Discovery is a small UDP exchange that stays separate from the existing TCP control protocol. It reuses the same pairing key, and the TCP protocol itself is unchanged. It adds no program on the PC and does not depend on the face-tracking Bridge.
- The release contains no Virtual Desktop DLL, original or patched. The battery patch is generated on your PC from your own copy of the driver, and the installer keeps the exact original.
- Early boot on PICO OS 5.13.7 has a platform stall, also seen with the modules disabled, that can delay audio and the desktop by a minute or more. Running the module's own work after boot completes keeps it out of that window. VD's OpenXR layer still loads when VD starts, because it must be in place before VD enumerates extensions.

### Notes & Caveats

- PicoHand<->Knuckles is for both PICO 4 and PICO 4 Pro and does not require eye- or face-tracking hardware. For both models, its headset backend currently requires an exact firmware fingerprint match to the verified PICO OS 5.13.7 build. It needs root on the headset, Index controllers in SteamVR, and the PC and headset on the same private local network, where UDP multicast and TCP/UDP port 29744 can pass; guest networks with client isolation can block it.
- With automatic mode running and controller tracking steady, touch and fully release each powered-on controller's trackpad once, including one you are not using. A connected controller whose touch state is unknown does not count as released.
- Discovery and control send the pairing key in plaintext, so use them on a trusted home network and do not forward port 29744 to the internet. Pairing is stored for the Windows user who ran the installer.
- Exit VD and SteamVR before running the installer. ADB is used only for installation, pairing and persistent headset management.
- The PC battery patch targets VD Streamer 1.34.22.0 for Windows x64; unknown versions and outside modifications are refused. If battery data is unavailable, controller input carries on as before.
- Checked on PICO 4 Pro / PICO OS 5.13.7 with VD 1.34.22.0: upgrading an official 1.0.8 module with this bundle and booting afterwards, with the existing Knuckles module, battery patch and pairing kept; pickup and putdown with both controllers in both directions on a current SteamVR; automatic discovery, reconnection after SteamVR standby, and Stop. Earlier tests of the same switching logic showed no system menu or recentering in Index mode and hands returning after putdown. A real router DHCP address change was not tried; address following is covered by simulated network tests.

## 1.0.8 — 2026-10-19

### Features

- Support ordinary PICO 4 through tracking-capability detection while retaining the Pro eye-tracking path.
- Add one VD Input-tab switch for system-gesture suppression, off by default with the user's choice saved. No external enablement setting is needed.
- Localize the control panel and SteamVR performance overlay automatically on Chinese systems; keep names, telemetry and units unchanged.
- Fix changing captions and mixed-font fields, and avoid extra redraws when the translated appearance has not changed.
- Enable hand-mode VD startup on the verified PICO 4 Pro / OS 5.13.7 Android-10 firmware fingerprint, without changing the official APK or global tracking settings.
- Share mapped-library symbol resolution through xDL and produce portable module ZIPs on PowerShell 5.1 and 7.

### Design Rationale

- Gate tracking changes by capability rather than removing Pro features to support PICO 4.
- Reuse VD's UI resources and text-change events. Keep the in-memory launch declaration separate from the Shell's gesture-suppression switch.

### Notes & Caveats

- Install the full module and reboot the headset. Existing feature settings, custom meshes and saved UI choices are preserved; the former module-level `payload/system_gestures.txt` is ignored. Changing payload mode also requires a headset reboot.
- Tested with VD 1.34.22.0 on PICO 4 Pro / OS 5.13.7; the contributor confirmed ordinary PICO 4 works. All 104 regression tests, the build and PowerShell 5.1/7 packaging checks passed with no build warnings or errors.
- Startup support retains explicit enable/disable choices. Build requirements include JDK 17, Android platform 35 and build-tools 35.0.0.
- Thanks to [misaka18848](https://github.com/misaka18848) for the PICO 4 work in [PR #1](https://github.com/WolalaQAQ/VD-PicoEnhance/pull/1), the UI switch and localization in [PR #2](https://github.com/WolalaQAQ/VD-PicoEnhance/pull/2), and on-device testing.

## 1.0.8-dev1 — 2026-10-18

### Features

- Detect tracking capabilities instead of deleting the Pro eye-gaze path for headsets without the corresponding hardware. Keep pointer-only gaze enhancements and unmodified streaming gaze.
- Add opt-in PICO Shell gesture suppression, adapted from PR #1. `payload/system_gestures.txt` defaults to `0`; full mode and a headset reboot are required to enable it.
- Centralize mapped-object symbol resolution on the already-vendored xDL, keeping each symbol batch bound to one library without force-loading or cross-APK fallback.
- Write module ZIPs with explicit forward-slash entry names on Windows PowerShell 5.1 and PowerShell 7, with offline archive-content checks.

### Design Rationale

- Keep capability detection separate from input-selection policy. Retain the application-level active-input query; do not add a property fallback, a stationary-controller timeout, or Harmony changes.
- Apply gesture suppression only at the Shell's per-app decision. Do not add the runtime-service event interceptor, global hand-tracking changes, or process-importance heuristics.

### Notes & Caveats

- This is a source/build candidate, not a published release. It has not been installed or tested on a headset; new device support and Shell behavior still require device validation.
- Disable gesture suppression or select mode `1`, then reboot to remove an already-installed Shell hook. Restarting VD alone does not unload it.

## 1.0.7 — 2026-10-10

- Balance Mono GC thread-state transitions around gaze-consumer stack walks, correcting the `STATE_BLOCKING / DO_BLOCKING` abort path when the first gaze queries race on entering SteamVR. Skip pointer enhancements if the transition APIs are unavailable; streaming gaze retains upstream results.
- On 2026-10-10, two app launches followed by SteamVR entry passed on PICO 4 Pro / VD 1.34.22.0 with PicoET dual/on. The user confirmed no crash and manually exited both runs. One run logged HMD-only input; both completed their first concurrent gaze classifications, with no new crash-buffer entries after installation. Long-duration stability has not yet been assessed.

## 1.0.6 — 2026-10-08

- Enable all implemented user-facing features by default, including SteamVR hand-passthrough holes (`pt_hole=1`) and the 300 ms joint freeze gate. Default the hole radius to 0.1 m to match VD's hand window.
- Bundle the mesh in the Magisk ZIP and let Zygisk install it when missing on first launch; manual module installation no longer needs a mesh-copy step. Preserve custom meshes unless an explicit installer `-MeshPath` replaces one.
- Keep explicit `hand_gesture.txt` settings. SteamVR hand passthrough still follows VD's own switch without forcing app settings. Debug logging, alpha-only diagnostics and the `pt_style` A/B diagnostic default off.
- Managed and native builds complete without warnings; module packaging, shell/PowerShell syntax checks and public-content checks pass.
- These defaults and automatic mesh installation have not yet been validated on a headset.

## 1.0.5 — 2026-10-03

- GitHub Actions builds, packages and publishes the complete installer bundle when a version tag is pushed. Each release now publishes only `VD-PicoEnhance-v<version>.zip`; the installer, module ZIP, mesh, license notices and checksums are all inside it.
- Update the installer help and documentation to use the bundle download.

## 1.0.4 — 2026-10-03

### Fixed

- **Foveated streaming**: restrict the module's gaze smoothing, jump confirmation, invalid-sample hold and head-pose compensation to UI-pointer calls. Streaming, tracking forwarding and unknown callers retain upstream poses and validity flags. Filter history is now thread-local.
- **Startup heap overflow**: reserve space for both added hand and controller extensions.
- **First-install permissions**: set the app payload directory's owner, permissions and SELinux labels so the app can write its payload.
- **Partial hook installation**: activate core and passthrough hook groups only when each group is complete, and roll back failures. Inactive callbacks pass through. The managed loader and input probe no longer attempt runtime negotiation after hook installation fails.
- **Hand rays**: accept a runtime ray only when both computed and valid flags are set and its pose values are valid; otherwise use the synthesised ray instead of a stale pose.
- **Pinch configuration**: correct example thresholds to `0.4/0.8/3.0` cm and clarify the strength formula. Validate finite values and `0 ≤ on < off ≤ full`, restoring the whole group to defaults when invalid.
- **Installer failures**: check every ADB exit code and stop after remote-command failures, avoiding stale files left by failed transfers.
- **Stale payloads**: remove unused redirect build artifacts and staged optional DLLs or configuration files no longer supplied by the module. Write payloads through temporary files and atomic replacement; skip injection if a required file is missing or copying fails.

### Changed

- Enable UI-pointer head-pose compensation by default (`gaze_vd_fix=1`). Gaze smoothing remains enabled by default. Both settings apply only to the pointer.
- Provide separate English and Chinese changelogs linked from the READMEs, and correct the manual mesh-installation permissions.
- Add `VD-PicoEnhance-v1.0.4.zip`, bundling the installer, module ZIP, hand mesh, license notices and checksums in one download.

### Upgrading

Install the full module and reboot the headset: this update includes the Zygisk injector. The installer preserves `hand_gesture.txt`; an explicit `gaze_vd_fix=0` continues to disable compensation. Change it to `1` or remove the line to use the new default.

If staying on v1.0.3, set both `gaze_vd_fix` and `gaze_filter` to `0` when streaming, then restart VD. That release applies pointer processing to streaming gaze too.

### On-device observation

The fixes passed one functional observation on PICO 4 Pro / VD 1.34.22.0 on 2026-10-02: hand/controller switching, pinch and ray recovery, both-hand passthrough, gaze and app restart all worked normally. Head-pose compensation was enabled (`gaze_vd_fix=1`), with gaze smoothing at its default of `1`. Logs confirmed pointer processing and streaming bypass; the captured crash buffer was empty.

## 1.0.3 — 2026-10-02

- The installer now uses the local ZIP and mesh beside the script, stops when files are missing, and no longer downloads assets automatically.

## 1.0.2 — 2026-10-02

- Add the one-shot installer as a release asset, covering module installation, hand mesh placement and headset reboot.

## 1.0.1 — 2026-10-02

- Enable the full compatibility layer by default (`mode=2`) and document hand mesh installation.

## 1.0.0 — 2026-10-02

- Initial public release with PICO hand tracking, hand/controller switching, hand passthrough, gaze-pointer processing, and build/release workflows.
