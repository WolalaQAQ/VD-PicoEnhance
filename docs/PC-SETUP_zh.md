# PC 安装与日常使用

[English](PC-SETUP.md) | **简体中文**

整合包安装 VD-PicoEnhance 头显模块，并修补 PC 上的 Virtual Desktop 驱动，让 SteamVR 显示 PICO 手柄电量。

Valve Index 指虎与 PICO 光学手追之间的热切换现由 [PicoIndexBridge](https://github.com/WolalaQAQ/PicoIndexBridge) 维护。

## 安装前的准备

- 已 root 且开启 Zygisk 的 **PICO 4** 或 **PICO 4 Pro**，以及未修改的官方 Android Virtual Desktop **1.34.22.0** 或 **1.34.25.0**。
- 如需 PC 端 SteamVR 手柄电量显示：装有 Virtual Desktop Streamer **1.34.22.0** 或 **1.34.25.0** 与 SteamVR 的 Windows x64 PC（使用 `-HeadsetOnly` 时不需要）。
- PC 上可用的 Android platform-tools（`adb`），并在头显上授权调试与 shell root 权限。

## 一次完成安装

1. 从 Release 下载并完整解压 `VD-PicoEnhance-v<版本号>.zip`。
2. 退出 **Virtual Desktop** 和 **SteamVR**，通过 USB 或已授权的无线 ADB 连接头显。
3. 在运行 SteamVR 的同一 Windows 账户中打开普通 PowerShell，进入解压目录并运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-vd-picoenhance.ps1
```

写入 PC 文件时会弹出 Windows 管理员确认，同意即可，无需将整个终端提权。

安装器会自动从 SteamVR 配置或常见安装目录查找 Virtual Desktop Streamer，就地修补 PC 上的 VD 驱动、刷入头显模块（支持 Magisk、KernelSU 和 APatch）与缺失的手部网格，并重启一次头显。

### 常用安装参数

| 参数 | 说明 |
|---|---|
| `-Adb <路径>` | `adb` 不在 `PATH`、脚本同目录或 Android SDK `platform-tools` 时手动指定 `adb.exe` |
| `-Serial <设备>` | 连接多台设备时指定目标序列号或无线 ADB 地址 |
| `-DriverPath <路径>` | 未能自动找到 Streamer 时手动指定 `driver_VirtualDesktop.dll` 完整路径 |
| `-NoReboot` | 跳过自动重启，由你稍后手动重启（下次开机生效） |
| `-MeshPath <文件>` | 显式替换已有 `hand_mesh_fb.bin`（默认保留已有文件） |
| `-HeadsetOnly` | 仅安装或卸载头显模块，不改动 PC 文件 |
| `-Mode 1` | 设为注入对照测试模式（默认为完整模式 `2`） |

## 日常使用

正常启动 Virtual Desktop 和 SteamVR 即可。默认安装（未加 `-HeadsetOnly`）后，PICO 手柄电量会自动显示在 SteamVR 中。

## 常用管理命令

在解压目录执行以下命令。除 `Status` 外，其余操作均需通过 ADB 连接头显。

| 命令 | 作用 |
|---|---|
| `.\install-vd-picoenhance.ps1 -Action Status` | 查看本机 PC 电量补丁状态，无需连接头显。 |
| `.\install-vd-picoenhance.ps1 -Action Uninstall` | 恢复 PC 原版 VD 驱动（若已修补）、移除 `vdhs_zygisk`，并在移除了已激活模块时重启 |

在标准 Windows PowerShell 中执行时，在命令前加上 `powershell -NoProfile -ExecutionPolicy Bypass -File`，需要时补充 `-Adb` 或 `-Serial`。

### 升级方式

退出 Virtual Desktop 和 SteamVR，使用新版整合包重新运行 `install-vd-picoenhance.ps1`。PC 补丁会从已保存的原件备份干净重建，头显模块更新并重启一次。

如果从仍保留旧版 MixedVR 追踪基线（`/data/adb/vdhs_mixedvr`）的早期版本升级，请在升级头显固件前完成还原或升级——旧版基线恢复助手仅在 PICO OS 5.13.7 上运行。

## 故障排查

| 现象 | 排查方式 |
|---|---|
| 安装器拒绝修补 PC 驱动 | 彻底退出 SteamVR（确保 `vrserver.exe` 未运行），确认 Virtual Desktop Streamer 为 `1.34.22.0` 或 `1.34.25.0`。 |
| Streamer 更新后手柄电量消失 | Streamer 更新覆盖了 `driver_VirtualDesktop.dll`。退出 SteamVR，用适配新版 Streamer 的整合包重新运行安装器。 |

## 安装器改动了什么

- **PC 端 VD 驱动**：仅修补 Virtual Desktop Streamer 目录下的 `OpenVRDriver/bin/win64/driver_VirtualDesktop.dll` 以发布电量，并在同目录保留精确原件备份与安装记录。未知版本、外部改动或 SteamVR 运行中会被拒绝，后续 Streamer 更新也不会被旧备份覆盖。修补后的 DLL 在你本机生成、未签名，无需调整 Windows 安全策略。
- **Android APK**：始终保持原样。Release 整合包中不包含任何原版或修补后的 Virtual Desktop DLL。
