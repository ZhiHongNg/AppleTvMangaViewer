import ImageIO
import UniformTypeIdentifiers
import SwiftUI

@main
struct Manga: App {
    var body: some Scene {
        WindowGroup {
            Reader()
            #if os(macOS)
                .frame(minWidth: 380, minHeight: 320)
            #endif
        }
        #if os(macOS)
        .defaultSize(width: 940, height: 900)
        #endif
    }
}

private struct Symbol: View {
    let asset: String
    let title: String
    init(_ asset: String, _ title: String) { self.asset = asset; self.title = title }
    var body: some View {
        #if os(macOS)
        let size: CGFloat = 21
        #else
        let size: CGFloat = 40
        #endif
        Image(asset).renderingMode(.template).resizable().scaledToFit()
            .frame(width:size,height:size).accessibilityLabel(title).help(title)
    }
}

private struct Spread: Equatable {
    let start: Int
    let end: Int
    let size: Int
    init(index: Int, count: Int, size: Int) {
        self.size = max(1,size)
        start = index / self.size * self.size
        end = min(count,start + self.size)
    }
    func move(_ delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return max(0,min((count-1)/size*size,start + delta*size))
    }
    var label: String { end > start+1 ? "\(start+1)–\(end)" : "\(start+1)" }
}

// Replace a spread only once every page has finished decoding.
private struct PageSpread: View {
    let pages: [Page]
    let spread: Spread
    @State private var frames: [(page: Page, image: CGImage?)] = []
    @State private var cache = PageCache()

    var body: some View {
        GeometryReader { box in
            let ratio = frames.reduce(CGFloat.zero) { $0 + $1.page.ratio }
            let height = min(box.size.height,box.size.width / max(0.001,ratio))
            ZStack {
                if frames.isEmpty { ProgressView() }
                HStack(spacing:0) {
                    ForEach(frames.indices.reversed(),id: \.self) { i in
                        Group {
                            if let image = frames[i].image {
                                Image(decorative:image,scale:1).resizable().scaledToFit()
                            } else {
                                Text("无法读取 " + frames[i].page.id.lastPathComponent)
                            }
                        }.frame(width:height * frames[i].page.ratio,height:height)
                    }
                }.environment(\.layoutDirection,.leftToRight)
            }.frame(width:box.size.width,height:box.size.height)
        }
        .transaction { $0.animation = nil }
        .task(id:spread) {
            var result: [(Page,CGImage?)] = []
            for i in spread.start..<spread.end {
                let image = await cache.load(pages[i])
                guard !Task.isCancelled else { return }
                result.append((pages[i],image))
            }
            frames = result
            for i in Array(spread.end..<min(spread.end+spread.size,pages.count)) + [spread.start-1] where pages.indices.contains(i) {
                guard !Task.isCancelled else { return }
                _ = await cache.load(pages[i])
            }
        }
    }
}

private actor PageCache {
    private let images = NSCache<NSURL,CGImage>()
    init() {
        images.countLimit = 9
        images.totalCostLimit = 96 * 1024 * 1024
    }
    func load(_ page: Page) -> CGImage? {
        if let image = images.object(forKey:page.id as NSURL) { return image }
        guard !Task.isCancelled, let image = page.decode() else { return nil }
        images.setObject(image,forKey:page.id as NSURL,cost:image.bytesPerRow * image.height)
        return image
    }
}

struct Picture: View {
    let page: Page
    var small = false
    @State private var bitmap: CGImage?
    @State private var failed = false
    var body: some View {
        ZStack {
            if let bitmap {
                Image(decorative: bitmap, scale: 1).resizable().scaledToFit()
            } else if failed { Image(systemName: "photo") }
            else { ProgressView() }
        }.task(id: page.id) {
            bitmap = nil
            failed = false
            let result = await Task.detached { [page, small] in page.decode(limit: small ? 400 : nil) }.value
            guard !Task.isCancelled else { return }
            bitmap = result
            failed = result == nil
        }.onDisappear { bitmap = nil }
    }
}

let fm = FileManager.default
#if os(macOS)
let library = URL.applicationSupportDirectory.appending(path: "MangaReader/Books")
#else
let library = URL.cachesDirectory.appending(path: "Books")
#endif

func stage() throws -> URL {
    let url = library.appendingPathComponent("." + UUID().uuidString)
    try fm.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct Episode {
    let number: Int
    let suffix: String
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?i)^(?:(?:chapter|chap|ch|episode|ep|第)[\s._-]*)?([0-9]{1,5})(?:\s*[话話章回])?((?:[\s_：:（(\-].*|\.[0-9]+.*)?)$"#)

    init?(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespaces).applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let name = text as NSString
        guard let match = Self.pattern.firstMatch(in: text, range: NSRange(location: 0,length: name.length)),
              let value = Int(name.substring(with: match.range(at: 1))) else { return nil }
        number = value
        suffix = name.substring(with: match.range(at: 2))
    }

    var title: String {
        if suffix.hasPrefix(".") {
            let fraction = suffix.dropFirst().prefix(while: { $0.isNumber })
            return "第\(number).\(fraction)话" + suffix.dropFirst(fraction.count + 1)
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.numberStyle = .spellOut
        let numeral = formatter.string(from: NSNumber(value: number)) ?? String(number)
        return "第" + numeral + "话" + suffix
    }

    static func ordered(_ a: URL, _ b: URL) -> Bool {
        let left = a.lastPathComponent, right = b.lastPathComponent
        switch (Episode(left), Episode(right)) {
        case let (x?, y?) where x.number != y.number: return x.number < y.number
        case (_?, nil): return true
        case (nil, _?): return false
        default: return left.localizedStandardCompare(right) == .orderedAscending
        }
    }
}

struct MangaInfo: Codable {
    var title: String
    var author = ""
    var translation = ""

    static func file(_ folder: URL) -> URL {
        folder.appendingPathComponent(".manga-info.json")
    }

    static func read(_ folder: URL) -> MangaInfo? {
        guard let data = try? Data(contentsOf:file(folder)) else { return nil }
        return try? JSONDecoder().decode(Self.self,from:data)
    }

    func save(_ folder: URL) throws {
        let clean = MangaInfo(title:title.trimmingCharacters(in:.whitespacesAndNewlines),
                              author:author.trimmingCharacters(in:.whitespacesAndNewlines),
                              translation:translation.trimmingCharacters(in:.whitespacesAndNewlines))
        guard !clean.title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        try JSONEncoder().encode(clean).write(to:Self.file(folder),options:.atomic)
    }
}

#if os(macOS)
private struct InfoDrawer: View {
    let folder: URL
    let dismiss: (Bool) -> Void
    @State private var draft: MangaInfo
    @State private var error = ""
    @FocusState private var active: Bool

    init(folder: URL, dismiss: @escaping (Bool) -> Void) {
        self.folder = folder
        self.dismiss = dismiss
        _draft = State(initialValue:MangaInfo.read(folder) ?? MangaInfo(title:bookTitle(folder)))
    }

    private func field(_ label: String, _ value: Binding<String>) -> some View {
        VStack(alignment:.leading,spacing:7) {
            Text(label).font(.headline)
            TextField(label,text:value).labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            Text("编辑漫画信息").font(.title2.bold())
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    field("漫画名称",$draft.title).focused($active)
                    field("作者",$draft.author)
                    field("漫画译名",$draft.translation)
                    Text("仅更新本机图库中的显示信息，保留原文件夹名称。").font(.callout).foregroundStyle(.secondary)
                    if !error.isEmpty { Text(error).foregroundStyle(.red) }
                }.padding(3)
            }
            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss(false) }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try draft.save(folder); dismiss(true) }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
                    .disabled(draft.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }.controlSize(.large)
        }.padding(22).frame(maxWidth:360,maxHeight:.infinity)
            .background(.regularMaterial).shadow(radius:16)
            .onAppear { active = true }
    }
}
#endif

func bookTitle(_ folder: URL) -> String {
    if let info = MangaInfo.read(folder) { return info.title }
    let raw = folder.lastPathComponent
    return isSeries(folder) ? raw : Episode(raw)?.title ?? raw
}

func folders(_ root: URL) -> [URL] {
    let keys: Set<URLResourceKey> = [.isDirectoryKey,.isSymbolicLinkKey]
    let items = (try? fm.contentsOfDirectory(at: root,includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
    return items.filter {
        let info = try? $0.resourceValues(forKeys: keys)
        return info?.isDirectory == true && info?.isSymbolicLink == false
    }.sorted(by: Episode.ordered)
}
func markSeries(_ folder: URL) throws { try Data().write(to: folder.appendingPathComponent(".series")) }
func isSeries(_ folder: URL) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(".series").path) }
func contents(_ folder: URL) throws -> [Page] {
    try (isSeries(folder) ? folders(folder) : [folder]).flatMap { try Page.chapter($0) }
}
func finish(_ staging: URL, _ name: String, in parent: URL = library) throws -> URL {
    guard validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
    var number = 1
    while true {
        let title = number == 1 ? name : "\(name) (\(number))"
        let url = parent.appendingPathComponent(title,isDirectory:true)
        if !fm.fileExists(atPath: url.path) {
            try fm.moveItem(at: staging,to: url)
            return url
        }
        number += 1
    }
}

func coverFile(_ folder: URL) -> URL {
    folder.appendingPathComponent(".cover")
}

func saveCover(_ bytes: Data, for folder: URL) throws {
    guard bytes.count <= 32 * 1024 * 1024,
          let source = CGImageSourceCreateWithData(bytes as CFData,nil),
          CGImageSourceCreateThumbnailAtIndex(source,0,[
              kCGImageSourceCreateThumbnailFromImageAlways:true,
              kCGImageSourceThumbnailMaxPixelSize:400
          ] as CFDictionary) != nil else { throw CocoaError(.fileReadCorruptFile) }
    try bytes.write(to:coverFile(folder),options:.atomic)
}

#if os(macOS)
extension NSItemProvider {
    func coverData(_ type: UTType) async -> Data? {
        guard hasItemConformingToTypeIdentifier(type.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            loadDataRepresentation(forTypeIdentifier:type.identifier) { data,_ in
                continuation.resume(returning:data)
            }
        }
    }

    func droppedURL() async -> URL? {
        for type in [UTType.fileURL,.url,.plainText] {
            guard let data = await coverData(type) else { continue }
            if let url = URL(dataRepresentation:data,relativeTo:nil),url.scheme != nil { return url }
            if let text = String(data:data,encoding:.utf8),
               let url = URL(string:text.trimmingCharacters(in:.whitespacesAndNewlines)),url.scheme != nil { return url }
        }
        return nil
    }
}

func downloadCover(_ url: URL, for folder: URL) async throws {
    guard ["http","https"].contains(url.scheme?.lowercased() ?? "") else { throw URLError(.unsupportedURL) }
    let request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:15)
    let (file,response) = try await URLSession.shared.download(for:request)
    guard let http = response as? HTTPURLResponse,(200..<300).contains(http.statusCode),
          (try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0) <= 32*1024*1024 else {
        throw URLError(.badServerResponse)
    }
    try saveCover(Data(contentsOf:file),for:folder)
}
#endif

private struct CoverActiveKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var coverActive: Bool {
        get { self[CoverActiveKey.self] }
        set { self[CoverActiveKey.self] = newValue }
    }
}

private struct LibraryButtonStyle: ButtonStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(LibraryHighlight(compact: compact, pressed: configuration.isPressed))
    }
}

private struct LibraryHighlight: ViewModifier {
    let compact: Bool
    let pressed: Bool
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        let active = hovered || focused || pressed
        let outline = RoundedRectangle(cornerRadius: compact ? 10 : 14, style: .continuous)
        #if os(tvOS)
        let zoom: CGFloat = compact ? 1.025 : 1.09
        #else
        let zoom: CGFloat = compact ? 1.015 : 1.025
        #endif
        #if os(tvOS)
        let accent = Color.white
        #else
        let accent = Color.orange
        #endif
        content
            .environment(\.coverActive,active)
            .foregroundStyle(active && compact ? Color.black : Color.white)
            .background(active && compact ? accent : Color.clear, in: outline)
            .contentShape(outline)
            #if os(tvOS)
             .shadow(color:.black.opacity(active ? 0.45 : 0),radius:12,y:5)
            .offset(y:active && !compact && !reduceMotion ? -5 : 0)
            .onChange(of:focused) { _,value in
                if value { LibraryClicks.shared.play() }
            }
            #endif
            .scaleEffect(reduceMotion ? 1 : (pressed ? 0.98 : (active ? zoom : 1)))
            .animation(reduceMotion ? nil : .spring(response:0.27,dampingFraction:0.84), value: active)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: pressed)
            #if os(macOS)
            .onHover { hovered = $0 }
            .onDisappear { hovered = false }
            #endif
    }
}

#if os(macOS)
private struct PairingDigits: View {
    @Binding var code: String
    let autoFocus: Bool
    @FocusState private var focused: Bool

    var body: some View {
        let digits = Array(code)
        ZStack {
            TextField("4 位配对码",text:$code)
                .textFieldStyle(.plain).focused($focused)
                .opacity(0.01).accessibilityLabel("电视上的四位配对码")
                .onChange(of:code) { _,value in
                    let clean = String(value.filter { $0.isASCII && $0.isNumber }.prefix(4))
                    if clean != value { code = clean }
                }
            HStack(spacing:14) {
                ForEach(0..<4,id:\.self) { i in
                    let active = focused && i == digits.count
                    Text(i < digits.count ? String(digits[i]) : "")
                        .font(.system(size:42,weight:.medium,design:.rounded).monospacedDigit())
                        .frame(maxWidth:.infinity,maxHeight:.infinity)
                        .background(Color(white:0.115),in:RoundedRectangle(cornerRadius:16))
                        .overlay {
                            RoundedRectangle(cornerRadius:16)
                                .strokeBorder(active ? Color.orange : .white.opacity(0.16),lineWidth:active ? 2 : 1)
                            if active { Capsule().fill(.orange).frame(width:2,height:34) }
                        }
                }
            }.contentShape(Rectangle()).onTapGesture { focused = true }.accessibilityHidden(true)
        }.frame(maxWidth:370).frame(height:88)
        .onAppear { if autoFocus { focused = true } }
    }
}

private struct SendPanel: View {
    @ObservedObject var transfer: Transfer
    let syncing: Bool
    let books: [URL]
    @Binding var selected: URL?
    let close: () -> Void

    private var ready: Bool {
        (transfer.manual ? !transfer.address.isEmpty : transfer.devices.contains(transfer.selectedDevice))
        && (transfer.paired || transfer.code.count == 4)
    }
    private var hasTarget: Bool { transfer.manual || !transfer.devices.isEmpty }

    private func send() {
        guard ready && !transfer.busy else { return }
        if syncing { transfer.sendBatch(books,sync:true) } else if let selected { transfer.send(selected) }
    }
    private func selector(_ label:String,icon:String,choices:[String],pick:@escaping (Int)->Void) -> some View {
        Menu {
            ForEach(choices.indices,id:\.self) { i in Button(choices[i]) { pick(i) } }
        } label: {
            HStack(spacing:14) {
                Image(systemName:icon).foregroundStyle(.orange)
                Text(label).lineLimit(1)
                Spacer()
                Image(systemName:"chevron.up.chevron.down").font(.body).foregroundStyle(.secondary)
            }.font(.system(size:18,weight:.medium)).padding(.horizontal,20).frame(height:60)
                .background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:15))
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize(horizontal:false,vertical:true)
    }
    @ViewBuilder private var setup: some View {
        if !syncing, let selectedBook = selected {
            selector(bookTitle(selectedBook),icon:"books.vertical",choices:books.map(bookTitle)) { selected = books[$0] }
        }
        if transfer.manual {
            TextField("电视 IP 地址",text:$transfer.address)
                .font(.title2).textFieldStyle(.plain).padding(18)
                .background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:15))
        } else if transfer.devices.isEmpty {
            VStack(spacing:16) {
                ProgressView()
                Text("正在查找 Apple TV…").font(.title2)
                Text("在电视上打开「接收漫画」或「设备信息」").foregroundStyle(.secondary)
            }.padding(.vertical,14)
        } else {
            selector(transfer.selectedDevice,icon:"appletv",choices:transfer.devices) { i in
                if transfer.devices.indices.contains(i) { transfer.selectedDevice = transfer.devices[i] }
            }
        }
        if transfer.paired {
            HStack {
                Label("已配对",systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                Spacer()
                Button("重新配对") { transfer.forget() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
        } else if hasTarget && (!transfer.manual || !transfer.address.isEmpty) {
            VStack(spacing:16) {
                Text("输入电视上的 4 位配对码").font(.system(size:17)).foregroundStyle(.secondary)
                PairingDigits(code:$transfer.code,autoFocus:!transfer.manual)
            }.padding(.vertical,6)
        }
        if !transfer.status.isEmpty {
            Text(transfer.status).foregroundStyle(.orange).multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
        }
        if hasTarget {
            Button(action:send) {
                Text(syncing ? "开始同步" : "发送漫画").font(.system(size:19,weight:.semibold))
                    .foregroundStyle(.black).frame(maxWidth:.infinity).frame(height:56)
                    .background(Color.orange.opacity(ready ? 1 : 0.46),in:RoundedRectangle(cornerRadius:15))
            }.buttonStyle(.plain).keyboardShortcut(.defaultAction).disabled(!ready)
        }
        Button(transfer.manual ? "自动发现设备" : "手动输入 IP") {
            transfer.manual.toggle()
            transfer.code = ""
            transfer.status = ""
        }.buttonStyle(.plain).foregroundStyle(.secondary)
    }

    var body: some View {
        GeometryReader { box in
            ScrollView {
                VStack(spacing:26) {
                    Image(systemName:transfer.completed ? "checkmark.circle" : "tv.and.hifispeaker.fill")
                        .font(.system(size:54,weight:.medium)).foregroundStyle(.orange)
                    VStack(spacing:10) {
                        Text(transfer.completed ? (syncing ? "同步完成" : "发送完成") : (syncing ? "同步到 Apple TV" : "发送到 Apple TV"))
                            .font(.system(size:38,weight:.bold)).lineLimit(1).minimumScaleFactor(0.65)
                        if syncing && !transfer.completed { Text("\(books.count) 部漫画").foregroundStyle(.secondary) }
                    }
                    if transfer.busy || transfer.completed {
                        if transfer.busy {
                            if let progress = transfer.progress { ProgressView(value:progress).tint(.orange) }
                            else { ProgressView() }
                        }
                        Text(transfer.status).font(.title3).multilineTextAlignment(.center)
                        Button(transfer.busy ? "取消传输" : "返回图库",action:close).controlSize(.large).keyboardShortcut(.cancelAction)
                    } else {
                        setup
                    }
                }.font(.system(size:16)).frame(maxWidth:460).padding(.horizontal,28).padding(.vertical,42)
                    .frame(maxWidth:.infinity,minHeight:max(0,box.size.height-60))
            }.safeAreaInset(edge:.top) {
                HStack {
                    if !transfer.busy && !transfer.completed {
                        Button(action:close) { Label("图库",systemImage:"chevron.left") }
                            .buttonStyle(.plain).font(.system(size:16,weight:.medium)).keyboardShortcut(.cancelAction)
                    }
                    Spacer()
                }.padding(.horizontal,26).frame(height:60)
            }
        }
        .onAppear { transfer.discover() }
        .onChange(of:transfer.selectedDevice) { _,_ in transfer.code = "" }
        .onSubmit { send() }
    }
}
#endif

struct Reader: View {
    @State private var books = [URL]()
    @State private var current: URL?
    @StateObject private var transfer = Transfer()
    @Environment(\.scenePhase) private var scenePhase
    @State private var editing: URL?
    @State private var renaming: URL?
    #if os(tvOS)
    let tileWidth: CGFloat = 295
    let chapterWidth: CGFloat = 260
    #else
    let tileWidth: CGFloat = 180
    let chapterWidth: CGFloat = 124
    #endif
    @State private var confirmUnpair = false
    @State private var showingInfo = false
    @State private var sharing = false
    @State private var syncing = false
    @State private var selected: URL?
    @State private var message = ""
    @AppStorage("chapterListMode") private var listMode = false
    private var listing: Bool { parent != nil && listMode }
    @State private var parent: URL?
    @State private var naming = false
    @State private var name = ""
    @State private var version = 0
    #if os(tvOS)
    @State private var draft = MangaInfo(title:"")
    @State private var editError = ""

    private func editTV(_ folder: URL) {
        draft = MangaInfo.read(folder) ?? MangaInfo(title:bookTitle(folder))
        editError = ""
        editing = folder
    }

    private func deleteTV(_ url: URL) {
        do {
            guard books.contains(url) else { return }
            let title = bookTitle(url)
            guard folders(parent ?? library).contains(url) else { return }
            try fm.removeItem(at:url)
            UserDefaults.standard.removeObject(forKey:url.path)
            message = "已从电视图库移除 · " + title
            refresh()
        } catch { message = error.localizedDescription }
    }

    @ViewBuilder private func tvActions(_ url: URL) -> some View {
        Button("编辑漫画信息") { editTV(parent ?? url) }
        if parent != nil {
            Button("重命名章节") { editTV(url) }
            Button("移出到图库") {
                do {
                    _ = try finish(url,url.lastPathComponent,in:library)
                    refresh()
                    message = "章节已移到图库"
                } catch { message = error.localizedDescription }
            }
        }
        if fm.fileExists(atPath:coverFile(url).path) {
            Button("恢复默认封面") {
                do {
                    try fm.removeItem(at:coverFile(url))
                    refresh()
                    message = "已恢复默认封面"
                } catch { message = error.localizedDescription }
            }
        }
        Button(role:.destructive) { pendingDelete = url } label: {
            Label("删除…",systemImage:"trash")
        }
    }

    private var tvEditor: some View {
        let chapter = parent != nil && editing != parent
        return VStack(spacing:28) {
            Text(chapter ? "重命名章节" : "编辑漫画信息").font(.title.bold())
            TextField(chapter ? "章节名称" : "漫画名称",text:$draft.title)
            if !chapter {
                TextField("作者",text:$draft.author)
                TextField("漫画译名",text:$draft.translation)
            }
            Text("仅修改电视图库，重新同步时可能被 Mac 端信息覆盖。").font(.caption)
            if !editError.isEmpty { Text(editError).foregroundStyle(.red) }
            HStack(spacing:40) {
                Button("取消") { editing = nil }
                Button("保存") {
                    guard let editing else { return }
                    do {
                        try draft.save(editing)
                        self.editing = nil
                        message = "已保存"
                        refresh()
                    } catch { editError = error.localizedDescription }
                }.disabled(draft.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.frame(maxWidth:940).onExitCommand { editing = nil }
    }
    #endif
    @State private var pendingDelete: URL?
    @State private var highlighted: URL?
    func refresh() {
        let root = parent ?? library
        let order = UserDefaults.standard.stringArray(forKey: root.path) ?? []
        let list = folders(root)
        books = list.sorted {
            (order.firstIndex(of: $0.lastPathComponent) ?? Int.max) < (order.firstIndex(of: $1.lastPathComponent) ?? Int.max)
        }
        if selected.map(books.contains) != true { selected = books.first }
        version += 1
    }
    func navigate(_ url: URL?) {
        parent = url
        message = ""
        refresh()
    }
    #if os(macOS)
    func create() {
        do {
            if let renaming {
                let title = name.trimmingCharacters(in:.whitespacesAndNewlines)
                guard validName(title) else { throw CocoaError(.fileWriteInvalidFileName) }
                let new = renaming.deletingLastPathComponent().appendingPathComponent(title,isDirectory:true)
                if title != renaming.lastPathComponent {
                    try fm.moveItem(at:renaming,to:new)
                    if let order = UserDefaults.standard.stringArray(forKey:renaming.path) {
                        UserDefaults.standard.set(order,forKey:new.path)
                        UserDefaults.standard.removeObject(forKey:renaming.path)
                    }
                    books = books.map { $0 == renaming ? new : $0 }
                    UserDefaults.standard.set(books.map(\.lastPathComponent),forKey:(parent ?? library).path)
                    refresh()
                }
                return
            }
            let temp = try stage()
            defer { try? fm.removeItem(at: temp) }
            try markSeries(temp)
            _ = try finish(temp,name.trimmingCharacters(in: .whitespaces))
            refresh()
        } catch { message = error.localizedDescription }
    }
    func removeBook(_ url: URL) {
        do {
            guard books.contains(url) else { return }
            guard folders(parent ?? library).contains(url) else { return }
            try fm.trashItem(at:url,resultingItemURL:nil)
            UserDefaults.standard.removeObject(forKey:url.path)
            message = "已移到废纸篓 · " + bookTitle(url)
            refresh()
        } catch { message = error.localizedDescription }
    }
    func receiveDrop(_ providers: [NSItemProvider], on target: URL) -> Bool {
        guard let first = providers.first else { return false }
        Task {
            do {
                if providers.count == 1, let bytes = await first.coverData(.image),
                   (try? saveCover(bytes,for:target)) != nil {
                    message = "封面已更新 · " + bookTitle(target)
                    refresh()
                    return
                }
                var urls = [URL]()
                for provider in providers {
                    guard let item = await provider.droppedURL() else { throw URLError(.badURL) }
                    urls.append(item)
                }
                if urls.allSatisfy({ $0.isFileURL }) { _ = drop(urls,onto:target); return }
                guard urls.count == 1 else { throw URLError(.badURL) }
                message = "正在读取网页封面…"
                try await downloadCover(urls[0],for:target)
                message = "封面已更新 · " + bookTitle(target)
                refresh()
            } catch { message = "无法设置封面 · " + error.localizedDescription }
        }
        return true
    }
    func drop(_ urls: [URL], onto target: URL?) -> Bool {
        if urls.count == 1, let image = urls.first, image.pathExtension.lowercased() != "epub",
           (try? image.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true {
            guard let target else { message = "请把图片拖到指定漫画或章节上"; return true }
            Task {
                do {
                    try await Task.detached { try saveCover(Data(contentsOf:image),for:target) }.value
                    message = "封面已更新 · " + bookTitle(target)
                    refresh()
                } catch { message = "无法设置封面 · " + error.localizedDescription }
            }
            return true
        }
        for source in urls {
            let local = books.first { $0.path == source.path }
            let destination = target.flatMap { isSeries($0) ? $0 : nil }
            if let local, let target, local != target, destination == nil || isSeries(local) {
                let position = books.firstIndex(of: target) ?? 0
                books.removeAll { $0 == local }
                books.insert(local,at: position)
                UserDefaults.standard.set(books.map(\.lastPathComponent),forKey: (parent ?? library).path)
            } else if let local, let destination, !isSeries(local) {
                move(local,to:destination)
            } else if local == nil {
                add(source,to:destination ?? parent ?? library)
            }
        }
        return !urls.isEmpty
    }
    func move(_ source: URL,to destination: URL) {
        do {
            _ = try finish(source,source.lastPathComponent,in:destination)
            refresh()
        } catch { message = error.localizedDescription }
    }
    func add(_ folder: URL,to root: URL) {
        message = "正在导入…"
        Task {
            do {
                let destination = try await Task.detached {
                    if let imported = try importEPUBs(folder,into:root) { return imported }
                    let direct = try Page.chapter(folder)
                    let children = root == library ? folders(folder) : []
                    let series = !children.isEmpty && (direct.isEmpty || children.contains { Episode($0.lastPathComponent) != nil })
                    let staging = try stage()
                    defer { try? fm.removeItem(at: staging) }
                    if series { try markSeries(staging) }
                    var count = 0
                    for chapter in series ? children : [folder] {
                        let pages = try series ? Page.chapter(chapter) : direct
                        if pages.isEmpty { continue }
                        let out = series ? staging.appendingPathComponent(chapter.lastPathComponent) : staging
                        if series { try fm.createDirectory(at:out,withIntermediateDirectories:false) }
                        for page in pages {
                            try fm.copyItem(at: page.id, to: out.appendingPathComponent(page.id.lastPathComponent))
                            count += 1
                        }
                    }
                    guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
                    return try finish(staging,folder.lastPathComponent,in:root)
                }.value
                refresh()
                message = "已导入 " + bookTitle(destination) + (isSeries(destination) ? " · \(folders(destination).count) 话" : "")
            } catch { message = error.localizedDescription }
        }
    }
    #endif
    var body: some View {
        Group {
            if sharing {
                #if os(macOS)
                SendPanel(transfer:transfer,syncing:syncing,books:books,selected:$selected) {
                    transfer.stop()
                    sharing = false
                }.onDisappear { transfer.stop() }
                #else
                VStack(spacing: 22) {
                    Text(showingInfo ? "设备信息" : "接收漫画").font(.largeTitle.bold())
                    Text(transfer.selectedDevice).font(.headline)
                    Text("IP  " + transfer.address).font(.body.monospaced())
                    Text("首次配对码").foregroundStyle(.secondary)
                    Text(transfer.code).font(.largeTitle.monospaced().bold()).foregroundStyle(.orange)
                    Text("已配对的 Mac 可直接发送。请保持此页打开，退出后配对码失效。").font(.caption)

                    Text(transfer.status)
                    HStack(spacing:32) {
                        Button(transfer.busy ? "取消传输" : "返回图库") { transfer.stop(); sharing = false }
                        #if os(tvOS)
                        if !transfer.trusted.isEmpty {
                            Button("清除配对（\(transfer.trusted.count)）") { confirmUnpair = true }
                                .disabled(transfer.busy)
                                .alert("清除所有已配对的 Mac？",isPresented:$confirmUnpair) {
                                    Button("取消",role:.cancel) {}
                                    Button("清除配对",role:.destructive) { transfer.forget() }
                                } message: { Text("下次发送时需要重新输入 4 位配对码。已接收的漫画将保留。") }
                        }
                        #endif
                    }
                }.padding(36).frame(maxWidth: 1100)
                #if os(tvOS)
                .onAppear { transfer.start() }
                .onChange(of: scenePhase) { _,phase in
                    if phase == .background { transfer.stop(); sharing = false }
                }
                .onExitCommand { sharing = false }
                .onChange(of: transfer.received) { _,url in
                    if url != nil {
                        message = transfer.status
                        transfer.received = nil
                        sharing = false
                        refresh()
                    }
                }
                #endif
                .onDisappear { transfer.stop() }
                #endif
            } else if let current {
                Book(folder: current) { self.current = nil }.id(current)
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        if parent != nil {
                            Button { navigate(nil) } label: { Symbol("arrow_back","返回图库") }
                            Button { listMode.toggle() } label: {
                                Symbol(listMode ? "grid_view" : "view_list",listMode ? "切换到图片模式" : "切换到列表模式")
                            }
                        }
                        Text(parent.map(bookTitle) ?? "漫画图库").font(.title.bold()).lineLimit(1)
                        Spacer()
                        #if os(macOS)
                        if parent == nil { Button { renaming = nil; name = ""; naming = true } label: { Symbol("create_new_folder","新建漫画") } }
                        if parent == nil {
                            Button { transfer.status = ""; syncing = true; sharing = true } label: {
                                Label("同步图库到 Apple TV",systemImage:"arrow.triangle.2.circlepath")
                            }.disabled(books.isEmpty).help("同步图库到 Apple TV")
                        }
                        Button { transfer.status = ""; syncing = false; sharing = true } label: { Symbol("cast","发送到电视") }.disabled(books.isEmpty)
                        Button {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true
                            p.canChooseFiles = true
                            p.allowedContentTypes = [.folder, UTType(filenameExtension:"epub") ?? .data]
                            p.allowsMultipleSelection = true
                            if p.runModal() == .OK { for url in p.urls { add(url,to:parent ?? library) } }
                        } label: { Symbol("folder_open","导入文件夹或 EPUB") }.keyboardShortcut("o")
                        #else
                        Button { showingInfo = false; sharing = true } label: { Symbol("download","接收漫画") }
                        Button { showingInfo = true; sharing = true } label: {
                            Image(systemName:"info.circle").font(.title3).accessibilityLabel("设备信息")
                        }
                        #endif
                    }
                    #if os(tvOS)
                    .focusSection()
                    #endif
                    #if os(macOS)
                    Text(message.isEmpty ? "拖入文件夹或 EPUB · 拖图片到卡片换封面 · 右键管理" : message).foregroundStyle(.secondary)
                    #else
                    Text(message.isEmpty ? "长按确定键管理漫画或章节" : message).font(.caption)
                    #endif
                    if books.isEmpty {
                        #if os(macOS)
                        Text("拖入文件夹或 EPUB 开始阅读").foregroundStyle(.secondary)
                        #else
                        Text("选择右上角的接收按钮，从 Mac 导入漫画").foregroundStyle(.secondary)
                        #endif
                    }
                    ScrollView {
                        LazyVGrid(columns: listing ? [GridItem(.adaptive(minimum: chapterWidth), spacing: 10)] : [GridItem(.adaptive(minimum: tileWidth), spacing: 40)], spacing: listing ? 8 : 40) {
                            ForEach(books,id: \.self) { url in
                                Button {
                                    if isSeries(url) {
                                        #if os(tvOS)
                                        LibraryClicks.shared.play(entering:true)
                                        #endif
                                        navigate(url)
                                    } else { current = url }
                                } label: {
                                    if listing {
                                        Text(bookTitle(url)).font(.headline)
                                            .lineLimit(1).minimumScaleFactor(0.85)
                                            .frame(maxWidth: .infinity).padding(.horizontal, 8).padding(.vertical, 12)
                                            .background(.white.opacity(0.08),in:RoundedRectangle(cornerRadius:10))
                                            .contentShape(Rectangle())
                                    } else { Cover(folder: url).id(url.path + "#\(version)") }
                                }
                                .buttonStyle(LibraryButtonStyle(compact: listing))
                                #if os(macOS)
                                .focusEffectDisabled()
                                .draggable(url)
                                .overlay {
                                    if highlighted == url {
                                        RoundedRectangle(cornerRadius:12).fill(Color.accentColor.opacity(0.22)).allowsHitTesting(false)
                                    }
                                }
                                .onDrop(of:[UTType.fileURL,.image,.url,.plainText],isTargeted:Binding(
                                    get:{ highlighted == url },
                                    set:{ active in
                                        if active { highlighted = url } else if highlighted == url { highlighted = nil }
                                    }
                                )) { providers in receiveDrop(providers,on:url) }
                                .contextMenu {
                                    Button {
                                        let title = bookTitle(parent ?? url)
                                        NSPasteboard.general.clearContents()
                                        message = NSPasteboard.general.setString(title,forType:.string) ? "已复制漫画名称 · " + title : "复制失败"
                                    } label: { Label("复制漫画名称",systemImage:"doc.on.doc") }
                                    Button { editing = parent ?? url } label: { Label("编辑漫画信息",systemImage:"pencil") }
                                    Divider()
                                    Button("发送到 Apple TV") { selected = url; transfer.status = ""; syncing = false; sharing = true }
                                    if fm.fileExists(atPath:coverFile(url).path) {
                                        Button("恢复默认封面") {
                                            do {
                                                try fm.trashItem(at:coverFile(url),resultingItemURL:nil)
                                                refresh()
                                                message = "已恢复默认封面"
                                            } catch { message = error.localizedDescription }
                                        }
                                    }
                                    if parent != nil { Button("重命名") { renaming = url; name = url.lastPathComponent; naming = true } }
                                    if parent != nil { Button("移出到图库") { move(url,to: library) } }
                                    Divider()
                                    Button(role:.destructive) { pendingDelete = url } label: {
                                        Label("删除…",systemImage:"trash")
                                    }
                                }
                                #else
                                .contextMenu { tvActions(url) }
                                #endif
                            }
                        }.padding(listing ? 6 : 24)
                    }.id(listing)
                }.padding(28).onAppear { refresh() }
                .onChange(of:scenePhase) { _,phase in
                    if phase == .active { refresh() }
                }
                #if os(macOS)
                .dropDestination(for: URL.self) { urls,_ in
                    drop(urls,onto:nil)
                }
                .disabled(editing != nil)
                .overlay(alignment:.trailing) {
                    if let editing {
                        Color.black.opacity(0.38).ignoresSafeArea().transition(.opacity)
                        InfoDrawer(folder:editing) { saved in
                            self.editing = nil
                            if saved {
                                refresh()
                                message = "漫画信息已保存"
                            }
                        }.transition(.move(edge:.trailing))
                    }
                }
                .animation(.easeInOut(duration:0.2),value:editing)
                .alert("确认删除“" + (pendingDelete.map(bookTitle) ?? "") + "”？",
                       isPresented:Binding(get:{ pendingDelete != nil }, set:{ if !$0 { pendingDelete = nil } }),
                       presenting:pendingDelete) { url in
                    Button("取消",role:.cancel) {}
                    Button("删除",role:.destructive) { removeBook(url) }
                } message: { url in
                    if isSeries(url) {
                        Text("这部漫画及其全部 \(folders(url).count) 话、图片和封面将一起移到废纸篓。原始导入目录不受影响。")
                    } else {
                        Text("本话的所有图片和封面将移到废纸篓。原始导入目录不受影响。")
                    }
                }
                .alert(renaming == nil ? "新建漫画" : "重命名",isPresented:$naming) {
                    TextField("漫画名称",text:$name)
                    Button("取消",role:.cancel) {}
                    Button("保存") { create() }
                }
                #else
                .fullScreenCover(isPresented:Binding(get:{editing != nil},set:{if !$0 { editing = nil }})) { tvEditor }
                .alert("确认移除“" + (pendingDelete.map(bookTitle) ?? "") + "”？",
                       isPresented:Binding(get:{pendingDelete != nil},set:{if !$0 { pendingDelete = nil }}),
                       presenting:pendingDelete) { url in
                    Button("取消",role:.cancel) {}
                    Button("删除",role:.destructive) { deleteTV(url) }
                } message: { url in
                    Text("将删除这台 Apple TV 上的全部相关章节、图片和封面。Mac 图库不受影响。")
                }
                .onExitCommand { if parent != nil { navigate(nil) } }
                #endif
            }
        }.animation(.easeInOut(duration:0.22),value:parent)
        .animation(.easeInOut(duration:0.22),value:books)
        .animation(.easeInOut(duration:0.22),value:sharing)
        .animation(.easeInOut(duration:0.22),value:current)
        .frame(maxWidth: .infinity,maxHeight: .infinity).background(Color.black.ignoresSafeArea()).preferredColorScheme(.dark)
    }
}

struct Cover: View {
    let folder: URL
    @Environment(\.coverActive) private var active
    @State private var thumbnail: CGImage?
    @State private var count = ""
    @State private var loaded = false
    #if os(tvOS)
    private let inset: CGFloat = 20
    private let titleFont: Font = .system(size: 25, weight: .semibold)
    private let detailFont: Font = .system(size: 19)
    #else
    private let inset: CGFloat = 14
    private let titleFont: Font = .headline
    private let detailFont: Font = .caption
    #endif

    var body: some View {
        let title = bookTitle(folder)
        Color(white:0.11)
            .aspectRatio(0.7,contentMode:.fit)
            .overlay {
                if let thumbnail {
                    Image(decorative:thumbnail,scale:1).resizable().scaledToFill()
                } else if loaded {
                    Image(systemName:"folder.fill").font(.largeTitle).foregroundStyle(.orange)
                } else { ProgressView() }
            }
            .overlay(alignment:.bottomLeading) {
                VStack(alignment:.leading,spacing:5) {
                    Text(title).font(titleFont).lineLimit(2).minimumScaleFactor(0.78)
                    if let info = MangaInfo.read(folder) {
                        if !info.translation.isEmpty { Text(info.translation).font(detailFont).lineLimit(1) }
                        if !info.author.isEmpty { Text(info.author).font(detailFont).lineLimit(1) }
                    }
                    Text(count).font(detailFont).foregroundStyle(.white.opacity(0.85))
                }
                .foregroundStyle(.white).padding(inset).padding(.top,inset*2)
                .frame(maxWidth:.infinity,alignment:.leading)
                .background(LinearGradient(colors:[.clear,.black.opacity(0.72),.black.opacity(0.95)],startPoint:.top,endPoint:.bottom))
                .opacity(active ? 1 : 0)
                .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius:12,style:.continuous))
            .accessibilityElement(children:.ignore)
            .accessibilityLabel(title + "，" + count)
            .task {
                let result = await Task.detached { [folder] in
                    let series = isSeries(folder)
                    let chapters = series ? folders(folder) : []
                    let custom = Page(id:coverFile(folder),ratio:1)
                    var image = fm.fileExists(atPath:custom.id.path) ? custom.decode(limit:900) : nil
                    let pages = series && image != nil ? [] : ((try? Page.chapter(chapters.first ?? folder)) ?? [])
                    if image == nil { image = pages.first?.decode(limit:900) }
                    return (image,series ? "\(chapters.count) 话" : "\(pages.count) 页")
                }.value
                guard !Task.isCancelled else { return }
                (thumbnail,count) = result
                loaded = true
            }
    }
}

struct Book: View {
    let folder: URL
    let close: () -> Void
    @State private var pages = [Page]()
    @State private var index = 0
    @AppStorage("readerPageLayout") private var mode = 1
    private var strip: Bool { mode == 0 }
    private var spread: Spread { Spread(index:index,count:pages.count,size:mode) }
    private let modes = ["连续滚动","单页","双页","三页"]
    private func chooseMode(_ value: Int) {
        mode = value
        controls = false
    }
    #if os(tvOS)
    private var tvModes: some View {
        HStack(spacing: 28) {
            Button("图库",action:close).focused($focused,equals:-6)
            ForEach([1,2,3,0],id: \.self) { value in
                Button { chooseMode(value) } label: {
                    HStack(spacing:8) {
                        if value == mode { Image(systemName:"checkmark") }
                        Text(modes[value])
                    }
                }.focused($focused,equals:-2-value)
            }
            Button("收起") { controls = false }.focused($focused,equals:-7)
            Text("\(spread.label) / \(pages.count)").monospacedDigit()
        }
        .focusSection()
        .onAppear { focused = -2-mode }
    }
    #endif
    private var modeMenu: some View {
        Menu {
            ForEach([1,2,3,0],id: \.self) { value in
                Button { chooseMode(value) } label: {
                    if mode == value { Label(modes[value],systemImage:"checkmark") }
                    else { Text(modes[value]) }
                }
            }
        } label: { Text(modes[mode]) }
    }

    @State private var controls = false
    @State private var width = 880.0
    @FocusState private var focused: Int?
    @State private var loaded = false
    func turn(_ delta: Int) { index = spread.move(delta,count:pages.count) }
    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            if pages.isEmpty {
                if loaded { Button("无可读图片 · 返回图库", action: close) } else { ProgressView() }
            } else {
                Group {
                    if strip {
                        #if os(macOS)
                        GeometryReader { box in
                            let size = min(width,box.size.width)
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach(pages.indices,id: \.self) { i in
                                        Picture(page: pages[i]).frame(width: size,height: pages[i].height(at: size)).id(i)
                                    }
                                }.scrollTargetLayout().frame(maxWidth: .infinity)
                            }.scrollPosition(id: Binding(get: { index },set: { if let i = $0 { index = i } }),anchor: .top)
                        }
                        #else
                        TVReader(pages: pages, index: $index, paused: controls, toggle: { controls.toggle() }).ignoresSafeArea()
                        #endif
                    } else {
                        PageSpread(pages:pages,spread:spread).frame(maxWidth: .infinity,maxHeight: .infinity)
                        #if os(macOS)
                        .gesture(DragGesture(minimumDistance: 30).onEnded { v in
                            let d = v.translation
                            let forward = abs(d.width) > abs(d.height) ? d.width > 0 : d.height < 0
                            turn(forward ? 1 : -1)
                         })
                        #endif
                    }
                }
                .contentShape(Rectangle())
                #if os(macOS)
                .onTapGesture { controls.toggle() }
                .focusable().focusEffectDisabled()
                .onKeyPress(.rightArrow) { turn(strip ? 1 : -1); return .handled }
                .onKeyPress(.leftArrow) { turn(strip ? -1 : 1); return .handled }
                #else
                .allowsHitTesting(!controls)
                .focusable(!strip && !controls).focused($focused,equals: -1)
                .onTapGesture { if !strip { controls = true } }
                .onMoveCommand { direction in
                    if !strip && !controls {
                        if direction == .right { turn(-1) }
                        if direction == .left { turn(1) }
                    }
                }
                #endif
                if controls {
                    VStack(spacing: 14) {
                        #if os(tvOS)
                        tvModes
                        #else
                        HStack {
                            Button(action:close) { Symbol("collections_bookmark","图库") }
                            modeMenu
                            Spacer()
                            Text("\(spread.label) / \(pages.count)").monospacedDigit()
                            Button { controls = false } label: { Symbol("expand_more","收起") }
                        }
                        #endif
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: 14) {
                                    ForEach(pages.indices,id: \.self) { i in
                                        Button { index = i; controls = false } label: {
                                            Picture(page: pages[i],small: true).frame(width: 78,height: 110)
                                                .overlay(Rectangle().stroke((spread.start..<spread.end).contains(i) ? .orange : .clear,lineWidth: 4))
                                        }
                                        #if os(tvOS)
                                        .buttonStyle(.card)
                                        .accessibilityLabel("第\(i+1)页")
                                        #else
                                        .buttonStyle(.plain)
                                        #endif
                                        .focused($focused,equals: i).id(i)
                                    }
                                }.padding(12)
                            }.frame(height: 145)
                            .environment(\.layoutDirection, strip ? .leftToRight : .rightToLeft)
                            #if os(tvOS)
                            .focusSection()
                            .onAppear { proxy.scrollTo(index,anchor: .center) }
                            #else
                            .onAppear { proxy.scrollTo(index,anchor: .center); focused = index }
                            #endif
                            .onChange(of: index) { _, i in proxy.scrollTo(i,anchor: .center) }
                        }
                    }.padding(24).background(.ultraThinMaterial).transition(.move(edge:.bottom).combined(with:.opacity))
                }
            }
        }
        .animation(.easeInOut(duration:0.2),value:controls)
        .animation(.easeInOut(duration:0.2),value:strip)
        #if os(macOS)
        .background(ReadingInput(single: !strip, overlay: controls, turn: turn) { event in
            let flags = event.modifierFlags
            guard !flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else { return false }
            if event.keyCode == 53 {
                if !event.isARepeat {
                    if controls { controls = false }
                    else if let window = event.window, window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
                    else { close() }
                }
                return true
            }
            guard !pages.isEmpty else { return false }
            switch event.keyCode {
            case 36, 76: if !event.isARepeat { controls.toggle() }
            case 49: turn(flags.contains(.shift) ? -1 : 1)
            case 115: index = 0
            case 119: index = pages.count - 1
            case 116: turn(-1)
            case 121: turn(1)
            case 126 where !strip: turn(-1)
            case 125 where !strip: turn(1)
            default:
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "1", "2", "3": chooseMode(Int(event.charactersIgnoringModifiers ?? "") ?? 1)
                case "m": if !event.isARepeat { chooseMode((mode+1)%4) }
                case "f": if !event.isARepeat { event.window?.toggleFullScreen(nil) }
                default: return false
                }
            }
            return true
        })
        .toolbar {
            Button(action:close) { Symbol("collections_bookmark","图库") }
            modeMenu
            if strip { Slider(value: $width,in: 360...2200).frame(width: 110) }
            Button { turn(strip ? -1 : 1) } label: { Symbol("chevron_left",strip ? "上一页" : "下一页") }.keyboardShortcut(.leftArrow,modifiers: [])
            Button { turn(strip ? 1 : -1) } label: { Symbol("chevron_right",strip ? "下一页" : "上一页") }.keyboardShortcut(.rightArrow,modifiers: [])
            Button { controls.toggle() } label: { Symbol("photo_library","分页器") }
            Menu {
                Text("1 / 2 / 3 · 单页 / 双页 / 三页")
                Text("双指向右或向上滑动翻到下一页")
                Text("空格 / Shift 空格 · 下一页 / 上一页")
                Text("↑ ↓ 或 Page Up / Down · 上一页 / 下一页")
                Button("首页    Home") { index = 0 }
                Button("末页    End") { turn(pages.count) }
                Button("显示或收起分页器    Return") { controls.toggle() }
                Button("切换阅读模式    M") { chooseMode((mode+1)%4) }
                Button("切换全屏    F") { NSApp.keyWindow?.toggleFullScreen(nil) }
                Text("Esc · 收起分页器、退出全屏或返回图库")
            } label: { Symbol("keyboard","阅读快捷键") }.help("阅读快捷键")
        }
        #else
        .onExitCommand { if controls { controls = false } else { close() } }
        .onChange(of: controls) { _,show in focused = show ? -2-mode : (strip ? nil : -1) }
        #endif
        .task {
            pages = (try? await Task.detached { try Page.chapter(folder) }.value) ?? []
            loaded = true
            focused = -1
        }
    }
}

#if os(macOS)
struct PageSwipe {
    private var x = 0.0
    private var y = 0.0
    private var consumed = false
    private var last = -1.0

    mutating func accept(dx: Double, dy: Double, time: Double, began: Bool,
                         phased: Bool, precise: Bool) -> Int? {
        if began || (!phased && time - last > 0.22) {
            x = 0
            y = 0
            consumed = false
        }
        last = time
        guard !consumed else { return nil }
        x += dx
        y += dy
        let motion = abs(x) > abs(y) ? x : -y
        guard abs(motion) >= (precise ? 36 : 1) else { return nil }
        consumed = true
        return motion > 0 ? 1 : -1
    }
}

private struct ReadingInput: NSViewRepresentable {
    let single: Bool
    let overlay: Bool
    let turn: (Int) -> Void
    let key: (NSEvent) -> Bool

    final class Surface: NSView {
        var input: ReadingInput?
        var monitor: Any?
        var swipe = PageSwipe()
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { [weak self] event in
                guard let self, let input = self.input, let window = self.window,
                      window.isKeyWindow, event.window === window, window.attachedSheet == nil,
                      !(window.firstResponder is NSTextView) else { return event }
                if event.type == .keyDown { return input.key(event) ? nil : event }
                guard input.single, self.bounds.contains(self.convert(event.locationInWindow, from: nil)),
                      !input.overlay, event.modifierFlags.intersection([.command,.control,.option]).isEmpty else { return event }
                guard event.momentumPhase.isEmpty, !event.phase.contains(.cancelled) else { return nil }
                // Keep finger direction consistent even if natural scrolling is disabled.
                let sign: CGFloat = event.hasPreciseScrollingDeltas && !event.isDirectionInvertedFromDevice ? -1 : 1
                if let step = self.swipe.accept(dx: sign * event.scrollingDeltaX, dy: sign * event.scrollingDeltaY,
                    time: event.timestamp, began: event.phase.contains(.began),
                    phased: !event.phase.isEmpty, precise: event.hasPreciseScrollingDeltas) {
                    input.turn(step)
                }
                return nil
            }
        }
        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.input = self }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.removeMonitor() }
}
#endif

#if os(macOS)
private struct EPUBError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Read only referenced ZIP entries. Never extract archive paths to disk.
private struct ComicEPUB {
    let url: URL
    func read(_ path: String, limit: Int = 4_194_304) throws -> Data {
        guard !path.hasPrefix("-"), !path.contains("\0") else { throw CocoaError(.fileReadInvalidFileName) }
        let task = Process()
        task.executableURL = URL(fileURLWithPath:"/usr/bin/unzip")
        let escaped = path.reduce("") { $0 + ("\\*?[".contains($1) ? "\\" : "") + String($1) }
        task.arguments = ["-p",url.path,escaped]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        let output = Pipe()
        task.standardOutput = output
        let finished = DispatchSemaphore(value:0)
        task.terminationHandler = { _ in finished.signal() }
        try task.run()
        defer { try? output.fileHandleForReading.close() }
        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount:65536), !chunk.isEmpty {
            guard data.count + chunk.count <= limit else {
                task.terminate()
                throw CocoaError(.fileReadTooLarge)
            }
            data.append(chunk)
        }
        finished.wait()
        guard task.terminationStatus == 0, !data.isEmpty else { throw EPUBError("无法读取 " + path) }
        return data
    }

    func document(_ path: String) throws -> XMLDocument {
        let data = try read(path)
        guard let text = String(data:data,encoding:.utf8), !text.contains("<!ENTITY") else {
            throw EPUBError("不支持此 EPUB 的 XML 编码或实体声明")
        }
        return try XMLDocument(data:data,options:[.nodeLoadExternalEntitiesNever])
    }

    func resolve(_ href: String, from path: String) throws -> String {
        let base = URL(fileURLWithPath:"/"+path)
        guard let ref = URL(string:href,relativeTo:base), ref.isFileURL, ref.host == nil else {
            throw EPUBError("不支持外部图片链接")
        }
        return String(ref.standardizedFileURL.path.dropFirst())
    }

    func unpack(to out: URL) throws {
        let container = try document("META-INF/container.xml")
        guard let opf = try container.nodes(forXPath:"//*[local-name()='rootfile']/@full-path").first?.stringValue else {
            throw EPUBError("缺少 EPUB 目录")
        }
        let package = try document(opf)
        var items = [String:(path:String,type:String)]()
        var cover: String?
        let coverID = try package.nodes(forXPath:"//*[local-name()='meta' and @name='cover']/@content").first?.stringValue
        for case let item as XMLElement in try package.nodes(forXPath:"//*[local-name()='manifest']/*[local-name()='item']") {
            guard let id = item.attribute(forName:"id")?.stringValue,
                  let href = item.attribute(forName:"href")?.stringValue,
                  let type = item.attribute(forName:"media-type")?.stringValue,
                  type.hasPrefix("image/") || type.contains("html") else { continue }
            let path = try resolve(href,from:opf)
            items[id] = (path,type)
            if id == coverID || item.attribute(forName:"properties")?.stringValue?.contains("cover-image") == true { cover = path }
        }
        var paths = [String]()
        for case let entry as XMLElement in try package.nodes(forXPath:"//*[local-name()='spine']/*[local-name()='itemref']") {
            if entry.attribute(forName:"linear")?.stringValue == "no" { continue }
            guard let id = entry.attribute(forName:"idref")?.stringValue, let item = items[id] else { throw EPUBError("章节引用不完整") }
            if item.type.hasPrefix("image/") && item.type != "image/svg+xml" { paths.append(item.path); continue }
            let html = try document(item.path)
            let refs = try html.nodes(forXPath:"//*[local-name()='img']/@src | //*[local-name()='image']/@*[local-name()='href']")
            for ref in refs {
                if let href = ref.stringValue { paths.append(try resolve(href,from:item.path)) }
            }
        }
        guard (1...5000).contains(paths.count) else { throw EPUBError("没有可读取的漫画页或页数超过限制") }
        var total = 0
        for (i,path) in paths.enumerated() {
            let bytes = try read(path,limit:32*1024*1024)
            total += bytes.count
            guard total <= 2_147_483_648 else { throw CocoaError(.fileReadTooLarge) }
            let ext = (path as NSString).pathExtension.lowercased()
            let suffix = ["jpg","jpeg","png","webp","avif","gif","heic"].contains(ext) ? ext : "img"
            try bytes.write(to:out.appendingPathComponent(String(format:"%05d.",i+1)+suffix))
        }
        let pages = try Page.chapter(out)
        guard pages.count == paths.count else { throw EPUBError("部分漫画图片无法解码") }
        if let cover, let bytes = try? read(cover,limit:32*1024*1024) { try? saveCover(bytes,for:out) }
    }
}

func importEPUBs(_ source: URL, into root: URL) throws -> URL? {
    let single = source.pathExtension.lowercased() == "epub" && !source.hasDirectoryPath
    let files = try single ? [source] : fm.contentsOfDirectory(at:source,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        .filter { $0.pathExtension.lowercased() == "epub" && !$0.hasDirectoryPath }
        .sorted { Episode.ordered($0.deletingPathExtension(),$1.deletingPathExtension()) }
    guard !files.isEmpty else { return nil }
    let staging = try stage()
    defer { try? fm.removeItem(at:staging) }
    if !single { try markSeries(staging) }
    for file in files {
        let name = file.deletingPathExtension().lastPathComponent
        guard validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        let out = single ? staging : staging.appendingPathComponent(name)
        if !single { try fm.createDirectory(at:out,withIntermediateDirectories:false) }
        do { try ComicEPUB(url:file).unpack(to:out) }
        catch { throw EPUBError(file.lastPathComponent + " · " + error.localizedDescription) }
        if !single && file == files.first && fm.fileExists(atPath:coverFile(out).path) {
            try fm.copyItem(at:coverFile(out),to:coverFile(staging))
        }
    }
    return try finish(staging,single ? source.deletingPathExtension().lastPathComponent : source.lastPathComponent,in:single ? root : library)
}
#endif
