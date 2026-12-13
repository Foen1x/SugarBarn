# 文件图标主题包

在「设置 → 显示 → 文件图标主题」可以切换主题、浏览主题目录，或粘贴 GitHub Release 中某个 `.macosplorer-theme.zip` 的下载链接。插件安装在 `~/Library/Application Support/Macosplorer/FileIconThemes` 下，下载的主题可以离线使用。

## 制作主题包

ZIP 根目录放置 `manifest.json`、`LICENSE.txt`、`dark.json` 和 `light.json`，以及存放 PNG 图标的 `icons/`。参考 [Ayu 的清单](../Sources/Macosplorer/Resources/FileIconThemes/ayu/manifest.json)和[图标映射](../Sources/Macosplorer/Resources/FileIconThemes/ayu/dark.json)。

- `manifest.json` 描述格式版本（当前为 1）、固定的主题 ID、名称、作者、版本和来源。版本号由数字和点组成。第三方主题建议用 `作者.主题名` 作为 ID。
- 浅色和深色 JSON 各自提供 `file`、`folder`、`fileNames`、`fileExtensions` 和 `folderNames`，匹配项用小写，扩展名省略开头的点。两种外观共用图片时可引用同一个 PNG。
- 为每项资源附带相应的许可及署名。每张图片至多 256×256，ZIP 最大 20 MiB，解压后最大 32 MiB。

使用 `script/package_file_icon_themes.py <输出目录>` 从项目资源生成主题包和带 SHA-256 的 `catalog.json`。也可以用 `--themes` 指定另一个资源目录。该目录的 `catalog.json` 是按顺序排列的主题 ID 数组，每个 ID 对应一个子目录。

## GitHub 下载与更新

官方目录和主题包放在本仓库 `file-icon-themes` 标签对应的 Release 附件中。将新主题 ZIP 上传后更新目录，同版本号对应固定的一组资源。主题包的创建和发布独立于应用更新。打包新版本应用时，可将生成的线上目录复制到资源目录的 `download-catalog.json`，供首次打开目录时展示。

第三方作者把资源包发布为 GitHub Release 附件，用户即可通过完整的附件下载链接导入。更新时在同一仓库的最新正式 Release 提供同名附件，并提高主题清单中的版本号。应用按主题 ID 和来源识别已有安装。

现有转换脚本可以从固定版本的主题 VSIX 生成资源。常规图标转换需要 `rsvg-convert`。转换 `file-icons` 还需要 Python 的 `fonttools[woff]`。
