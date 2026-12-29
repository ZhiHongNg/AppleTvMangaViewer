# Apple TV Manga Viewer

English · [简体中文](README.zh-CN.md)

Organize your comics on a Mac, then read them on Apple TV, iPhone, or iPad. Copy selected chapters for offline reading or stream pages from your Mac over the local network. The app builds as **MangaDex** and has a Chinese user interface.

**[Download for macOS and get the source](https://github.com/ZhiHongNg/AppleTvMangaViewer/releases/latest)**

Requires macOS 14 or later on Apple silicon or Intel. Open the DMG and drag **MangaDex** to Applications. This build is ad hoc signed and has not been notarized by Apple. macOS may block launch. You can also build from source below.

![Two-page reading on Mac](docs/screenshots/reading.png)

## Read your first book

1. On the Mac, press **⌘O** and choose a folder of numbered images, a CBZ, ZIP, PDF, or image-based EPUB. For a series, put each chapter in its own numbered subfolder.
2. Connect both devices to the same network and allow local network access. Open **接收漫画** (Receive) on the destination device.
3. On the Mac, select **发送到设备** (Send to device), choose the receiver, and enter its four-digit code. If discovery fails, use the IPv4 address shown on the receiver.
4. Open the book. Choose continuous scrolling for long strips or smart spreads for facing pages. On Mac, press **Space** or **Enter** to go forward and hold **Shift** to go back a page. Press **↓** to show thumbnails, **↑** to hide them, or **Esc** to go back.

For an ongoing series, use **同步图库** (Sync library) to select unread, recent, or specific chapters. Review the changes before confirming. Optional two-way sync includes reading positions, completion, favorites, bookmarks, and layout preferences.

For streaming, enable **共享图库** (Share library) on the paired Mac and keep it awake. Keep original files on the Mac or in a backup. tvOS can reclaim cached books.

## Screenshots

**Library categories and reading progress**

![Library categories and reading progress](docs/screenshots/library.png)

**Chapter navigation, bookmarks and page thumbnails**

![Chapter navigation, bookmarks and page thumbnails](docs/screenshots/pager.png)

The comics shown belong to their respective owners. The app ships without comics.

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
