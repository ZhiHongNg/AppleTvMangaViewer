# Apple TV Manga Viewer

English · [简体中文](README.zh-CN.md)

Organize your comics on a Mac, then read them on Apple TV, iPhone, or iPad. Copy selected chapters for offline reading or stream pages from your Mac over the local network. The app builds as **MangaDex** and has a Chinese user interface.

![Mac library with four sample books](docs/screenshots/library.png)

## Read your first book

1. On the Mac, press **⌘O** and choose a folder of numbered images, a CBZ, ZIP, PDF, or image-based EPUB. For a series, put each chapter in its own numbered subfolder.
2. Connect both devices to the same network and allow local network access. Open **接收漫画** (Receive) on the destination device.
3. On the Mac, select **发送到设备** (Send to device), choose the receiver, and enter its four-digit code. If discovery fails, use the IPv4 address shown on the receiver.
4. Open the book. Choose continuous scrolling for long strips or smart spreads for facing pages. On Mac, use **Space** and **Shift–Space** to turn pages, **Return** to show thumbnails, and **Esc** to go back.

For an ongoing series, use **同步图库** (Sync library) to select unread, recent, or specific chapters. Review the changes before confirming. Optional two-way sync includes reading positions, completion, favorites, bookmarks, and layout preferences.

For streaming, enable **共享图库** (Share library) on the paired Mac and keep it awake. Keep original files on the Mac or in a backup. tvOS can reclaim cached books.

## Screenshots

| Reading view | Thumbnail navigation |
| --- | --- |
| ![A sample page on macOS](docs/screenshots/reading.png) | ![Smart spreads and the page picker on macOS](docs/screenshots/pager.png) |

## Build from source

Use a Mac with full Xcode and the platform SDKs you need. The project was tested with Xcode 27.3. Deployment targets are macOS 14, tvOS 17, and iOS/iPadOS 17.

```sh
git clone https://github.com/ZhiHongNg/AppleTvMangaViewer.git
cd AppleTvMangaViewer
open Manga.xcodeproj
```

Select the **Manga** scheme, choose **My Mac** or an installed simulator, and press **⌘R**. For a physical device, select the Manga target, open **Signing & Capabilities**, choose your own team, and set a unique bundle identifier.

### Command line

Run from the repository root. These unsigned Debug builds are for Mac and simulators. Run the line for your platform.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -scheme Manga -configuration Debug -sdk macosx CODE_SIGNING_ALLOWED=NO build
xcodebuild -scheme Manga -configuration Debug -sdk appletvsimulator CODE_SIGNING_ALLOWED=NO build
xcodebuild -scheme Manga -configuration Debug -sdk iphonesimulator CODE_SIGNING_ALLOWED=NO build
```

### Tests

Run on macOS with Xcode installed. The document fixtures also require Python 3.

```sh
bash Tests/run.sh        # Library, reading, layout and sync validation
bash Tests/channel.sh    # Loopback transfers, timeouts and chapter grouping
bash Tests/documents.sh  # PDF, images, CBZ and EPUB imports
```

## License

Project code is licensed under [MIT](LICENSE). Bundled Material Symbols are covered by the [Apache License 2.0](Reader/MaterialSymbols-LICENSE.txt).
