# Purer Windows 移植说明（技术架构）

本仓库同时包含 Purer 的 **Android 版**与 **Windows 桌面版**，两者共用同一套 Dart
业务与 UI 代码；Android 与 Windows 只是各自加了一层平台桥接（Windows 的实现位于
`lib/services/windows/` 与 `windows/runner/`）。两个平台可分别构建，互不影响。

## 结论

采用 **Flutter Windows 桌面版直接复用现有 Dart 代码**（不改业务层），只替换 Android
平台桥接层。不采用原生重写（4 万行 Dart 需重写、周期长），也不采用 Tauri + WebView2
（WebView2 多进程内存通常不低于 Flutter，且 UI 全要重写）。

## 为什么复用代价低

cloud-only 构建里真正的重活已经是跨平台 Dart：

- WebDAV / 115 / UC 客户端全部是 `dart:io HttpClient`；
- 图片下载、缩略图/雪碧图缓存、刮削、进度存储、日志、`127.0.0.1` 视频代理都是纯 Dart；
- 云端图片由 Flutter 引擎自带编解码器解码（Windows 引擎同样支持 JPEG/PNG/GIF/WebP/BMP）；
- 视频用 `media_kit`（libmpv），其 fork 的 `media_kit_video` 已带完整 Windows 后端
  （ANGLE→D3D11 共享纹理→Flutter 外部纹理，GPU 路径不回读 CPU）。

Android 原生 1.4 万行 Kotlin 里，cloud 路径只用到 7 个 handler（媒体/存储/分享/设备/
无障碍/窗口），其余（本地媒体库、Exif/Glide 本地解码、壁纸等）在本构建中本就是死代码。

## 架构

```
┌──────────── Flutter UI 层（原样复用）────────────┐
│ 浏览页 / 图片查看器 / 视频页 / 刮削页 / 设置 / 日志 │
├──────────── Dart 业务层（原样复用）───────────────┤
│ cloud_fetch_service · disk/media cache · scraper  │
│ webdav/115/UC client · 127.0.0.1 视频代理 · 进度存储│
├──────── 平台服务接口（现有抽象，按平台注册）────────┤
│ Device / Window / Storage / Share / MediaFetch …   │
├─────────────────────────┬─────────────────────────┤
│ Android：现有 Kotlin     │ Windows：lib/services/windows/ │
│ （保留，不动）           │ 纯 Dart + 少量 Win32 FFI      │
└─────────────────────────┴─────────────────────────┘
视频：media_kit + libmpv-2.dll + ANGLE（D3D11）→ Flutter 纹理
```

注册在 `lib/services/common/services.dart` 的 `initPlatformServices()` 按平台选择实现；
Windows 分支位于 `lib/services/windows/`：

| 文件 | 作用 |
|---|---|
| `windows_support.dart` | Win32 FFI：`GlobalMemoryStatusEx`（内存）、`SetThreadExecutionState`（常亮）、窗口通道（全屏/窗口位置） |
| `windows_services.dart` | Device / Window / Storage / Share 的 Windows 实现 |
| `windows_media_fetch_service.dart` | 媒体桥接：视频帧返回空 → 自动落到 libmpv 抽帧；时长由 libmpv 探测 |

Dart 侧改动（集中在平台分支，不动业务逻辑）：
`services.dart`、`model/device.dart`、`model/settings/settings.dart`、`model/settings/modules/cloud.dart`、
`services/media/cloud_fetch_service.dart`（仅内存读取）、`services/accessibility_service.dart`、
`theme/system_ui.dart`、`theme/themes.dart`、`plugins/purer_video_mpv/src/controller_video.dart`，
以及新增 `lib/utils/memory_info.dart`、`lib/utils/platform_compat.dart`、
`lib/widgets/common/desktop_shortcuts.dart`、`lib/widgets/common/horizontal_mouse_wheel.dart`。

## Android → Windows 组件映射

| 能力 | Android | Windows |
|---|---|---|
| 视频播放/抽帧/元数据 | libmpv + MediaMetadataRetriever 兜底 | libmpv 直接承担（`vo: libmpv`, `hwdec: auto-safe`→D3D11VA） |
| 图片缩略图/原图 | Dart 下载 + Flutter 解码 | 不变 |
| 平台视频抽帧 | MediaMetadataRetriever | 返回空 → libmpv 抽帧 |
| 目录 | Android 私有目录 | `%LOCALAPPDATA%\\Purer\\{data,cache}` |
| 保存/打开文件 | SAF 选择器 | `file_selector` 系统对话框 + `dart:io` 流式下载（可取消、带进度） |
| 分享 | 系统分享面板 | 下载到 Downloads 并在资源管理器选中（文案“打开所在文件夹”） |
| 常亮 | `FLAG_KEEP_SCREEN_ON` | `SetThreadExecutionState` |
| 全屏 | 隐藏状态栏 | runner 无边框全屏（设置/F11），记住窗口位置 |
| 设备信息 | `androidInfo` + capabilities | `windowsInfo` + 常量能力表 |
| 内存预算 | `/proc/meminfo` | `GlobalMemoryStatusEx`；桌面默认上限 512 MB |
| 后退 / 前进 | 系统返回键 | Esc / Alt+← / 鼠标侧键（`DesktopShortcuts`）；Alt+→ 前进，Alt+↑ 上级 |
| 缩略图列数 | 双指缩放 | Ctrl + 滚轮（或 Ctrl+加减号键） |
| 浏览页光标 | 触摸点按 | 方向键移动光标、Enter 打开、Space 选择、F2 重命名、Del 删除、Ctrl+A 全选 |
| 右键菜单 | 长按/更多 | 右键条目/图片/视频弹出操作菜单（带快捷键提示） |
| 看图翻页/缩放 | 滑动手势/双指 | ←→/PageUp/PageDown/Home/End/滚轮翻页，Space 自动翻页，Ctrl+滚轮 或 +/-/0 缩放 |
| 视频播放控制 | 点按/滑动 | Space/K 播放、←→ 快退快进、↑↓/滚轮 音量、M 静音、[ ] 倍速、F 全屏、O 播放列表 |
| 快捷操作总览 | — | F1（`showDesktopShortcutsHelp`，内容按当前绑定生成） |
| 自定义快捷键 | — | 设置页「快捷键」→ `CloudShortcutsSettingsPage`：点一行录下新按键，冲突提示，单项/全部恢复默认 |

## 构建（Windows exe 在 Windows 本机构建；apk 在 WSL 构建）

两端环境不同，分开构建：**APK 在 WSL（Linux）里用 `./build_release.sh` 构建**（WSL 有完整的
Flutter + Android SDK + JDK 21 链）；**Windows exe 必须在一台装有工具链的 Windows 机器上构建**，
WSL/Linux 上 `flutter build windows` 会直接报 “only supported on Windows hosts”。Windows 侧需要：

1. **Flutter 3.47.6**（Windows 版），已 `flutter config --enable-windows-desktop`；
   （本机路径 `D:\Program Files\Environment\flutter`）
2. **Visual Studio 2022**，勾选“使用 C++ 的桌面开发”+ Windows 10/11 SDK；
   （本机路径 `D:\Program Files\Environment\VS2022`）
3. **7-Zip**：media_kit 的 Windows libs CMake 步骤会下载
   `libmpv` 与 `ANGLE` 的 `.7z` 并解压。
   （本机路径 `D:\Program Files\Tools_A\7zip`）

然后在 Windows 终端里、仓库目录下运行：

```bat
build_release_windows.bat
```

产物在 `build\windows\x64\runner\Release\`（`purer.exe` + DLL + `data\`）。只有在用户明确提出时才构建 Windows。

首次构建时 CMake 会从 GitHub 下载 libmpv（约 11.6 MB）和 ANGLE（约 5 MB），需可访问网络。

## 体积 / 内存（构建后实测为准）

| 组成 | 大小 |
|---|---|
| `flutter_windows.dll` | 21.3 MB（release） |
| `app.so`（AOT） | ~8 MB |
| `icudtl.dat` + assets + exe + 插件 DLL | ~1.5 MB |
| `libmpv-2.dll` | 37.7 MB（fork 2024-10） |
| ANGLE（libEGL/libGLESv2/d3dcompiler_47/vk_swiftshader/vulkan-1/zlib） | 18.6 MB |
| **合计** | **约 87 MB**（zip 约 30–35 MB） |

- 体积大头是 libmpv（抽帧/元数据/播放都靠它）与 Flutter 引擎；如需更小可在
  `media_kit_libs_windows_video` 的打包清单里裁掉 `vk_swiftshader/vulkan-1/zlib` 与系统已自带的
  `d3dcompiler_47`（极老显卡的软件兜底会变少）。
- 内存：Flutter Windows release 引擎基线约 100–160 MB；桌面默认把解码位图预算压到 512 MB
  （可在设置中调），mpv 每实例 demuxer 缓存 2×32 MB。空闲约 130–200 MB，1080p 硬解再 +100–250 MB。

## 未在 WSL 上验证的部分

原生 runner 的 C++（`windows/runner/flutter_window.cpp` 的窗口通道、全屏、窗口位置持久化）
与 CMake 打包只能在带 MSVC 的 Windows 上编译验证；Dart 部分已通过 `flutter analyze`
（0 error）与全部 101 项单元测试。
