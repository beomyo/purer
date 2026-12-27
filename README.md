<p align="center">
  <img src="android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png" width="128" alt="Purer 图标" />
</p>

<h1 align="center">Purer</h1>

<p align="center">只保留云服务浏览的相册应用（Android / Windows）</p>

Purer 是一款用于浏览 **WebDAV / 115 / UC** 网络相册的独立应用（Android 与 Windows
共用同一套代码）。应用启动后直接进入云服务列表，不扫描本地媒体库。

## 功能

- 管理三种云服务：
  - **WebDAV**（名称、地址、账号、TLS 选项）
  - **115**：直接在应用内登录账号（Cookie），浏览、缩略图、播放都走 115 自己的接口，
    不再需要 OpenList 中转；请求按 115 驱动同样的限速（每秒 2 次）发出，避免触发风控
  - **UC**：同样直连 UC 网盘接口（`pc-api.uc.cn`），浏览、缩略图、播放、删除、移动/重命名，
    也可以承载共用缩略图缓存
- 共用缩略图缓存（缩略图与雪碧图，需要写入文件）可以放在 WebDAV 或 UC 账号上，
  115 暂不支持（它的上传是另一套加密协议）；缓存按原目录结构镜像，115/UC 的文件夹
  以服务名作为顶层目录（单账号时是 `115` / `UC`，同类多账号才追加账号 id 后缀），
  桌面刮削器生成的缩略图/雪碧图可直接复用；该顶层目录名在首次使用时即固定下来，
  之后再增删同类账号也不会改变
- 网格 / 列表 / 马赛克三种浏览布局，可双指缩放调整列数
- 远端图片缩略图，远端视频由系统媒体栈抽帧（libmpv 作为后备）
- 抽帧速率限制（默认 2 次/秒，可按文件夹覆盖）与后台缩略图刮削（带详情页：
  进度、每个视频的结果与失败原因、失败重试、单个视频重试）
- 可选的共用缩略图缓存（WebDAV 或 UC）：缩略图按原目录结构镜像保存，文件名带视频时长
  （如 `00.10.00_vid.mp4.jpg`），重新刮削时一次列目录即可跳过已完成视频；
  无法解码等会重复出现的失败也会记录为 `<视频名>.failed-<原因>`，后续刮削直接
  跳过，成功或手动重试后自动清除
- 缩略图刮削可随时停止，之后从停止的位置继续；批量选择后可重新生成缩略图
- 文件夹长按可移动、重命名、删除；批量选择后可移动、重命名、删除文件，共享缩略图与雪碧图缓存会随文件一起移动或重命名（服务端 MOVE，不重新下载）；文件夹重命名/移动时，其缩略图进度、按文件夹的布局与限速、上次滚动位置也随之迁移
- 雪碧图可手动播放：开启「手动播放」后雪碧图不再自动切换，由地址栏右侧的上一张 / 下一张按钮逐帧控制
- 进入文件夹后，地址栏右侧有删除按钮：确认后递归删除当前文件夹，并清除对应的缩略图、雪碧图缓存与查看进度，随后自动打开同级的下一个文件夹（没有下一个时回到上级），可以连续清理
- 运行日志：记录网络、缩略图、刮削、缓存与播放操作，着色、可筛选、可关闭
- 图片查看器：缩放、平移、缩略图条、进度条（拖动时即时加载当前指向的图片，
  不必松手）、自动滚动、自动翻页、单页 / 连续画卷、长按放大镜
- 视频播放器：断点续播、倍速、拖动进度、在播放器内切换其他视频
- 按文件夹记住浏览进度、布局、并发数、排序和媒体筛选
- 下载图片与视频帧的磁盘缓存
- 全屏浏览（默认隐藏系统状态栏，可在设置中恢复）
- 界面仅提供简体中文

## 界面

浏览页顶部只保留地址栏和常用操作；查看面板把布局切换固定在顶部，其余选项按
分组折叠，图片查看器的设置面板同样支持收起，不需要长距离滚动。

应用有三个设置入口：「软件设置」管理应用偏好与缩略图缓存，「视图设置」管理
浏览布局、视频与进度，「浏览设置」管理图片查看器的显示与自动浏览。全屏时工具
栏贴近屏幕上沿：前三个操作按钮在左侧，批量选择与视图设置按钮在右侧。

## 构建与安装

仓库不包含构建产物。应用仅提供 **arm64-v8a** 的 release APK，按下方步骤构建后
安装即可；系统要求 Android 7.0（API 24）及以上，安装时需要允许安装未知来源应用。

## 构建

需要 Flutter 3.47.6、JDK 21 和 Android SDK（platform 37、build-tools 37.0.0）。

```bash
flutter pub get
./build_release.sh
```

产物为 `build/app/outputs/flutter-apk/app-arm64-v8a-play-release.apk`。
构建使用 AOT 混淆，符号表输出到 `build/symbols/`，请与应用一起保存以便解析崩溃栈。

如果 Gradle 在 `media_kit_libs_android_video` 下载 libmpv JAR 时失败，可先手动把
JAR 放到 `build/media_kit_libs_android_video/v1.1.7/` 再重新构建（`flutter clean`
会删除该目录）。

## Windows 桌面版

本目录同时提供 Windows 桌面版，与 Android 共用同一套 Dart 业务与 UI 代码，只替换平台
桥接层。技术架构、组件映射与体积/内存预算见 [`docs/Windows移植说明.md`](docs/Windows移植说明.md)；
双端开发约定（目录分工、平台判断、兼容层、构建与验证）见 [`docs/双端开发约定.md`](docs/双端开发约定.md)。

两端环境不同，**各自在对应的系统里构建**：**APK 在 WSL（Linux）**里 `./build_release.sh`；
**Windows exe 在 Windows 本机**用 Windows 版 Flutter（3.47.6）+ Visual Studio 2022 的
“使用 C++ 的桌面开发”+ Windows SDK + 7-Zip，构建：

```bat
build_release_windows.bat
```

产物在 `build\windows\x64\runner\Release\`。首次构建时 CMake 会自动下载 libmpv 与 ANGLE。

## 项目结构

```text
lib/
  main_cloud.dart                 入口
  widgets/cloud_app.dart          应用外壳（主题、本地化、Provider）
  widgets/cloud/                  云服务浏览、查看器、视频与设置界面
  services/media/                 WebDAV/115/UC 客户端、取图管线、缓存
  model/settings/modules/cloud.dart  云服务相关偏好
  l10n/app_zh.arb                 界面文案（仅简体中文）
plugins/                          Purer 的内部 Dart 包（模型、视频、工具）
scraper/                          桌面端与浏览器端缩略图刮削辅助脚本
android/app/src/main/kotlin/      Android 平台通道：解码/缩略图、文件选择、窗口
lib/services/windows/             Windows 平台层（纯 Dart + Win32 FFI + runner 窗口通道）
windows/runner/                   Windows 原生外壳（无边框全屏、窗口位置持久化）
```

## 说明

- 应用 ID 与 Kotlin 包名为 `io.github.beomyo.purer`，Dart 包名为 `purer`。
- 远端图片由 Flutter 引擎解码，远端视频帧由系统媒体栈解码；本地图片解码相关的
  原生库（TIFF/JPEG 等）在打包时已排除。

## 许可证

本项目依据仓库中的 [LICENSE](LICENSE) 文件分发。
