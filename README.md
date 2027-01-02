# SugarBarn

SugarBarn 是一款原生 macOS 文件管理器。它支持标签页、双窗格、详情列表和图标及分栏视图。可用快速访问、递归搜索和快速查看定位文件，用暂存区收集跨目录的文件，再按批次复制或移动。应用还提供本地剪贴板历史、批量重命名、目录比较与同步、内置终端，以及 SSH/SFTP 远程浏览和传输。

SugarBarn is a native macOS file manager with tabs, dual panes, and list, icon, and column views. Use Quick Access, recursive search, and Quick Look to find files, then collect files from several folders in the drop stack for batch transfers. SugarBarn also includes local clipboard history, batch renaming, directory comparison and sync, an integrated terminal, and SSH/SFTP browsing and transfers.

![SugarBarn 界面截图](docs/ScreenShot01.png)

## 快速开始 / Quick start

需要 macOS 14 或更高版本，以及带 Swift 5.10 或更高版本的 Xcode 工具链。首次构建会下载 SwiftPM 依赖。

Use macOS 14 or later and an Xcode toolchain with Swift 5.10 or later. The first build downloads the SwiftPM dependencies.

| 任务 / Task | 命令 / Command |
| --- | --- |
| 开发时构建并启动 / Build and run for development | `./script/build_and_run.sh` |
| 编译发布配置 / Compile Release executables | `swift build -c release` |
| 运行测试 / Run tests | `swift test` |

开发脚本会生成并启动本机签名的 `dist/SugarBarn.app`。只打包应用时可运行 `./script/build_and_run.sh --build`。要按 Release 配置打包，可运行 `SUGARBARN_BUILD_CONFIGURATION=release ./script/build_and_run.sh --build`。

The development script signs and launches `dist/SugarBarn.app` locally. Use `./script/build_and_run.sh --build` to package without launching. Use `SUGARBARN_BUILD_CONFIGURATION=release ./script/build_and_run.sh --build` to package a Release build.

## 文档 / Documentation

- [功能分析与功能清单 / Feature guide](docs/功能分析与功能清单.md)
- [工作区交互原型 / Workspace prototype](docs/prototype/sugarbarn.html)
- [文件图标主题包 / File icon theme packages](docs/file-icon-themes.md)
- [P0 验收记录 / P0 verification](docs/P0验收记录.md)
- [P1 验收与评审记录 / P1 verification](docs/P1验收与评审记录.md)
- [P2 验收与评审记录 / P2 verification](docs/P2验收与评审记录.md)

[MIT License](LICENSE)
