# Apple TV 漫画阅读器

[English](README.md) · 简体中文

在 Mac 上整理漫画，在 Apple TV、iPhone 或 iPad 上阅读。你可以把选中的章节传到设备上离线阅读，也可以通过局域网直接浏览 Mac 上的共享图库。编译后的应用名为 **MangaDex**，界面为中文。

![Mac 图库中的四本示例作品](docs/screenshots/library.png)

## 开始阅读

1. 在 Mac 上按 **⌘O**，导入按页码命名的图片文件夹、CBZ、ZIP、PDF 或图片型 EPUB。多话漫画可以按话分文件夹，再把这些文件夹放进同一个作品目录。
2. 将两台设备连接到同一局域网，允许应用访问本地网络。在接收端打开「接收漫画」。
3. 在 Mac 上点击「发送到设备」，选择接收端，输入屏幕上的四位配对码。自动发现失败时，可以手动输入接收端显示的 IPv4 地址。
4. 打开漫画。条漫适合「连续滚动」，跨页漫画可以选「智能双页」。在 Mac 上，按 **空格** 翻到下一页，按 **Shift + 空格** 回到上一页，按 **Return** 打开分页器，按 **Esc** 返回。

追更时，使用「同步图库」选择未读章节、最近章节或手动指定章节。确认前可以预览变更。开启双向同步后，阅读位置、已读状态、收藏、书签和排版设置也会同步。

想在 Apple TV 上在线阅读，可以在配对过的 Mac 上开启「共享图库」，并让 Mac 保持唤醒。tvOS 可能清理缓存中的漫画，请保留原始文件或备份。

## 界面截图

| 阅读界面 | 缩略图导航 |
| --- | --- |
| ![macOS 示例页面](docs/screenshots/reading.png) | ![macOS 智能双页与分页器](docs/screenshots/pager.png) |

## 编译方法

在 Mac 上安装完整版 Xcode 和对应平台的 SDK。项目已使用 Xcode 27.3 验证。最低系统版本为 macOS 14、tvOS 17 和 iOS/iPadOS 17。

```sh
git clone https://github.com/ZhiHongNg/AppleTvMangaViewer.git
cd AppleTvMangaViewer
open Manga.xcodeproj
```

在 Xcode 中选择 **Manga** 方案，运行目标选 **My Mac** 或已安装的模拟器，按 **⌘R** 编译并运行。部署到真机时，在 Manga 目标的 **Signing & Capabilities** 中选择自己的开发团队，并设置唯一的 Bundle Identifier。

### 命令行编译

在仓库根目录执行。以下命令生成未签名的 Debug 构建，按需要选择 Mac 或对应模拟器的命令。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -scheme Manga -configuration Debug -sdk macosx CODE_SIGNING_ALLOWED=NO build
xcodebuild -scheme Manga -configuration Debug -sdk appletvsimulator CODE_SIGNING_ALLOWED=NO build
xcodebuild -scheme Manga -configuration Debug -sdk iphonesimulator CODE_SIGNING_ALLOWED=NO build
```

### 测试

在安装了 Xcode 的 Mac 上运行。文档导入测试还需要 Python 3 生成测试文件。

```sh
bash Tests/run.sh        # 图库、阅读、排版及同步校验
bash Tests/channel.sh    # 本机网络传输、超时及章节归类
bash Tests/documents.sh  # PDF、图片、CBZ 和 EPUB 导入
```

## 许可证

项目代码采用 [MIT 许可证](LICENSE)。随附的 Material Symbols 图标采用 [Apache 2.0 许可证](Reader/MaterialSymbols-LICENSE.txt)。
