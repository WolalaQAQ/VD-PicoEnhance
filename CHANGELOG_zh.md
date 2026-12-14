# 更新日志

[English](CHANGELOG.md) | 简体中文

## 1.3.3 — 2026-12-15

### 变更与修复
- 将头显目标包名抽离为源码构建期可选参数，同时保持官方 Release 严格面向未修改的官方 `VirtualDesktop.Android`：
  - `zygisk/jni`、`mod/native` 与 `mixedvr/headset` 通过 CMake `-DVDHS_TARGET_PACKAGE=<包名>` 传入目标包名，Shell 手势 hook 安装成功时在日志中输出绑定的包名。
  - 在 `coldstart/` 中抽离 `CapabilityTarget.PACKAGE`，通过 `coldstart/build.ps1 -TargetPackage <包名> -OutputPath <目录>` 在构建目录生成覆盖常量，不改动跟踪源码。
  - `zygisk/build.ps1` 新增 `-TargetPackage <包名>`：校验合法 Android 包名，在独立临时目录编译，于暂存的 `module.prop` 写入 `targetPackage=<包名>` 并按精确行锚点更新 `service.sh` 与 `customize.sh`，成品输出到 `zygisk/dist/custom/<包名>/`，不改动默认 `zygisk/dist/vdhs_zygisk.zip`。
- 更新统一安装器（`tools/install-vd-picoenhance.ps1`）：自动读取并校验 `module.prop` 中可选的 `targetPackage=` 字段（缺省为 `VirtualDesktop.Android`），与设备端已安装模块核对一致，将手部网格写入 `/data/data/<targetPackage>/vdhs/`；缺少 `pc/` 目录时在报错中提示可传入 `-HeadsetOnly`。
- 将 ShadowHook 2.0.1 从仓内副本切换为 Git 子模块（`mod/native/third_party/shadowhook`），并在 `pc/driver/build.ps1` 支持优先读取 `OPENVR_ROOT` 下的本地 OpenVR 头文件。
- 扩充 CI 回归测试：覆盖 arm64 `libc++` 长字符串（`> 22` 字节）Shell 包名匹配与副进程隔离（`test_live_shell.py`、`test_memory_staging.py`），新增自定义包名端到端构建与隔离测试（`test_target_package.py`），以及自定义 `targetPackage` 与缺失 `pc/` 的安装器测试（`test-unified-installer.ps1`）。
- 在中英文 README 补充 PicoEnhance 套件门户入口，并在致谢栏署名感谢 `YukinoStuki2`（[PR #3](https://github.com/WolalaQAQ/VD-PicoEnhance/pull/3)）。

### 设计理由
- 通过 CMake 宏、构建期生成的 Java 常量与模块元数据统一参数化包名，既避免在公开仓硬编码或背书第三方包名，也无需依赖脆弱的全文件源码文本替换，同时保证默认官方发布流程完全隔离不变。
- 由 `install-vd-picoenhance.ps1` 直接读取 `module.prop` 的 `targetPackage=`，让同一份原版安装脚本即可处理官方包与自定义包，无需维护改写副本。

### 注意事项
- 官方 Release 与项目支持范围仍仅限未修改的官方 `VirtualDesktop.Android`；自定义 `-TargetPackage` 构建需自行从源码编译，其他包名未经官方验证，不保证兼容。
- PC 端 Virtual Desktop Streamer `1.34.25.0` 的手柄电量补丁无需重复修补；头显已保存的 `streaming_limits.txt`、`system_gestures.txt` 与 `hand_mesh_fb.bin` 会自动保留。
- 已通过全套离线测试（272 项工具测试、3 项原生检查、模块 ZIP 校验、Windows PowerShell 5.1 与 `pwsh` 双引擎安装器测试及 Release 整合包哈希校验）；自定义长包名（`> 22` 字节）构建已由 `YukinoStuki2` 在 PICO 4 Pro / PICO OS 5.13.7（Magisk + Zygisk）与客户端 `1.34.25.0`（`10723`）上实机验证通过。

## 1.3.2 — 2026-12-04

### 变更与修复
- 修复在 ReZygisk（`v1.0.0` / `515-333d423` 及当前 `main`）下，应用走非 USAP 启动路径（`nativeForkAndSpecialize`）时因 ABI 差异导致注入跳过的问题：ReZygisk 的 `api_exempt_fd(int)` 返回 `void` 而非 `bool`，导致调用 `api->exemptFd(fd)` 时读取未设置的返回值寄存器（`w0`），遇到偶数文件描述符即误判失败。
- 将 `zygisk/jni/module.cpp` 的载荷暂存全面重构为内存暂存，彻底移除 `api->exemptFd()` 与跨特化文件描述符传递：
  - 在 `preAppSpecialize` 阶段以 `O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK` 打开并校验载荷（普通文件、必填及内置网格非空、精确长度 EOF、单文件 16 MiB 上限与单次启动 32 MiB 总预算），完整读入堆内存后立即关闭所有模块 FD。
  - 在 `postAppSpecialize` 阶段以 `mkostemp(..., O_CLOEXEC)` + `rename` 原子落盘；对 `hand_mesh_fb.bin` 改用 `link()` + `unlink()` 原子无覆盖安装且绝不删除已有用户网格；每条成功/错误退出路径均立即释放缓冲。
  - 在 `__loader_dlopen` 匿名命名空间回退期间保留初始 `dlerror()` 并保持 `RTLD_NOLOAD` 句柄存活至调用结束。
- 加固 `zygisk/jni/vd_capability.cpp` 与 `zygisk/build.ps1`：为模块文件读取补齐 `O_NONBLOCK` 与大小上限校验；将 `-DANDROID_STL=none` 与 `-fno-threadsafe-statics` 精准限定于 Zygisk 注入器（`arm64-v8a.so` 从约 270 KB 精简至约 29 KB，零 `libc++abi` 导出）；打包前强制校验载荷大小上限，并新增内存暂存主机单元测试（`tools/checks/test_memory_staging.py`）。

### 设计理由
- 在 `preAppSpecialize` 阶段直接缓冲约 426 KB 的 VD 载荷（Shell 仅约 70 KB），可彻底摆脱对 `exemptFd()` 与 Zygote FD 清理机制的依赖，无论设备处于 Magisk 内置 Zygisk、ReZygisk、NeoZygisk 还是开启/关闭 USAP 池，均能保持一致行为。
- 对 `hand_mesh_fb.bin` 使用 `link()` + `unlink()` 原子无覆盖发布，确保用户自定义网格在任何并发或缺少内置网格场景下都不会被覆盖或误删。

### 注意事项
- 本次更新涉及 Zygisk 注入器（`arm64-v8a.so`），安装后需重启一次头显使其生效。
- PC 端 Virtual Desktop Streamer `1.34.25.0` 的手柄电量补丁无需重复修补；头显已保存的 `streaming_limits.txt`、`system_gestures.txt` 与 `hand_mesh_fb.bin` 会自动保留。
- 已在 PICO 4 Pro / PICO OS 5.13.7（SELinux Enforcing）、ReZygisk `v1.0.0 (515-333d423-release)` 与 Virtual Desktop `1.34.25.0`（`10728`）上，于默认开启 USAP 与强制关闭 USAP（`nativeForkAndSpecialize`）双路径实机验证通过。

## 1.3.1 — 2026-12-03

### 变更与修复
- 加固 Windows 统一安装器（`install-vd-picoenhance.ps1`）与 PC 驱动补丁脚本（`pc/driver/install.ps1`）：
  - 支持从 SteamVR 配置（`openvrpaths.vrpath`）、默认目录和系统卸载注册表自动定位 Virtual Desktop Streamer；支持 Magisk、KernelSU（`ksud`）与 APatch（`apd`），通过内核版本探测过滤非活跃 `ksud`，并在刷入阶段提示检查 Zygisk 状态。
  - 修复 Windows PowerShell 5.1 兼容性（纯 ASCII 脚本、无引号远端 shell 参数，以及提权 UAC 报错与取消原因透传）。
  - 修改 PC 或头显前先校验 PICO 4 / 4 Pro 设备身份、完整模块压缩包与手部网格数据；首次安装正确写入 `modules_update` 中的 `mode.txt` 并校验核心文件 SHA-256，重启前自动清理头显临时上传目录。
  - PC 端 Streamer 已更新、卸载或原件备份缺失/损坏时仍可正常卸载头显模块；未重启的首次安装直接取消待生效更新且不重启，已激活或损坏的活跃安装保留恢复脚本走正常重启卸载。
- 放宽手势模式启动助手（`coldstart`）的固件门控：已验证的 PICO OS 5.13.7 保持默认开启，其他 PICO 4 / 4 Pro Android 10 固件（含海外版）默认停用并可通过 `coldstart.sh enable` 手动启用；原生引导改为通过 JNI 读取 `Build` 信息，在加载 DEX 前完成筛选，不兼容的 PMS 结构锁存为 `unsupported` 不再持续重试。
- 增强托管与原生 Mod 稳定性：将码率/画质滑块解锁与“屏蔽系统手势”复选框异常隔离；`StreamingLimits` 改为临时文件 + 反射 `File.Move(..., true)` 原子覆盖（不引用 `File.Replace`），延迟读取或界面重建不覆盖用户新调值；在 `hand_gesture.txt` 新增 `ui_localize = 0` 可关闭中文界面汉化；原生与托管配置解析均兼容 UTF-8 BOM。
- 发布整合包补齐 `assets/mesh/README_zh.md`，对齐 `config/hand_gesture.example.txt` 与中英文 README 的默认值说明，并在发布 CI 中同时覆盖 PowerShell 7 与 Windows PowerShell 5.1 测试。

### 设计理由
- 在提权或写入前完成设备、压缩包和网格校验，可避免自定义 PC 目录、多 ADB 设备连接或中途失败留下半成品状态。
- 将默认开启的已验证固件与可手动开启的其他 PICO 4 / 4 Pro Android 10 固件分开，既方便非 5.13.7 用户主动试用，也能在不兼容的 PMS 布局上及时止损。
- 通过反射调用 `File.Move(string, string, bool)` 可避开 VD 裁剪版 Mono 缺失的 `File.Replace`，同时在写入失败时保留原有配置。

### 注意事项
- 本次更新涉及 Zygisk 注入器（`arm64-v8a.so`）与启动能力助手（`classes.dex`），安装后需重启一次头显使其生效。
- PC 端 Virtual Desktop Streamer `1.34.25.0` 的手柄电量补丁无需重复修补；头显已保存的 `streaming_limits.txt`、`system_gestures.txt` 与 `hand_mesh_fb.bin` 会自动保留。
- 已在 PICO 4 Pro / PICO OS 5.13.7（SELinux Enforcing）与 Virtual Desktop `1.34.25.0`（`10728`）上通过 Windows PowerShell 5.1 无线 ADB 实机验证。

## 1.3.0 — 2026-12-01

### 变更与修复
- 适配 Virtual Desktop `1.34.25.0`（`versionCode 10728`）：为串流页更新后的文案（`Track controllers in PCVR games`、`Track hands in PCVR games`）及取消勾选确认弹窗补充中文汉化，同时保留 `1.34.22.0` 与 `1.34.25.0`（`10722`）旧词条。
- 进入面向头显或握拳模式、`xrLocateHandJointsEXT` 失败或销毁 hand tracker 时复位捏合迟滞状态，避免恢复跟踪时在 `0.4–0.8 cm` 区间残留旧按下沿；在 `hj_diag()` 诊断日志中为 `pinchS` 增加 `IndexPinching` 数字按压标记（`!`）。
- 将 Valve Index 指虎与 PICO 光学手追的热切换拆分至独立仓库 [PicoIndexBridge](https://github.com/WolalaQAQ/PicoIndexBridge)，本整合包不再附带 `knuckles/` 组件与 `-WithKnuckles` 参数。
- 重写中英文用户与开发者文档（`README`、`docs/PC-SETUP`、`docs/ARCHITECTURE`）并保持双语对齐，同步更新 `1.34.25.0`（`10728`）的 SteamVR 裸手扳机说明。

### 设计理由
- VD `1.34.25.0`（`10728`）将 PCVR 裸手扳机从食指弯折估算改为直接读取 `aimState.PinchStrengthIndex` 与 `IndexPinching`。在非正常模式及追踪中断时清理按手保存的捏合迟滞状态，可在不改变常规 `pinch_on_cm` / `pinch_off_cm` 手感的前提下消除残留按下沿。
- 将 `PicoIndexBridge` 独立拆分可让 VD-PicoEnhance 专注 Virtual Desktop 运行时增强，避免每次 VD 适配都捆绑独立的 SteamVR 驱动与守护进程。

### 注意事项
- PC 端 Virtual Desktop Streamer 仍为 `1.34.25.0`，已安装的 PC 手柄电量补丁无需重新修补。
- 本次未改动 Zygisk 注入器（`arm64-v8a.so`），从 `v1.2.2` 升级载荷文件后在下次启动 Virtual Desktop 时自动生效，无需重启头显。
- 已在 PICO 4 Pro / PICO OS 5.13.7（SELinux Enforcing）与 Virtual Desktop `1.34.25.0`（`10728`）上验证通过。

## 1.2.2 — 2026-11-21

### 修复
- 修复在独立 Zygisk 实现（如 ReZygisk、NeoZygisk）下，应用经 Android USAP 进程池启动时因 `args->fds_to_ignore` 为空导致 `exemptFd()` 返回失败、进而跳过注入的问题。
- 修复独立 Zygisk 将模块库从 linker `soinfo` 列表隐藏后，直接调用 `dlopen()` 落入受限匿名命名空间而无法加载应用私有目录中 `libvdhs.so` / `libvdhs_shell.so` 的问题：常规 `dlopen()` 失败时改经 bionic `__loader_dlopen` 并借用默认命名空间中的 `liblog.so` 作为调用者加载载荷。

### 设计理由
- 在 Magisk 内置 Zygisk 和常规 fork 启动路径上保持原有 `exemptFd()` 与 `dlopen()` 行为不变，仅在 `fds_to_ignore` 为空或常规 `dlopen()` 被匿名命名空间拦截时启用兼容回退。
- 将载荷仍加载到默认 linker 命名空间，可完整保留 `dladdr()` 路径定位和现有 xDL 符号解析逻辑，无需改动载荷本体或 SELinux 策略。

### 注意事项
- 本次更新涉及 Zygisk 注入器（`arm64-v8a.so`），安装后需要重启一次头显让 Zygote 重新加载模块。
- 已在 PICO 4 Pro / PICO OS 5.13.7、SELinux Enforcing 与 ReZygisk v1.0.0 上验证：Shell 手势开关载荷（`com.picoxr.xrshell`）与 VD 启动能力助手均正常加载，VD 主载荷共用同一套暂存与加载路径。

## 1.2.1 — 2026-11-10

### 修复
- 修复启动或界面重建时恢复已保存画质档位，却误播“Rampage”等切档音效的问题。

### 设计理由
- 仅静默程序恢复；保留原生设置和界面更新，以及手动切档音效。

### 注意事项
- 保留已保存的码率和画质选择；已在 PICO 4 Pro／VD 1.34.25.0 验证。

## 1.2.0 — 2026-11-10

### 功能

- 直接扩展原生桌面／VR 码率滑块，范围约至原上限的 3 倍，并开放 VD 已有高画质档位，不增加额外开关；界面重建和应用重启后保留选择。
- 性能面板的最大码率与扩展范围同步，并保留实测带宽约束；不改相邻的码率数据。

### 设计理由

- 只扩展原生滑块范围，复用共享计算、设置同步和分辨率表，不新增原生 hook、不修改 APK，也不加入 Streamer helper。
- 保留实测带宽与自动码率行为，不伪造测速结果。
- 开放可选范围不等于提高当前选值，因此不再增加单独的启用开关。
- 最大码率只修正对应标签；原生更新在同一 UI 事件内完成修正，无需额外轮询线程或修改遥测。

### 注意事项

- 完整模式自动开放扩展范围，当前选值保持，原来的低码率和低画质仍可选择。
- 要按手动选择的扩展码率运行，在 PC 端 Streamer 关闭“自动调整码率”；实测带宽及编解码能力仍会影响实际效果。
- 分辨率改动需按 VD 提示重启 VR 串流。性能面板的渲染分辨率百分比相对当前生效档位计算，不是固定的 130% 上限。
- 已在 PICO 4 Pro／VD 1.34.25.0 完成滑块范围与最大码率显示的真机验收。

## 1.1.0 — 2026-11-05

### 功能与修复

- 适配 VD／Streamer 1.34.25.0，同时保留 1.34.22.0 的 PC 电量补丁。
- PICO 扩展编号改为接在原版枚举之后，避免与新版新增的 HTC 透视扩展冲突。
- PC 电量补丁按原版驱动的精确身份选择调用地址。Streamer 更新后，新旧原件分别备份，卸载恢复当前版本。
- 汉化保留新版以太网信息中的动态值，并补充服务器不可达提示。
- 打包时同步选装头显模块与基础模块的版本号和版本码。

### 设计理由

- 以语义版本开始1.1功能版本线：不兼容变更升MAJOR，向后兼容的新功能升MINOR，仅修复升PATCH；提升高位时低位归零，预发布使用`-dev.N`／`-rc.N`。已发布版本保留原编号。
- 继续复用原版 OpenXR 和电量传输链路，不修改 APK，也不改变指虎模块的独立通信与拿放规则。

### 注意事项

- 已在 PICO 4 Pro／PICO OS 5.13.7、SELinux Enforcing 下完成 VD 1.34.25.0 的界面、系统手势屏蔽、手部透视、眼追操作模式、PICO 手柄电量、左右指虎热切换与 SteamVR 菜单验收。
- VD 1.34.25 的“自动隐藏双手”计时开始生效。若希望双手不因闲置而隐藏，可在 VD 输入页关闭该选项；这不代表追踪丢失，也无需修改模块。
- Streamer 自动更新会替换 PC 电量补丁，退出 SteamVR 后需重新运行对应整合包的安装器。

### 升级

- 下载 `VD-PicoEnhance-v1.1.0.zip`，退出 VD 和 SteamVR 后，运行包内安装器。安装器升级头显模块和 PC 电量补丁，最后重启一次头显。
- 已安装的 PicoHand<->Knuckles 会自动升级，并保留配对、设置及启用／停用选择；首次安装仍需使用 `-WithKnuckles` 选装。

## 1.0.10 — 2026-10-25

### 修复

- 修复 SELinux Enforcing 下无法用手势启动 VD 的问题。启动助手改为通过 root Zygisk companion 读取已保存的启用／停用选择，不再在 system_server 专门化阶段穿越 root 私有目录。
- 修复选装 PicoHand<->Knuckles 头显 daemon 的状态误报。系统手追配置读取失败时，STATUS 现在报告错误，不再让 PC 将后端误判为就绪。

### 设计理由

- companion 只读一个固定设置，仅返回缺失、关、开或错误四种状态。保存的选择优先；只有文件确实不存在才沿用模块默认值，读取或连接失败不会启用助手。
- 不增加 SELinux 规则。开机延后、VD 专属能力声明、指虎拿放判据、配对及恢复行为保持不变。

### 升级与验证

- 下载 `VD-PicoEnhance-v1.0.10.zip`，退出 VD 和 SteamVR 后，照常运行包内安装器。已安装的选装模块会一起升级，设置、配对与启用／停用选择保留；头显最后重启一次。
- 已在 PICO 4 Pro／PICO OS 5.13.7、VD 1.34.22.0、SELinux Enforcing 下验证：手势启动、手追、手部透视、左右指虎拿起／放下切换及菜单恢复。现有固件匹配要求不变。

## 1.0.9 — 2026-10-24

这个版本让 SteamVR 显示 PICO 手柄电量，并新增可选模块 **PicoHand<->Knuckles**：拿起或放下 Valve Index 指虎（Knuckles）时，自动在指虎与 PICO 光学手追之间切换。同一个安装器即可装好两者。

### 功能

- **SteamVR 显示手柄电量。** PICO 手柄电量通过 VD 原有的手柄数据传输，再由补在你本机 VD PC 驱动上的补丁发布到 SteamVR。补丁只承载电量。手柄暂时失去读数时，电量会标为不可用而不是报告 0%；真实的 0% 仍会显示。
- **PicoHand<->Knuckles（可选）。** 拿起 Index 指虎时，系统手追（包括系统手势输入）关闭；放下后，光学手回来。拿起是同一只指虎的触摸板被触摸且在移动；放下是所有在线指虎都明确松开触摸板并静止 1 秒。由 PC 判断何时拿起或放下，头显上独立的 root daemon 通过局域网执行切换。切换不依赖 Virtual Desktop 的视频画面、VD 内的 hook、面捕 Bridge 或 ADB；PC 端是一个随 SteamVR 启停的小型 SteamVR driver。
- **自动发现与重连。** 一次配对后，PC driver 会在局域网中自行找到头显；同一局域网内任一端换地址后仍能找到，网络短暂中断或 SteamVR 待机返回后会自动重连。已保存的 Stop 或停用选择保持停止。
- **支持新版 SteamVR。** 触摸板输入同时支持 SteamVR 的 DriverInput 005，并保留 003、004，旧版 SteamVR 继续可用。
- **一个安装器。** `install-vd-picoenhance.ps1` 默认安装 VD-PicoEnhance 和电量显示，首次安装时只有加 `-WithKnuckles` 才安装 PicoHand<->Knuckles 并完成配对。同一脚本还提供 `-Action Disable`、`Enable`、`Status`、`Configure`（刷新配对）、`UninstallKnuckles` 和 `Uninstall`。已安装的模块会被保留并升级，其启用或停用选择也不变，不必再次传入该参数。
- **开机与升级更稳。** 头显模块自己的启动工作改为等 Android 报告开机完成后再执行。从 1.0.8 升级已覆盖；若头显上残留指虎切换的早期测试版本，会先按顺序将其退役，再启动新服务。
- **手部优先级恢复。** PC driver 只在真正做出切换决策后才设置光学手的优先级，Stop 时把原优先级放回。恢复尚未完成时，原值会继续保存，SteamVR 卸载 driver 前还会做最后一次恢复。

### 安装与升级

只需下载 `VD-PicoEnhance-v1.0.9.zip`，安装脚本、模块包和手部网格都在里面。解压后退出 VD 和 SteamVR，连接已授权调试与 root 的头显，在解压目录运行：

```powershell
# VD-PicoEnhance 与 PICO 手柄电量
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-vd-picoenhance.ps1

# 同上，并加装 PicoHand<->Knuckles
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-vd-picoenhance.ps1 -WithKnuckles
```

头显会在最后重启一次，之后正常启动 VD 和 SteamVR 即可。从 1.0.8 升级时运行同一条命令；已安装的 PicoHand<->Knuckles 会一起升级。日常使用、停用和卸载见[安装与使用](https://github.com/WolalaQAQ/VD-PicoEnhance/blob/v1.0.9/docs/PC-SETUP_zh.md)。

### 设计理由

- PicoHand<->Knuckles 是独立的 SteamVR driver 加独立的头显 daemon，通过局域网直接连接。与 Virtual Desktop 分开，PC 补丁就只需承载电量。
- 做成选装。基础安装不会改动头显的手追设置，只有选择了该模块的用户才会获得改动它的 root daemon。
- daemon 复用头显现有的系统手追控制后端：改动前先保存原设置，在 Stop、断连、3 秒控制租约到期或崩溃时恢复原值。
- 没有指虎时，模块只向头显查询状态，不写手追偏好，也不改系统设置。缺少读数不算松开，所有指虎都消失时恢复原状态。
- 发现使用单独的小型 UDP 交互，与原有的 TCP 控制协议分开。它复用同一个配对密钥，TCP 协议本身不变。它不增加 PC 常驻程序，也不依赖面捕 Bridge。
- 发行包不含任何 Virtual Desktop DLL（无论原件还是修补后的）。电量补丁在你本机用自己那份驱动生成，安装器保存精确原件。
- PICO OS 5.13.7 开机早期存在平台层停顿，停用模块时同样出现，可能让音频和桌面延迟一分钟以上。模块自己的工作放到开机完成之后，就不会落在这段窗口里。VD 的 OpenXR 兼容层仍在 VD 启动时加载，因为它必须在 VD 枚举扩展之前就位。

### 注意事项

- PicoHand<->Knuckles 适用于 PICO 4 和 PICO 4 Pro，不依赖眼追或面捕硬件；两种机型的头显后端目前均要求完整固件指纹匹配已验证的 PICO OS 5.13.7 构建。使用时需要头显 root、SteamVR 中的 Index 指虎，以及处于同一私有局域网的 PC 与头显；网络需放行 UDP 组播和 TCP／UDP 29744 端口，开启客户端隔离的访客网络可能阻断。
- 自动模式运行且指虎稳定定位后，每只已开启的指虎都需触摸并完全松开触摸板一次，包括暂时不用的另一只。仍在线但触摸状态未知的指虎不算松开。
- 发现和控制都以明文发送配对密钥，请在可信的家庭网络中使用，不要将 29744 端口映射到公网。配对保存在运行安装器的 Windows 用户下。
- 运行安装器前退出 VD 和 SteamVR。ADB 只用于安装、配对和持久启停管理。
- PC 电量补丁针对受支持的 Windows x64 VD Streamer 1.34.22.0，未知版本和外部修改会被拒绝。电量数据不可用时，手柄输入照常工作。
- 已在 PICO 4 Pro／PICO OS 5.13.7、VD 1.34.22.0 上核对：用本整合包升级官方 1.0.8 模块并开机，已有的指虎模块、电量补丁和配对均保留；在较新的 SteamVR 上，左右指虎双向拿放通过；自动发现、SteamVR 待机后重连和 Stop 通过。此前对同一套切换逻辑的测试显示，指虎模式下不弹系统菜单、不重定位，放下后手追恢复。没有实际改动过路由器的 DHCP 地址，地址跟随由模拟网络测试覆盖。

## 1.0.8 — 2026-10-19

### 功能

- 按追踪能力支持普通 PICO 4，同时保留 Pro 的眼动功能。
- 在 VD 输入页提供唯一的系统手势屏蔽开关，默认关闭并保存用户选择，无需先编辑外部配置启用支持。
- 中文系统自动汉化控制面板和 SteamVR 性能面板，名称、实时数值和单位保持原样。
- 修正文案变化及混合字体字段的显示，译文外观不变时不再额外请求重绘。
- 在已验证的 PICO 4 Pro／OS 5.13.7／Android 10 固件指纹上启用手势模式启动 VD，不修改官方 APK 或全局追踪设置。
- 通过 xDL 共用已映射库的符号解析，并在 PowerShell 5.1／7 上生成兼容的模块 ZIP。

### 设计理由

- 按能力启用追踪功能，不为适配 PICO 4 而裁掉 Pro 功能。
- 复用 VD 的界面资源和文字变化事件；内存中的启动声明与 Shell 手势屏蔽开关独立工作。

### 升级与验证

- 请安装完整模块并重启头显。已有功能配置、自定义网格和界面选择保留；旧的模块级 `payload/system_gestures.txt` 不再使用。切换载荷模式后也需重启头显。
- 已在 PICO 4 Pro／OS 5.13.7、VD 1.34.22.0 上测试，贡献者确认普通 PICO 4 工作正常。104 项回归测试、构建及 PowerShell 5.1／7 打包检查通过，构建零警告／错误。
- 启动支持保留显式启用／停用选择。构建需要 JDK 17、Android platform 35 和 build-tools 35.0.0。
- 感谢 [misaka18848](https://github.com/misaka18848) 在 [PR #1](https://github.com/WolalaQAQ/VD-PicoEnhance/pull/1) 中的 PICO 4 兼容工作、[PR #2](https://github.com/WolalaQAQ/VD-PicoEnhance/pull/2) 的界面开关与汉化，以及真机测试。

## 1.0.8-dev1 — 2026-10-18

### 功能

- 按追踪能力启用对应功能，不再为缺少眼追／面捕硬件的设备删除 Pro 眼动路径；保留指针专用增强与串流眼动原样通过。
- 基于 PR #1 新增可选的 PICO Shell 系统手势屏蔽。`payload/system_gestures.txt` 默认 `0`，启用要求完整模式和整机重启。
- 复用已内置的 xDL，集中解析已映射目标的符号；同一批查询固定同一库，不强制加载，也不跨 APK 拼凑结果。
- 模块 ZIP 显式使用正斜杠条目名，兼容 Windows PowerShell 5.1 与 PowerShell 7，并加入离线包内容检查。

### 设计理由

- 能力检测与输入选源策略分开。保留应用级活动输入查询，不加入属性回退、手柄静止超时策略或 Harmony 修改。
- 系统手势只在 Shell 的逐应用判定入口处理，不加入 runtime 服务事件拦截、全局手追改动或进程优先级推断。

### 注意事项

- 这是源码／构建候选，不是正式发布；尚未安装或进行头显测试，新增机型支持与 Shell 行为仍待真机验证。
- 关闭手势屏蔽或切到模式 `1` 后，需整机重启移除已安装的 Shell hook；仅重启 VD 不会卸载它。

## 1.0.7 — 2026-10-10

- 为眼动消费者栈遍历补齐 Mono GC 线程状态的进入／退出配对，修正进入 SteamVR 时并发首次查询可能触发的 `STATE_BLOCKING / DO_BLOCKING` 崩溃路径。缺少线程状态 API 时跳过指针增强；串流眼动继续保留上游结果。
- 2026-10-10 在 PICO 4 Pro / VD 1.34.22.0、PicoET dual/on 下完成两次启动并进入 SteamVR 的实机观察，用户确认均未闪退且随后主动退出。其中一次日志确认 HMD-only 输入；两次首次并发眼动查询均完成分流，安装后的 crash buffer 无新增记录。尚未做长时间稳定性观察。

## 1.0.6 — 2026-10-08

- 默认开启全部已实现的用户功能，补齐 SteamVR 手部透视开孔（`pt_hole=1`）和 300 ms 手部关节冻结门控。开孔半径默认 0.1 m，与 VD 的手部窗口一致。
- 网格纳入 Magisk 模块 ZIP，Zygisk 在首次启动时自动放置缺失的网格；直接刷入模块也无需再手动复制。已有自定义网格保留，一键安装显式指定 `-MeshPath` 时可替换。
- 保留 `hand_gesture.txt` 中的显式设置；SteamVR 手透继续跟随 VD 自身开关，不强改应用设置。调试日志、纯 alpha 诊断与 `pt_style` A/B 诊断默认关闭。
- 托管与原生构建无警告，模块打包、shell／PowerShell 语法检查与公开内容检查通过。
- 本轮默认值及自动网格安装尚未完成头显真机验证。

## 1.0.5 — 2026-10-03

- 推送版本标签后，由 GitHub Actions 自动构建、打包并发布整合包。Release 仅发布 `VD-PicoEnhance-v<版本号>.zip`，安装脚本、模块 ZIP、手部网格、许可说明和校验文件均包含在包内。
- 安装脚本帮助和文档同步使用整合包下载方式。

## 1.0.4 — 2026-10-03

### 修复

- **注视点串流**：将模块的眼动平滑、跳变确认、无效样本保持及头部姿态补偿限定到界面指针调用。串流、追踪转发和未识别调用保留上游姿态及有效标志，滤波历史改为线程独立。
- **启动内存越界**：为新增的 hand 和 controller 扩展各预留一个槽位，修复扩展列表的堆越界写。
- **首次安装权限**：安装脚本设置应用载荷目录的所有者、权限和 SELinux 标签，使应用可以写入载荷。
- **Hook 部分失败**：核心与透视 hook 分别在整组成功后启用，失败时回滚；未启用的回调直接转交原函数。后台托管加载器和输入诊断不再在安装失败时尝试 runtime 协商。
- **手部射线**：仅采用同时具有 computed、valid 标志且姿态数值有效的 runtime 射线，否则使用合成射线，避免继续使用已失效的旧姿态。
- **捏合配置**：将示例阈值纠正为 `0.4/0.8/3.0` cm，并说明强度公式。校验数值有限且 `0 ≤ on < off ≤ full`，无效配置整组恢复默认值。
- **安装失败处理**：检查每一步 ADB 调用的退出码，远端操作失败时停止后续步骤，避免使用传输失败后残留的旧文件。
- **旧载荷残留**：构建时移除未选用的旧 redirect DLL，注入时清理模块已不再提供的可选 DLL 和配置。载荷文件先写入临时文件再原子替换，必需文件缺失或复制失败时跳过注入。

### 调整

- 界面眼动指针的头部姿态补偿默认开启（`gaze_vd_fix=1`），眼动平滑继续默认开启。两项设置均只影响指针。
- 更新日志分别提供中英文文件，由 README 链接进入；修正手动安装网格的权限设置。
- 新增整合包 `VD-PicoEnhance-v1.0.4.zip`，包含安装脚本、模块 ZIP、手部网格、许可说明和校验文件，一次下载即可解压安装。

### 升级

此轮更新包含 Zygisk 注入器，请安装完整模块并重启头显。安装脚本保留 `hand_gesture.txt`；已有的 `gaze_vd_fix=0` 会继续关闭补偿，改为 `1` 或删除该行即可使用新默认值。

如果继续使用 v1.0.3，串流时请把 `gaze_vd_fix` 和 `gaze_filter` 都设为 `0`，然后重启 VD。该版本会将指针处理同时应用到串流眼动。

### 实机观察

2026-10-02 在 PICO 4 Pro / VD 1.34.22.0 上完成修复构建的一轮功能观察：手／手柄切换、捏合与射线恢复、双手透视、眼动和重新启动均正常。当时头部补偿已开启（`gaze_vd_fix=1`），眼动平滑使用默认值 `1`。日志确认指针增强生效、串流眼动跳过增强，读取的 crash buffer 为空。

## 1.0.3 — 2026-10-02

- 安装脚本改为使用同目录下的本地 ZIP 和网格文件；缺少文件时退出，不再自动下载。

## 1.0.2 — 2026-10-02

- 新增一键安装脚本，并随 Release 提供；支持安装模块、放置手部网格和重启头显。

## 1.0.1 — 2026-10-02

- 默认启用完整兼容层（`mode=2`），补充手部网格安装说明。

## 1.0.0 — 2026-10-02

- 首个公开版本，提供 PICO 手追、手／手柄切换、手部透视与眼动指针处理，以及构建和 Release 工作流。
