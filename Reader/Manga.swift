import ImageIO
import UniformTypeIdentifiers
import SwiftUI

@main
struct Manga: App {
    var body: some Scene {
        WindowGroup {
            Reader()
            #if os(macOS)
                .buttonStyle(PointingButtonStyle())
                .frame(minWidth: 380, minHeight: 320)
            #endif
        }
        #if os(macOS)
        .defaultSize(width: 940, height: 900)
        #endif
    }
}

#if os(macOS)
// Use AppKit cursor rectangles on macOS 14 so leaving a view never leaves a pushed cursor behind.
private struct HandCursor: NSViewRepresentable {
    final class Region: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(visibleRect,cursor:.pointingHand)
        }
    }
    func makeNSView(context: Context) -> Region { Region() }
    func updateNSView(_ view: Region, context: Context) {}
}

private struct ButtonCursor: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.pointerStyle(enabled ? .link : nil)
        } else {
            content.overlay { if enabled { HandCursor() } }
        }
    }
}

private struct PointingButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration).buttonStyle(.automatic).modifier(ButtonCursor())
    }
}
#endif

extension View {
    @ViewBuilder fileprivate func scrollOnPhone() -> some View {
        #if os(iOS)
        ScrollView { self.frame(maxWidth:.infinity) }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center)
        #else
        self
        #endif
    }

    @ViewBuilder func buttonCursor() -> some View {
        #if os(macOS)
        modifier(ButtonCursor())
        #else
        self
        #endif
    }
}

private struct Symbol: View {
    let asset: String
    let title: String
    init(_ asset: String, _ title: String) { self.asset = asset; self.title = title }
    var body: some View {
        #if !os(tvOS)
        let size: CGFloat = 21
        #else
        let size: CGFloat = 40
        #endif
        Image(asset).renderingMode(.template).resizable().scaledToFit()
            .frame(width:size,height:size).accessibilityLabel(title).help(title)
    }
}

// Replace a spread only once every page has finished decoding.
#if os(tvOS)
private struct PictureKey: EnvironmentKey {
    static let defaultValue = TVPicture()
}
private extension EnvironmentValues {
    var readerPicture: TVPicture {
        get { self[PictureKey.self] }
        set { self[PictureKey.self] = newValue }
    }
}
#endif

// MARK: - Page rendering

private struct PageSpread: View {
    #if os(tvOS)
    @Environment(\.readerPicture) private var picture
    #endif
    let pages: [Page]
    let spread: Spread
    let plan: PagePlan
    let layout: ReadingLayout
    @State private var frames: [(page: Page, image: CGImage?)] = []
    @State private var cache = PageCache()
    @Environment(\.displayScale) private var scale
    private var filterKey: String {
        #if os(tvOS)
        return String(describing:picture)
        #else
        return ""
        #endif
    }
    @State private var previous = 0
    @State private var retry = 0

    private struct Request: Equatable {
        let spread: Spread
        let size: CGSize
        let scale: CGFloat
        let retry: Int
        let layout: ReadingLayout
        let crops: [CGRect?]
        var filter = ""
    }

    var body: some View {
        GeometryReader { box in
            let ratio = frames.reduce(CGFloat.zero) { $0 + $1.page.ratio }
            let gap = CGFloat(layout.gap)
            let available = layout.available(box.size.width,strip:plan.strip)
            let height = min(box.size.height,max(1,available-gap*CGFloat(max(0,frames.count-1))) / max(0.001,ratio))
            ZStack {
                if frames.isEmpty { ProgressView() }
                HStack(spacing:gap) {
                    ForEach(layout.rtl ? Array(frames.indices.reversed()) : Array(frames.indices),id: \.self) { i in
                        Group {
                            if let image = frames[i].image {
                                Image(decorative:image,scale:1).resizable().scaledToFit()
                            } else {
                                Button("加载失败，重试") { retry += 1 }
                            }
                        }.frame(width:height * frames[i].page.ratio,height:height)
                    }
                }.environment(\.layoutDirection,.leftToRight)
            }.frame(width:box.size.width,height:box.size.height)
            .task(id:Request(spread:spread,size:box.size,scale:scale,retry:retry,layout:layout,crops:pages[spread.start..<spread.end].map(\.crop),filter:filterKey)) {
                guard box.size.width > 0, box.size.height > 0 else { return }
                let direction = spread.start < previous ? -1 : 1
                previous = spread.start
                @MainActor func load(_ group: Spread, display: Bool) async {
                    let total = pages[group.start..<group.end].reduce(CGFloat.zero) { $0 + $1.ratio }
                    let height = min(box.size.height,max(1,available-gap*CGFloat(group.end-group.start-1)) / max(0.001,total))
                    var result: [(Page,CGImage?)] = []
                    for i in group.start..<group.end {
                        guard !Task.isCancelled else { return }
                        let page = pages[i]
                        let limit = page.pixelLimit(width:box.size.width,height:height,scale:scale)
                        let image = await cache.load(page,limit:limit)
                        guard !Task.isCancelled else { return }
                        guard display else { continue }
                        #if os(tvOS)
                        if let image, picture != TVPicture() {
                            let settings = picture
                            let adjusted = await Task.detached { settings.apply(image) }.value
                            guard !Task.isCancelled else { return }
                            result.append((page,adjusted))
                            continue
                        }
                        #endif
                        result.append((page,image))
                    }
                    if display { frames = result }
                }
                await load(spread,display:true)
                // A brief dwell prevents speculative work during a fast scrub.
                do { try await Task.sleep(nanoseconds:80_000_000) } catch { return }
                let next = plan.group(spread.start,offset:direction)
                if next != spread {
                    await load(next,display:false)
                }
            }
        }
        .transaction { $0.animation = nil }
        #if !os(macOS)
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Task { await cache.clear() }
        }
        #endif
    }
}

private actor PageCache {
    func clear() { Page.clearBitmaps() }
    func load(_ page: Page, limit: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        try? await page.fetch()
        return page.cachedDecode(limit:limit)
    }
}

struct Picture: View {
    let page: Page
    var small = false
    var width: CGFloat = 880
    @Environment(\.displayScale) private var scale
    @State private var retry = 0
    @State private var bitmap: CGImage?
    @State private var failed = false
    var body: some View {
        ZStack {
            if let bitmap {
                Image(decorative: bitmap, scale: 1).resizable().scaledToFit()
            } else if failed { Button("重试") { retry += 1 } }
            else { ProgressView() }
        }.task(id: "\(page.id)-\(width)-\(scale)-\(retry)-\(String(describing:page.crop))") {
            bitmap = nil
            failed = false
            let limit = small ? 400 : page.pixelLimit(width:width,scale:scale)
            let job = Task.detached { [page] in try? await page.fetch(); return Task.isCancelled ? nil : page.decode(limit:limit) }
            let result = await withTaskCancellationHandler(operation:{ await job.value },onCancel:{ job.cancel() })
            guard !Task.isCancelled else { return }
            bitmap = result
            failed = result == nil
        }.onDisappear { bitmap = nil }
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
                    field("汉化组",Binding(get:{draft.group ?? ""},set:{draft.group = $0}))
                    field("分类",Binding(get:{draft.genre ?? ""},set:{draft.genre = $0}))
                    field("连载状态",Binding(get:{draft.publication ?? ""},set:{draft.publication = $0}))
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

struct LibraryButtonStyle: ButtonStyle {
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
            .background(active ? accent.opacity(compact ? 1 : 0.18) : Color.clear, in: outline)
            .overlay {
                if active && !compact {
                    outline.strokeBorder(accent,lineWidth:3).allowsHitTesting(false)
                }
            }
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
            .buttonCursor()
            .onHover { hovered = $0 }
            .onDisappear { hovered = false }
            #endif
    }
}

private struct ResumeShelf: View {
    let roots: [URL]
    let revisions: [URL:Int]
    let open: (URL) -> Void
    @State private var items = [ResumeItem]()
    @FocusState private var focusedItem: URL?
    private struct ShelfRequest: Equatable {
        let roots: [URL]
        let versions: [URL:Int]
    }
    #if os(tvOS)
    private let height: CGFloat = 150
    #else
    private let height: CGFloat = 92
    #endif

    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            if !items.isEmpty {
                Text("继续阅读").font(.headline).padding(.leading,24).padding(.top,14)
                ScrollView(.horizontal,showsIndicators:false) {
                    LazyHStack(spacing:height * 0.24) {
                        ForEach(items) { item in
                            Button { open(item.chapter) } label: {
                                HStack(spacing:height * 0.13) {
                                    if let cover = item.cover {
                                        Picture(page:Page(id:cover,ratio:1),small:true)
                                            .frame(width:height * 0.65,height:height)
                                            .clipShape(RoundedRectangle(cornerRadius:8))
                                    }
                                    VStack(alignment:.leading,spacing:height * 0.1) {
                                        Text(item.title).font(.headline).lineLimit(1).minimumScaleFactor(0.73)
                                        Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head).minimumScaleFactor(0.82)
                                        ProgressView(value:item.progress).tint(.orange)
                                    }.frame(width:height * 2.3)
                                }.padding(height * 0.09)
                                    .background(.white.opacity(0.1),in:RoundedRectangle(cornerRadius:14))
                            }
                            .focused($focusedItem,equals:item.id)
                            .buttonStyle(LibraryButtonStyle(compact:false))
                            .contextMenu {
                                Button("从继续阅读移除") {
                                    item.hide()
                                    items.removeAll { $0.id == item.id }
                                }
                            }
                        }
                    }.padding(.horizontal,30).padding(.vertical,22)
                }
                Text("图库").font(.headline).padding(.leading,24)
            }
        }
        .task(id:ShelfRequest(roots:roots,versions:revisions)) {
            let job = Task.detached(priority:.utility) { ResumeItem.shelf(roots) }
            let result = await withTaskCancellationHandler(operation:{ await job.value },onCancel:{ job.cancel() })
            guard !Task.isCancelled else { return }
            let initial = items.isEmpty
            items = result
            #if os(tvOS)
            if initial, let first = items.first {
                do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
                focusedItem = first.id
            }
            #endif
        }
    }
}

// MARK: - Library navigation

struct Reader: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(tvOS)
    @AppStorage("reader.profile") private var profile = ""
    #else
    @State private var pad = false
    #endif
    #if os(macOS)
    @AppStorage("mountedShelf.path") private var mounted = ""
    @State private var findText = false
    @State private var libraryKeySelection: URL?
    @State private var libraryGridWidth: CGFloat = 0

    private func handleLibraryKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command,.control,.option]).isEmpty else { return false }
        if event.keyCode == 53, parent != nil || selectingChapters {
            if !event.isARepeat {
                if selectingChapters { endSelection() } else { navigate(nil) }
            }
            return true
        }
        let entries = visibleBooks
        guard !entries.isEmpty else { return false }
        let selection = libraryKeySelection.flatMap { entries.firstIndex(of:$0) }
        if event.readingKeyCode == 49 {
            guard !event.isARepeat else { return true }
            let url = entries[selection ?? 0]
            if !chooseChapter(url) {
                if isSeries(url) { navigate(url) } else { current = url }
            }
            return true
        }
        let spacing: CGFloat = listing ? 10 : gridGap
        let minimum = listing ? chapterWidth : tileWidth
        let inset = listing ? 6 : gridInset
        let columns = max(1,Int((max(0,libraryGridWidth-2*inset)+spacing)/(minimum+spacing)))
        guard let target = keyboardGridIndex(event.keyCode, current:selection, count:entries.count, columns:columns) else { return false }
        libraryKeySelection = entries[target]
        return true
    }
    #endif
    #if os(macOS)
    @StateObject private var host = MangaHost()
    @State private var studio = false
    @State private var batch: ImportBatch?
    @StateObject private var watcher = LibraryWatcher()
    @AppStorage("mangaCategories") private var categoryData = Data()
    @State private var activeCategory: UUID?
    @State private var targetedCategory: UUID?
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var categoryName = ""
    @State private var namingCategory = false
    @State private var editingCategory: UUID?
    @State private var deletingCategory: MangaCategory?

    private var categories: [MangaCategory] {
        get { (try? JSONDecoder().decode([MangaCategory].self,from:categoryData)) ?? [] }
        nonmutating set {
            do { categoryData = try JSONEncoder().encode(newValue) }
            catch { message = error.localizedDescription }
        }
    }

    private var category: MangaCategory? { categories.first { $0.id == activeCategory } }

    private func assign(_ urls: [URL], to id: UUID) -> Bool {
        guard parent == nil, !urls.isEmpty,
              let index = categories.firstIndex(where:{ $0.id == id }) else { return false }
        let paths = Set(visibleBooks.map(\.path))
        guard urls.allSatisfy({ $0.isFileURL && paths.contains($0.path) }) else { return false }
        var updated = categories
        updated[index].folders.formUnion(urls.map(\.lastPathComponent))
        message = "已添加到「" + updated[index].name + "」"
        categories = updated
        return true
    }

    private func forgetCategoryLinks(_ book: URL) {
        var updated = categories
        for index in updated.indices { updated[index].folders.remove(book.lastPathComponent) }
        categories = updated
    }

    private func promptCategory(_ item: MangaCategory? = nil) {
        editingCategory = item?.id
        categoryName = item?.name ?? ""
        namingCategory = true
    }

    private var sidebar: some View {
        List {
            sidebarButton("所有漫画",icon:"books.vertical",id:nil)
            Button { studio = true } label: { sidebarLabel("资源管理",icon:"tablecells",selected:false) }.buttonStyle(.plain).buttonCursor()
            Button { findText = true } label: { sidebarLabel("文字搜索",icon:"text.magnifyingglass",selected:false) }.buttonStyle(.plain).buttonCursor()
            Button { pad = true } label: { sidebarLabel("阅读遥控器",icon:"appletv",selected:false) }.buttonStyle(.plain).buttonCursor()
            Section("局域网") {
                Button(mounted.isEmpty ? "接入 NAS 目录…" : "更换 NAS 目录…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.prompt = "只读接入"
                    panel.message = "选择已在 Finder 挂载的共享目录，一级子目录为作品。开启图库共享后，已配对的设备可以读取这些作品。"
                    if panel.runModal() == .OK,let url = panel.url {
                        host.stop()
                        mounted = url.path
                    }
                }
                if !mounted.isEmpty {
                    Text("只读 · "+URL(fileURLWithPath:mounted).lastPathComponent).lineLimit(1).font(.caption)
                    Button("断开 NAS") { host.stop(); mounted = "" }
                }
                Toggle("共享图库",isOn:Binding(get:{host.active},set:{ if $0 { host.start() } else { host.stop() } }))
                Text(host.status).font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ForEach(categories) { item in
                    sidebarButton(item.name,icon:"tag",id:item.id)
                    .dropDestination(for:URL.self) { urls,_ in
                        assign(urls,to:item.id)
                    } isTargeted: { targeted in
                        if targeted { targetedCategory = item.id }
                        else if targetedCategory == item.id { targetedCategory = nil }
                    }
                    .contextMenu {
                        Button("重命名") { promptCategory(item) }
                        Button("删除类型…",role:.destructive) { deletingCategory = item }
                    }
                }
                Button { promptCategory() } label: {
                    sidebarLabel("新建类型",icon:"plus",selected:false)
                }.buttonStyle(.plain).buttonCursor()
            } header: {
                Text("类型").font(.system(size:13,weight:.bold)).foregroundStyle(.black)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Color(white:0.925).ignoresSafeArea())
        .environment(\.colorScheme,.light)
        .navigationSplitViewColumnWidth(min:150,ideal:200,max:320)
        .disabled(editing != nil)
        .alert(editingCategory == nil ? "新建类型" : "重命名类型",isPresented:$namingCategory) {
            TextField("类型名称",text:$categoryName)
            Button("取消",role:.cancel) {}
            let clean = categoryName.trimmingCharacters(in:.whitespacesAndNewlines)
            Button("保存") {
                if let editingCategory {
                    if let index = categories.firstIndex(where:{ $0.id == editingCategory }) {
                        categories[index].name = clean
                    }
                } else {
                    categories.append(MangaCategory(id:UUID(),name:clean))
                }
            }.disabled(clean.isEmpty || clean == "所有漫画" || categories.contains {
                $0.id != editingCategory && $0.name.localizedCaseInsensitiveCompare(clean) == .orderedSame
            })
        }
        .alert("删除类型？",isPresented:Binding(get:{ deletingCategory != nil },
            set:{ if !$0 { deletingCategory = nil } }),presenting:deletingCategory) { item in
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) {
                categories.removeAll { $0.id == item.id }
            }
        } message: { item in Text("删除「" + item.name + "」会保留所有漫画。") }
        .onChange(of:categoryData) { _,_ in
            if category == nil { activeCategory = nil }
        }
    }

    private func sidebarLabel(_ title: String,icon: String,selected: Bool) -> some View {
        HStack(spacing:9) {
            Image(systemName:icon)
                .symbolVariant(.none)
                .symbolRenderingMode(.monochrome)
                .font(.system(size:16))
                .foregroundStyle(selected ? Color.white : Color(white:0.47))
                .frame(width:20)
            Text(title)
                .font(.system(size:13,weight:.medium))
                .foregroundStyle(selected ? Color.white : Color.black)
                .lineLimit(1)
        }
        .padding(.horizontal,9)
        .frame(maxWidth:.infinity,minHeight:32,alignment:.leading)
        .background(selected ? Color(white:0.15) : .clear,in:RoundedRectangle(cornerRadius:8))
        .contentShape(Rectangle())
    }

    private func sidebarButton(_ title: String,icon: String,id: UUID?) -> some View {
        Button { activeCategory = id; navigate(nil) } label: {
            sidebarLabel(title,icon:icon,selected:activeCategory == id)
                .overlay {
                    if let id, targetedCategory == id {
                        RoundedRectangle(cornerRadius:8)
                            .strokeBorder(activeCategory == id ? Color.white : Color(white:0.15),lineWidth:2)
                            .allowsHitTesting(false)
                    }
                }
        }.buttonStyle(.plain).buttonCursor()
    }
    #endif
    @FocusState private var chapterFocus: URL?
    @State private var records = [URL:ReadingProgress]()

    @State private var selectingChapters = false
    @State private var selectedChapters = Set<URL>()
    @State private var mergePlan: MergePlan?

    private func prepareMerge(_ sources:[URL],into destination:URL? = nil) {
        guard let first = sources.first else { return }
        var plan = MergePlan(seed:first,libraryItems:sources,destination:destination)
        plan.sources = sources
        for source in sources { plan.names[source] = ChapterName(bookTitle(source)).chapter }
        plan.sort()
        mergePlan = plan
    }

    private func chooseChapter(_ url:URL) -> Bool {
        guard parent == nil else { return false }
        #if os(macOS)
        if NSEvent.modifierFlags.contains(.command) { selectingChapters = true }
        #endif
        guard selectingChapters else { return false }
        if isSeries(url) {
            if !selectedChapters.isEmpty { prepareMerge(books.filter(selectedChapters.contains),into:url) }
        } else if !selectedChapters.insert(url).inserted { selectedChapters.remove(url) }
        return true
    }

    private func endSelection() {
        selectedChapters = []
        selectingChapters = false
    }

    @State private var undoRoot: URL?
    @State private var suggestions = [MergePlan]()
    @State private var scanning = false
    @State private var imported = [URL]()
    @AppStorage("merge.suggest") private var suggestMerge = true

    private func scanMerges() {
        suggestions = MergePlan.suggestions(folders(library))
        scanning = true
    }

    private func recommend(_ newBooks:[URL]) {
        guard suggestMerge,!newBooks.isEmpty else { return }
        let paths = Set(newBooks.map { $0.standardizedFileURL.path })
        let matches = MergePlan.suggestions(folders(library)).filter { group in
            group.sources.contains { paths.contains($0.standardizedFileURL.path) }
        }
        if var first = matches.first, matches.count == 1 {
            first.automatic = true
            mergePlan = first
        } else if !matches.isEmpty {
            suggestions = matches
            scanning = true
        }
    }

    private func merged(_ plan:MergePlan,_ root:URL) {
        endSelection()
        #if os(tvOS)
        browse = GalleryRoute()
        #endif
        navigate(nil)
        message = "已添加 \(plan.sources.count) 话到《" + bookTitle(root) + "》"
    }

    @ViewBuilder private func mergeActions(_ url:URL) -> some View {
        if url.deletingLastPathComponent().standardizedFileURL.path == library.standardizedFileURL.path && Profiles.primary {
            if isSeries(url) {
                Button("添加单话") {
                    var plan = MergePlan(seed:url,libraryItems:[],destination:url)
                    plan.sources = []
                    mergePlan = plan
                }
                if (try? MergePlan.history(url).isEmpty) == false {
                    Button("撤销上次合并") { undoRoot = url }
                }
            } else {
                Button("合并为漫画") { mergePlan = MergePlan(seed:url,libraryItems:folders(library)) }
                Menu("添加到已有漫画") {
                    ForEach(folders(library).filter(isSeries),id:\.self) { root in
                        Button(bookTitle(root)) { mergePlan = MergePlan(seed:url,libraryItems:[],destination:root) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func readAction(_ url: URL) -> some View {
        mergeActions(url)
        if parent != nil || !isSeries(url) {
            #if os(tvOS)
            let done = ReadingProgress.load(url)?.completed == true
            #else
            let done = records[url]?.completed == true
            #endif
            Button(done ? "标记为未读" : "标记为已读") {
                do {
                    try ReadingProgress.mark(url,completed:!done)
                    records[url] = ReadingProgress.load(url)
                    #if os(tvOS)
                    revision += 1
                    #endif
                } catch { message = error.localizedDescription }
            }
        }
    }

    @State private var books = [URL]()
    @State private var current: URL?
    @State private var handoff: PreparedChapter?
    @State private var switchedChapter = false
    #if os(tvOS)
    @StateObject private var playback = TVPlayback()
    @State private var browse = GalleryRoute()
    @State private var revision = 0
    #endif
    @State private var jump: PageMark?
    @State private var previousPosition: PageMark?
    @State private var previousFolder: URL?

    private func openChapter(_ target: URL, _ prepared: PreparedChapter?) {
        if let current, let position = ReadingProgress.load(current) {
            previousFolder = current
            previousPosition = PageMark(folder:current,page:position.page,fraction:position.fraction)
        }
        jump = nil
        switchedChapter = true
        handoff = prepared
        current = target
    }

    private func restoreChapter() {
        guard let previousFolder, let previousPosition else { return }
        jump = previousPosition
        handoff = nil
        switchedChapter = true
        current = previousFolder
        self.previousFolder = nil
        self.previousPosition = nil
    }
    @StateObject private var transfer = Transfer()
    @Environment(\.scenePhase) private var scenePhase
    @State private var editing: URL?
    @State private var renaming: URL?
    #if os(iOS)
    private let libraryInset: CGFloat = 12
    private let gridInset: CGFloat = 8
    private let gridGap: CGFloat = 16
    #else
    private let libraryInset: CGFloat = 28
    private let gridInset: CGFloat = 24
    private let gridGap: CGFloat = 40
    #endif
    #if os(tvOS)
    let tileWidth: CGFloat = 295
    let chapterWidth: CGFloat = 260
    #elseif os(iOS)
    let tileWidth: CGFloat = 120
    let chapterWidth: CGFloat = 110
    #else
    let tileWidth: CGFloat = 180
    let chapterWidth: CGFloat = 124
    #endif
    @State private var confirmUnpair = false
    @State private var showingInfo = false
    @State private var sharing = false
    @State private var syncing = false
    @State private var selected: URL?
    #if os(iOS)
    @State private var pickingFile = false
    @State private var importingFile = false
    @State private var importError: String?

    private func importDocument(_ url:URL) {
        guard url.isFileURL else { return }
        guard !importingFile && !transfer.busy else {
            importError = "请等当前导入或同步完成后再打开文件。"
            return
        }
        importingFile = true
        Task {
            defer { importingFile = false }
            do {
                let book = try await Task.detached(priority:.userInitiated) {
                    try DocumentImport.load(url)
                }.value
                if !transfer.busy {
                    sharing = false
                    current = nil
                    jump = nil
                    navigate(nil)
                }
                message = "已导入 " + bookTitle(book)
                recommend([book])
            } catch {
                importError = url.lastPathComponent + " · " + error.localizedDescription
            }
        }
    }
    #endif
    @State private var message = ""
    @AppStorage("chapterListMode") private var listMode = false
    private var listing: Bool { parent != nil && listMode }
    @State private var parent: URL?
    @State private var naming = false
    @State private var name = ""
    @State private var versions = [URL:Int]()
    #if os(tvOS) || os(iOS)
    @State private var draft = MangaInfo(title:"")
    @State private var editError = ""

    private func editTV(_ folder: URL) {
        draft = MangaInfo.read(folder) ?? MangaInfo(title:bookTitle(folder))
        editError = ""
        editing = folder
    }

    private func deleteTV(_ url: URL) {
        do {
            let container = url.deletingLastPathComponent()
            guard container.standardizedFileURL == library.standardizedFileURL ||
                (container.deletingLastPathComponent().standardizedFileURL == library.standardizedFileURL && isSeries(container)) else { return }
            let title = bookTitle(url)
            guard folders(container).contains(url) else { return }
            try fm.removeItem(at:url)
            UserDefaults.standard.removeObject(forKey:url.path)
            message = "已从设备图库移除 · " + title
            refresh()
        } catch { message = error.localizedDescription }
    }

    @ViewBuilder private func tvActions(_ url: URL) -> some View {
        let parent = isSeries(url.deletingLastPathComponent()) ? url.deletingLastPathComponent() : nil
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
        let chapter = editing.map { isSeries($0.deletingLastPathComponent()) } ?? false
        return VStack(spacing:16) {
            Text(chapter ? "重命名章节" : "编辑漫画信息").font(.title.bold())
            TextField(chapter ? "章节名称" : "漫画名称",text:$draft.title)
            if !chapter {
                TextField("作者",text:$draft.author)
                TextField("漫画译名",text:$draft.translation)
                #if os(tvOS)
                TextField("汉化组",text:Binding(get:{draft.group ?? ""},set:{draft.group = $0}))
                TextField("分类",text:Binding(get:{draft.genre ?? ""},set:{draft.genre = $0}))
                TextField("连载状态",text:Binding(get:{draft.publication ?? ""},set:{draft.publication = $0}))
                #endif
            }
            Text("仅修改设备图库，重新同步时可能被 Mac 端信息覆盖。").font(.caption)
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
        }.frame(maxWidth:940)
        #if os(tvOS)
        .onExitCommand { editing = nil }
        #else
        .padding().textFieldStyle(.roundedBorder).scrollOnPhone()
        #endif
    }
    #endif
    @State private var pendingDelete: URL?
    @State private var highlighted: URL?
    func refresh(changes: Set<String>? = nil) {
        #if os(tvOS)
        revision += 1
        #else
        let root = parent ?? library
        let next = orderedFolders(root)
        if next != books { books = next }
        let present = Set(next)
        var updated = changes == nil ? [:] : records.filter { present.contains($0.key) }
        var revisions = versions
        for url in next {
            if let changes {
                let path = url.resolvingSymlinksInPath().path
                guard changes.contains(where:{ $0 == path || $0.hasPrefix(path + "/") }) else { continue }
            }
            updated[url] = ReadingProgress.load(url)
            revisions[url,default:0] += 1
        }
        versions = revisions
        if updated != records { records = updated }
        if selected.map(books.contains) != true { selected = books.first }
        #endif
    }
    func navigate(_ url: URL?) {
        endSelection()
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
            if parent == nil { forgetCategoryLinks(url) }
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
        if urls.count == 1, let image = urls.first, !ImportDraft.formats.contains(image.pathExtension.lowercased()),
           (try? image.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true {
            guard let target else { message = "请把图片拖到指定漫画或章节上"; return true }
            Task {
                do {
                    try await Task.detached { try importCover(image, for: target) }.value
                    message = "封面已更新 · " + bookTitle(target)
                    refresh()
                } catch { message = "无法设置封面 · " + error.localizedDescription }
            }
            return true
        }
        let external = urls.filter { source in !books.contains { $0.path == source.path } }
        if !external.isEmpty {
            batch = ImportBatch(urls:external,destination:target.flatMap { isSeries($0) ? $0 : nil } ?? parent ?? library)
        }
        if parent == nil, let target, external.isEmpty {
            let local = books.filter { item in urls.contains { $0.path == item.path } }
            if let plan = MergePlan.dropped(local,onto:target) {
                mergePlan = plan
                return true
            }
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

            }
        }
        return !urls.isEmpty
    }
    func move(_ source: URL,to destination: URL) {
        do {
            _ = try finish(source,source.lastPathComponent,in:destination)
            if parent == nil { forgetCategoryLinks(source) }
            refresh()
        } catch { message = error.localizedDescription }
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
                        #if os(tvOS) || os(iOS)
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
                .scrollOnPhone()
                .onAppear { transfer.start() }
                #if os(iOS)
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
                .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
                #endif
                .onChange(of: scenePhase) { _,phase in
                    if phase == .background { transfer.stop(); sharing = false }
                }
                #if os(tvOS)
                .onExitCommand { sharing = false }
                #endif
                .onChange(of: transfer.received) { _,url in
                    if url != nil {
                        message = transfer.status
                        transfer.received = nil
                        sharing = false
                        refresh()
                    }
                }
                .onDisappear { transfer.stop() }
                #endif
            } else if let current {
                #if os(tvOS)
                Book(playback:playback,jump:jump,folder:current,initial:handoff,switched:switchedChapter,open:openChapter,restoreChapter:previousPosition == nil ? nil : restoreChapter,close:{ playback.reset(); handoff = nil; switchedChapter = false; jump = nil; previousPosition = nil; previousFolder = nil; self.current = nil }).id(current)
                #else
                Book(jump:jump,folder: current,initial:handoff,switched:switchedChapter,open:openChapter,restoreChapter:previousPosition == nil ? nil : restoreChapter) { handoff = nil; switchedChapter = false; jump = nil; previousPosition = nil; previousFolder = nil; self.current = nil }.id(current)
                #endif
            } else {
                #if os(macOS)
                NavigationSplitView(columnVisibility:$columns) {
                    sidebar
                } detail: {
                    libraryView
                }
                .onGeometryChange(for: Bool.self, of: { $0.size.width < 620 }) { narrow in
                    withAnimation(reduceMotion ? nil : .timingCurve(0.2,0.75,0.25,1,duration:0.26)) {
                        columns = narrow ? .detailOnly : .all
                    }
                }
                #else
                libraryView
                #endif
            }
        }.animation(reduceMotion ? nil : .easeInOut(duration:0.22),value:parent)
        .animation(reduceMotion ? nil : .easeInOut(duration:0.22),value:books)
        .animation(reduceMotion ? .easeOut(duration:0.12) : .easeInOut(duration:0.22),value:sharing)
        .animation(reduceMotion ? .easeOut(duration:0.12) : .easeInOut(duration:0.22),value:current)
        .frame(maxWidth: .infinity,maxHeight: .infinity).background(Color.black.ignoresSafeArea()).preferredColorScheme(.dark)
        #if os(iOS)
        .onOpenURL(perform:importDocument)
        .fileImporter(isPresented:$pickingFile,allowedContentTypes:
            (ImportDraft.formats + ImportDraft.images).compactMap { UTType(filenameExtension:$0) }) { result in
            do { importDocument(try result.get()) }
            catch { importError = error.localizedDescription }
        }
        .overlay {
            if importingFile {
                ProgressView("正在导入漫画…").padding(24).background(.regularMaterial,in:RoundedRectangle(cornerRadius:16))
            }
        }
        .alert("导入失败",isPresented:Binding(get:{ importError != nil },set:{ if !$0 { importError = nil } })) {
            Button("确定") { importError = nil }
        } message: { Text(importError ?? "") }
        #endif
    }

    private var libraryTitle: String {
        #if os(macOS)
        category?.name ?? "所有漫画"
        #else
        "MangaDex"
        #endif
    }

    private var visibleBooks: [URL] {
        #if os(macOS)
        if parent == nil, let category {
            return books.filter { category.folders.contains($0.lastPathComponent) }
        }
        #endif
        return books
    }

    private var libraryContent: some View {
        #if os(tvOS)
        Gallery(route:$browse,revision:revision,message:message,scan:scanMerges,open:{ folder,mark in
            jump = mark
            current = folder
        },receive:{ info in showingInfo = info; sharing = true },actions:{ url in
            AnyView(Group { readAction(url); tvActions(url) })
        }).id(profile)
        #else
        legacyLibrary
        #endif
    }

    private var libraryView: some View {
        libraryContent
        .sheet(item:$mergePlan) { plan in
            MergeEditor(plan:plan,items:orderedFolders(library),commit:merged)
        }
        .confirmationDialog(suggestions.isEmpty ? "没有找到同名的可合并单话" : "选择要整理的漫画",isPresented:$scanning,titleVisibility:.visible) {
            ForEach(suggestions) { plan in
                Button(plan.title + " · \(plan.sources.count) 话") { mergePlan = plan }
            }
            Button("取消",role:.cancel) {}
        }
        .alert("撤销上次合并？",isPresented:Binding(get:{undoRoot != nil},set:{ if !$0 { undoRoot = nil } }),presenting:undoRoot) { url in
            Button("取消",role:.cancel) {}
            Button("恢复独立单话") {
                do {
                    try MergePlan.undo(url)
                    navigate(nil)
                    message = "已恢复独立单话"
                } catch { message = error.localizedDescription }
            }
        } message: { url in Text("《" + bookTitle(url) + "》上次添加的单话将移回图库，保留阅读进度。") }
        #if !os(tvOS)
        .sheet(isPresented:$pad) { PadView() }
        #endif
        #if !os(macOS)
        .fullScreenCover(isPresented:Binding(get:{editing != nil},set:{if !$0 { editing = nil }})) { tvEditor }
        .alert("确认移除漫画或章节？",isPresented:Binding(get:{pendingDelete != nil},set:{if !$0 { pendingDelete = nil }}),
               presenting:pendingDelete) { url in
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) { deleteTV(url) }
        } message: { url in Text("从此设备删除「" + bookTitle(url) + "」及其内容。Mac 图库不受影响。") }
        #endif
    }

    private var legacyLibrary: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                if parent != nil {
                    Button { navigate(nil) } label: { Symbol("arrow_back","返回图库") }
                    Button { listMode.toggle() } label: {
                        Symbol(listMode ? "grid_view" : "view_list",listMode ? "切换到图片模式" : "切换到列表模式")
                    }
                }
                Text(parent.map(bookTitle) ?? libraryTitle).font(.title.bold()).lineLimit(1)
                    .help(parent.map(bookTitle) ?? libraryTitle)
                Spacer()
                #if os(macOS)
                Menu {
                    if parent == nil {
                        Button("新建漫画") { renaming = nil; name = ""; naming = true }
                        Button("选择单话合并") { selectingChapters = true }
                        Button("扫描可合并的单话",action:scanMerges)
                        Toggle("导入后推荐归类",isOn:$suggestMerge)
                        Divider()
                        Button("同步图库到设备") {
                            transfer.status = ""; syncing = true; sharing = true
                        }.disabled(books.isEmpty)
                    }
                    Button("发送到设备") {
                        transfer.status = ""; syncing = false; sharing = true
                    }.disabled(books.isEmpty)
                } label: {
                    Image(systemName:"ellipsis")
                        .accessibilityLabel("图库操作").help("图库操作")
                }
                Button {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true
                    p.canChooseFiles = true
                    p.allowedContentTypes = [.folder] + ImportDraft.formats.compactMap { UTType(filenameExtension:$0) }
                    p.allowsMultipleSelection = true
                    if p.runModal() == .OK { batch = ImportBatch(urls:p.urls,destination:parent ?? library) }
                } label: { Symbol("folder_open","导入文件夹、漫画压缩包或 PDF") }.keyboardShortcut("o")
                #else
                #if os(iOS)
                if parent == nil {
                    Menu {
                        Button("从文件导入") { pickingFile = true }
                        Button("选择单话合并") { selectingChapters = true }
                        Button("扫描可合并的单话",action:scanMerges)
                        Toggle("导入后推荐归类",isOn:$suggestMerge)
                    } label: {
                        Image(systemName:"folder.badge.plus").accessibilityLabel("导入与整理")
                    }.disabled(importingFile)
                }
                Button { pad = true } label: { Image(systemName:"appletvremote.gen3").accessibilityLabel("阅读遥控器") }
                #endif
                Button { showingInfo = false; sharing = true } label: { Symbol("download","接收漫画") }
                Button { showingInfo = true; sharing = true } label: {
                    Image(systemName:"info.circle").font(.title3).accessibilityLabel("设备信息")
                }
                #endif
            }
            #if os(tvOS)
            .focusSection()
            #endif
            if selectingChapters && parent == nil {
                HStack {
                    Button("取消",action:endSelection)
                    Spacer()
                    Text("已选 \(selectedChapters.count) 话")
                    Spacer()
                    Button("合并") { prepareMerge(books.filter(selectedChapters.contains)) }
                        .disabled(selectedChapters.isEmpty).buttonStyle(.borderedProminent).tint(.orange)
                }
            }
            if parent == nil {
                if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            } else {
                #if os(macOS)
                Text(message.isEmpty ? "拖入文件夹、漫画压缩包或 PDF · 拖图片到卡片换封面 · 右键管理" : message).foregroundStyle(.secondary)
                #elseif os(iOS)
                Text(message.isEmpty ? "长按管理漫画或章节" : message).font(.caption)
                #else
                Text(message.isEmpty ? "长按确定键管理漫画或章节" : message).font(.caption)
                #endif
            }
            if visibleBooks.isEmpty {
                #if os(macOS)
                Text(parent == nil && category != nil ? "从“所有漫画”拖动漫画到侧边栏的这个类型" : "拖入文件夹、漫画压缩包或 PDF 开始阅读").foregroundStyle(.secondary)
                #elseif os(iOS)
                Button("从文件导入漫画") { pickingFile = true }.disabled(importingFile)
                Text("支持 CBZ、ZIP、图片型 EPUB、PDF 和图片，也可以从 Mac 接收。")
                    .font(.callout).foregroundStyle(.secondary)
                #else
                Text("选择右上角的接收按钮，从 Mac 导入漫画").foregroundStyle(.secondary)
                #endif
            }
            ScrollViewReader { proxy in
                ScrollView {
                    if parent == nil {
                        ResumeShelf(roots:visibleBooks,revisions:versions) { current = $0 }
                    }
                    LazyVGrid(columns: listing ? [GridItem(.adaptive(minimum: chapterWidth), spacing: 10)] : [GridItem(.adaptive(minimum: tileWidth), spacing: gridGap)], spacing: listing ? 8 : gridGap) {
                        ForEach(visibleBooks,id: \.self) { url in
                            Button {
                                if chooseChapter(url) { return }
                                if isSeries(url) {
                                    #if os(tvOS)
                                    LibraryClicks.shared.play(entering:true)
                                    #endif
                                    navigate(url)
                                } else { current = url }
                            } label: {
                                Group {
                                    if listing {
                                        Text(bookTitle(url)).font(.headline)
                                            .lineLimit(1).minimumScaleFactor(0.85)
                                            .frame(maxWidth: .infinity).padding(.horizontal, 8).padding(.vertical, 12)
                                            .background(.white.opacity(0.08),in:RoundedRectangle(cornerRadius:10))
                                            .contentShape(Rectangle())
                                    } else { Cover(folder: url).id(url.path + "#\(versions[url,default:0])") }
                                }.overlay(alignment:.topTrailing) {
                                    if records[url]?.completed == true {
                                        Circle().fill(.red).frame(width:listing ? 10 : 15,height:listing ? 10 : 15)
                                            .overlay(Circle().stroke(.white,lineWidth:1)).padding(6)
                                            .allowsHitTesting(false).accessibilityLabel("已读")
                                    }
                                }
                            }
                            .id(url)
                            .focused($chapterFocus,equals:url)
                            .buttonStyle(LibraryButtonStyle(compact: listing))
                            .overlay(alignment:.topLeading) {
                                if selectingChapters && !isSeries(url) {
                                    Image(systemName:selectedChapters.contains(url) ? "checkmark.circle.fill" : "circle")
                                        .font(.title2).foregroundStyle(.orange).background(.black,in:Circle()).padding(6)
                                        .allowsHitTesting(false)
                                }
                            }
                            #if os(macOS)
                            .focusEffectDisabled()
                            .overlay {
                                if libraryKeySelection == url { RoundedRectangle(cornerRadius:12).strokeBorder(.orange,lineWidth:3).allowsHitTesting(false) }
                            }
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
                                readAction(url)
                                if parent == nil, let category {
                                    Button("从当前类型移除") {
                                        if let index = categories.firstIndex(where:{ $0.id == category.id }) {
                                            categories[index].folders.remove(url.lastPathComponent)
                                        }
                                    }
                                }
                                Button {
                                    let title = bookTitle(parent ?? url)
                                    NSPasteboard.general.clearContents()
                                    message = NSPasteboard.general.setString(title,forType:.string) ? "已复制漫画名称 · " + title : "复制失败"
                                } label: { Label("复制漫画名称",systemImage:"doc.on.doc") }
                                Button { editing = parent ?? url } label: { Label("编辑漫画信息",systemImage:"pencil") }
                                Divider()
                                Button("发送到设备") { selected = url; transfer.status = ""; syncing = false; sharing = true }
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
                            .contextMenu { readAction(url); tvActions(url) }
                            #if os(iOS)
                            .draggable("mangadex-chapter:"+url.lastPathComponent)
                            .dropDestination(for:String.self) { names,_ in
                                guard parent == nil else { return false }
                                let local = books.filter { names.contains("mangadex-chapter:"+$0.lastPathComponent) }
                                guard let plan = MergePlan.dropped(local,onto:url) else { return false }
                                mergePlan = plan
                                return true
                            }
                            #endif
                            #endif
                        }
                    }.padding(listing ? 6 : gridInset)
                }.id(listing)
                #if os(macOS)
                .onGeometryChange(for:CGFloat.self,of:{ $0.size.width }) { libraryGridWidth = $0 }
                .onChange(of:libraryKeySelection) { _, item in
                    if let item { proxy.scrollTo(item,anchor:.center) }
                }
                .background(ReadingInput(single:false,rtl:false,overlay:true,turn:{ _ in },key:handleLibraryKey))
                #endif
                .task(id:parent) {
                    await Task.yield()
                    #if os(macOS)
                    if parent == nil {
                        libraryKeySelection = visibleBooks.first
                        return
                    }
                    #endif
                    guard parent != nil, let first = books.first else { return }
                    let target = records.compactMapValues(\.readAt).max { $0.value < $1.value }?.key ?? first
                    proxy.scrollTo(target,anchor:.center)
                    try? await Task.sleep(for:.milliseconds(100))
                    if !Task.isCancelled {
                        #if os(macOS)
                        libraryKeySelection = target
                        #else
                        chapterFocus = target
                        #endif
                    }
                }
            }
            #if os(macOS)
            .id(activeCategory)
            .onExitCommand(perform: parent == nil && !selectingChapters ? nil : {
                if selectingChapters { endSelection() } else { navigate(nil) }
            })
            #endif
        }.padding(libraryInset).onAppear { refresh() }
        .onChange(of:scenePhase) { _,phase in
            if phase == .active { refresh() }
        }
        #if os(macOS)
        .sheet(isPresented:$findText) {
            MacLookup(roots:orderedFolders(library)) { folder,mark in
                findText = false; jump = mark; current = folder
            }
        }
        .sheet(item:$batch,onDismiss:{ recommend(imported); imported = [] }) { input in
            ImportPreview(batch:input) { text,urls in
                message = text
                if input.destination == library { imported += urls }
                refresh()
            }
        }
        .sheet(isPresented:$studio,onDismiss:{refresh()}) {
            Studio(roots:orderedFolders(library),categorize:{ urls,name in
                var values = categories
                if let i = values.firstIndex(where:{$0.name == name}) { values[i].folders.formUnion(urls.map(\.lastPathComponent)) }
                else { values.append(MangaCategory(id:UUID(),name:name,folders:Set(urls.map(\.lastPathComponent)))) }
                categories = values
            },read:{ url,mark in jump = mark; current = url })
        }
        .onChange(of:watcher.revision) { _,_ in refresh(changes:watcher.changes) }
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
                }.transition(reduceMotion ? .opacity : .offset(x:24).combined(with:.opacity))
            }
        }
        .animation(reduceMotion ? .easeOut(duration:0.12) : .easeOut(duration:0.23),value:editing)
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
        #endif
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
                #if !os(iOS)
                .opacity(active ? 1 : 0)
                #endif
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
                    var image = fm.fileExists(atPath:custom.id.path) ? ReaderCache.thumbnail(custom) : nil
                    let pages = series && image != nil ? (first:Page?.none,count:0) : ReaderCache.summary(chapters.first ?? folder)
                    if image == nil { image = pages.first.flatMap(ReaderCache.thumbnail) }
                    return (image,series ? "\(chapters.count) 话" : "\(pages.count) 页")
                }.value
                guard !Task.isCancelled else { return }
                (thumbnail,count) = result
                loaded = true
            }
    }
}

// The image keeps its full-size decode while the pager animates. The second
// GeometryReader receives exactly the space left by the controls, including their padding.
private struct ReadingViewport<Content: View, Pager: View>: View {
    @Binding var expanded: Bool
    let strip: Bool
    let pages: [Page]
    let spread: Spread
    let plan: PagePlan
    let layout: ReadingLayout
    let tone: Color
    @ViewBuilder let content: () -> Content
    @ViewBuilder let pager: (CGSize) -> Pager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var pagerAnimation: Animation {
        if reduceMotion { return .easeOut(duration:0.12) }
        return expanded
            ? .timingCurve(0.18,0.8,0.28,1,duration:0.32)
            : .timingCurve(0.4,0,0.7,1,duration:0.22)
    }

    var body: some View {
        GeometryReader { full in
            VStack(spacing:0) {
                GeometryReader { remaining in
                    let height = max(1,remaining.size.height)
                    let ratio = pages[spread.start..<spread.end].reduce(CGFloat.zero) { $0 + $1.ratio }
                    let width = layout.available(full.size.width,strip:false) - CGFloat(layout.gap * max(0,spread.end-spread.start-1))
                    let fitted = min(full.size.height,max(1,width)/max(0.001,ratio))
                    let scale = min(1,height/max(1,fitted))
                    Group {
                    #if os(tvOS)
                        content()
                            .frame(width:full.size.width,height:full.size.height)
                            .scaleEffect(strip ? 1 : scale)
                            .frame(width:remaining.size.width,height:height,alignment:strip ? .top : .center)
                            .clipped()
                            .allowsHitTesting(!strip || !expanded)
                    #else
                        ZStack {
                            content()
                                .frame(width:full.size.width,height:full.size.height)
                                .scaleEffect(strip ? 1 : scale)
                                .opacity(strip && expanded ? 0 : 1)
                                .allowsHitTesting(!strip || !expanded)
                            if strip && expanded {
                                // Keep the live scroll view mounted at its original size and offset.
                                PageSpread(pages:pages,spread:spread,plan:plan,layout:layout)
                                    .colorMultiply(tone)
                                    .frame(width:remaining.size.width,height:height)
                                    .contentShape(Rectangle())
                                    .onTapGesture { expanded = false }
                                    .transition(reduceMotion ? .opacity : .scale(scale:1.04).combined(with:.opacity))
                            }
                        }
                        .frame(width:remaining.size.width,height:height)
                    #endif
                    }
                    .animation(reduceMotion ? nil : pagerAnimation,value:expanded)
                }
                if expanded {
                    pager(full.size)
                        .transition(reduceMotion
                                    ? .opacity.animation(.easeOut(duration:0.12))
                                    : .offset(y:24).combined(with:.opacity))
                }
            }
            .frame(width:full.size.width,height:full.size.height)
            .animation(reduceMotion ? nil : pagerAnimation,value:expanded)
        }
    }
}

private struct ReadingThumbnails: View {
    let pages: [Page]
    let selection: ChapterSelection
    let spread: Spread
    let index: Int
    let compact: Bool
    let forwardRight: Bool
    let focused: FocusState<Int?>.Binding
    let select: (Int) -> Void

    private var thumbHeight: CGFloat { compact ? 64 : 110 }

    private func thumbnail(at page: Int) -> some View {
        Button { select(page) } label: {
            Picture(page:pages[page],small:true)
                .frame(width:compact ? 46 : 78,height:thumbHeight)
                .overlay {
                    Rectangle().stroke((spread.start..<spread.end).contains(page) ? .orange : .clear,lineWidth:4)
                }
        }
        #if os(tvOS)
        .buttonStyle(.card)
        .background(focused.wrappedValue == page ? Color.white.opacity(0.30) : .clear,
                    in:RoundedRectangle(cornerRadius:8))
        .accessibilityLabel("第\(selection.number(page)+1)页")
        #else
        .buttonStyle(.plain).buttonCursor()
        #if os(macOS)
        .overlay {
            if index == page {
                Rectangle().strokeBorder(.white,lineWidth:3).allowsHitTesting(false)
            }
        }
        #endif
        #endif
        .focused(focused,equals:page)
        .id(page)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing:14) {
                    ForEach(pages.indices,id:\.self) { page in thumbnail(at:page) }
                }.padding(12)
            }
            .frame(height:thumbHeight + (compact ? 24 : 35))
            .environment(\.layoutDirection,forwardRight ? .leftToRight : .rightToLeft)
            #if os(tvOS)
            .focusSection()
            #endif
            .onAppear {
                proxy.scrollTo(index,anchor:.center)
                #if os(iOS)
                focused.wrappedValue = index
                #endif
            }
            .onChange(of:index) { _,page in proxy.scrollTo(page,anchor:.center) }
        }
    }
}

// MARK: - Reading session

struct Book: View {
    #if os(tvOS)
    @ObservedObject var playback: TVPlayback
    #endif
    let jump: PageMark?
    @AppStorage(Profiles.key("tv.pageMarks")) private var marks = Data()
    let folder: URL
    let initial: PreparedChapter?
    let switched: Bool
    let open: (URL,PreparedChapter?) -> Void
    let restoreChapter: (() -> Void)?
    let close: () -> Void
    @State private var pages = [Page]()
    @State private var index = 0
    @State private var layout = ReadingLayout()
    @State private var layoutKey = ""
    @State private var originals = [Page]()
    @State private var selection = ChapterSelection()
    @State private var chapterRules = ChapterRules()
    @State private var prepared: PreparedChapter?
    @State private var prefetchFailed = false
    @State private var awaitingNext = false
    @State private var chapterNotice = ""
    @State private var applyingRules = false
    @State private var revision = 0
    @AppStorage(Profiles.key("chapters.seamless")) private var seamless = false
    @AppStorage(Profiles.key("chapters.preload")) private var preloadEnabled = true
    @AppStorage(Profiles.key("chapters.banner")) private var chapterBanner = true
    private var sourceIndex: Int { selection.number(index) }
    private var sourceLabel: String {
        (spread.start..<spread.end).map { String(selection.number($0)+1) }.joined(separator:"、")
    }
    private var chapterMode: String { seamless ? "无缝衔接" : automatic ? "倒计时 3 秒" : "手动确认" }
    @State private var plan = PagePlan([],ReadingLayout())
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settings = false
    @State private var status = ""
    @State private var appliedTrim = 0
    private var deviceLayoutDefault: ReadingLayout? {
        #if os(tvOS)
        return ReadingLayout()
        #elseif os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone ? ReadingLayout(mode:0) : nil
        #else
        return nil
        #endif
    }

    private var mode: Int { layout.mode }
    private var strip: Bool { plan.strip }
    private var forwardRight: Bool { strip || !layout.rtl }
    private var spread: Spread { plan.group(index) }
    private let modes = ReadingLayout.modes
    #if os(tvOS)
    @AppStorage(Profiles.key("tv.snap")) private var snap = false
    @AppStorage(Profiles.key("tv.guide")) private var guide = false
    @AppStorage(Profiles.key("tv.contrast")) private var contrast = 100
    @AppStorage(Profiles.key("tv.saturation")) private var saturation = 100
    @AppStorage(Profiles.key("tv.sharpness")) private var sharpness = 0
    @AppStorage(Profiles.key("tv.black")) private var blackPoint = 0
    @AppStorage(Profiles.key("tv.safeMargin")) private var margin = 0
    @AppStorage(Profiles.key("tv.adaptivePaper")) private var adaptivePaper = false
    @State private var edgePaper = Color.black
    private var picture: TVPicture {
        TVPicture(contrast:contrast,saturation:saturation,black:blackPoint,sharpness:sharpness)
    }
    private var pictureID: String { "\(contrast)-\(saturation)-\(blackPoint)-\(sharpness)" }
    private var edgePage: Page? {
        adaptivePaper && pages.indices.contains(index) ? pages[index] : nil
    }
    #endif
    private var paper: Color {
        #if os(tvOS)
        if adaptivePaper { return edgePaper }
        #endif
        switch layout.background {
        case 1: return Color(white:0.18)
        case 2: return Color(red:0.27,green:0.24,blue:0.21)
        default: return .black
        }
    }
    private func apply(_ value: ReadingLayout, inherit: Bool = false) {
        guard !layoutKey.isEmpty else { return }
        layout = value
        plan = PagePlan(originals,value)
        if inherit { UserDefaults.standard.removeObject(forKey:layoutKey); UserDefaults.standard.set(Date(),forKey:"modified."+layoutKey) }
        else { value.save(layoutKey) }
        status = inherit ? "已恢复全局默认" : "已保存到本作品"
    }
    private func chooseMode(_ value: Int) {
        var draft = layout
        draft.selectMode(value)
        apply(draft)
        if !settings { controls = false }
    }
    private func showSettings() {
        controls = false
        status = ""
        settingsSection = nil
        #if os(macOS)
        keyboardCategory = SettingsSection.allCases.first
        #endif
        settings = true
    }
    private func optionLabel(_ title:String,_ value:String) -> some View {
            HStack {
                Text(title)
                Spacer(minLength:4)
                Text(value).fontWeight(.semibold)
                Image(systemName:"chevron.right").font(.caption)
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal,14).padding(.vertical,10)
            .background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:10))
    }
    private func option(_ title: String, _ value: String, action: @escaping () -> Void) -> some View {
        Button(action:action) { optionLabel(title,value) }.buttonStyle(LibraryButtonStyle(compact:true))
    }
    private func toggle(_ title: String, _ path: WritableKeyPath<ReadingLayout,Bool>, _ labels: [String] = ["关闭","开启"]) -> some View {
        option(title,labels[layout[keyPath:path] ? 1 : 0]) {
            var draft = layout
            draft[keyPath:path].toggle()
            apply(draft)
        }
    }
    private func cycle(_ title: String, _ path: WritableKeyPath<ReadingLayout,Int>, _ labels: [String], values: [Int]? = nil) -> some View {
        let choices = values ?? Array(labels.indices)
        let at = choices.firstIndex(of:layout[keyPath:path]) ?? 0
        return option(title,labels[at]) {
            var draft = layout
            let next = choices[(at+1)%choices.count]
            if path == \.mode { draft.selectMode(next) }
            else { draft[keyPath:path] = next }
            if path == \.width { draft.macStripWidth = nil }
            apply(draft)
        }
    }

    private var automaticWidth: String {
        if strip, let width = layout.macStripWidth { return "\(Int(width)) pt" }
        return "自动"
    }
    private func modeTitle(_ value: Int) -> String {
        value == 4 && mode == 4 && strip ? "智能条漫" : modes[value]
    }

    private enum SettingsSection: String, CaseIterable {
        case reading = "阅读模式"
        #if os(tvOS)
        case scrolling = "滚动与操控"
        #endif
        case display = "画面显示"
        #if os(tvOS)
        case quality = "画质调整"
        #endif
        #if os(tvOS)
        case playback = "自动阅读"
        case remote = "遥控器按键"
        #endif
        case chapters = "连续追漫"
        case manage = "设置管理"
    }
    @State private var settingsSection: SettingsSection?
    @FocusState private var categoryFocus: SettingsSection?

    private func settingsSummary(_ section: SettingsSection) -> String {
        switch section {
        case .reading: return modeTitle(mode)
        #if os(tvOS)
        case .quality: return picture == TVPicture() ? "原图" : "自定义"
        case .display: return adaptivePaper ? "智能背景" : ReadingLayout.backgrounds[layout.background]
        #else
        case .display: return ReadingLayout.backgrounds[layout.background]
        #endif
        case .chapters: return chapterMode
        case .manage: return "排版默认值"
        #if os(tvOS)
        case .scrolling: return scrollStep.label
        case .playback: return strip ? "\(scrollSpeed) 点/秒" : "\(interval) 秒/页"
        case .remote: return buttons.isDefault ? "默认" : "已自定义"
        #endif
        }
    }
    private var settingsHint: String {
        if appliedTrim != layout.trim { return "正在分析页面边缘…" }
        if !status.isEmpty { return status }
        switch settingsSection {
        case .reading: return "排版自动保存到当前作品的所有章节"
        case .manage: return "全局默认仅包含排版，不改变其他作品的独立设置"
        case .chapters: return "跳页规则按作品保存，重新打开或切换章节时生效"
        #if os(tvOS)
        case .quality: return "当前档案 · 仅调整阅读画面，保留原图"
        case .scrolling: return "连续滚动时优先停在分格间隙，辅助线标记上一屏边界"
        case .remote: return "当前档案 · " + buttons.pagerKey.label + "打开分页器。返回键保持不变。"
        case .playback: return "可在分页器中开始或暂停自动阅读"
        case .display: return "图像排版按作品保存，亮度、暖色和页码按档案保存"
        #else
        case .display: return "画面设置自动保存到当前作品"
        #endif
        case nil: return "选择分类查看或调整选项"
        }
    }

    private func backFromPanel() {
        if settings, let section = settingsSection {
            status = ""
            settingsSection = nil
            categoryFocus = section
        } else { dismissPanel() }
    }

    @ViewBuilder private func settingsItems(_ section: SettingsSection) -> some View {
        switch section {
        case .reading:
            cycle("阅读模式",\.mode,modes.indices.map(modeTitle))
            toggle("阅读方向",\.rtl,["从左向右","从右向左"])
            toggle("首图单独显示",\.separateCover)
            toggle("横图独占",\.isolateWide)
            toggle("配对起点",\.shiftPairing,["正常","错开一页"])
        case .display:
            cycle("白边裁剪",\.trim,ReadingLayout.trims)
            cycle("页面间距",\.gap,ReadingLayout.gaps.map { "\($0) pt" },values:ReadingLayout.gaps)
            #if os(tvOS)
            option("智能背景",adaptivePaper ? "开启" : "关闭") { adaptivePaper.toggle() }
            if !adaptivePaper { cycle("背景颜色",\.background,ReadingLayout.backgrounds) }
            option("上下安全边距","\(margin) pt") { margin = nextValue(margin,[0,12,24,36,48,60]) }
            #else
            cycle("背景颜色",\.background,ReadingLayout.backgrounds)
            #endif
            Menu {
                ForEach(ReadingLayout.widths,id:\.self) { value in
                    Button {
                        var draft = layout
                        draft.width = value
                        draft.macStripWidth = nil
                        apply(draft)
                    } label: {
                        let label = value == 0 ? "自动" : "\(value)%"
                        if value == layout.width { Label(label,systemImage:"checkmark") }
                        else { Text(label) }
                    }
                }
            } label: {
                optionLabel("图像宽度",layout.width == 0 ? automaticWidth : "\(layout.width)%")
            }
            #if os(tvOS)
            .buttonStyle(LibraryButtonStyle(compact:true))
            #elseif os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            #if os(tvOS)
            option("纸张亮度","\(brightness)%") { brightness = nextValue(brightness,[100,85,70,55]) }
            option("暖色纸张",warm ? "开启" : "关闭") { warm.toggle() }
            option("阅读页码",hideNumber ? "隐藏" : "显示") { hideNumber.toggle() }
            #endif
        case .chapters: chapterSettings
        case .manage:
            option("设为全局默认","") {
                layout.save(ReadingLayout.defaultKey)
                status = "已设为全局默认"
            }
            option("恢复默认设置","") {
                apply(ReadingLayout.load(ReadingLayout.defaultKey,fallback:deviceLayoutDefault),inherit:true)
            }
        #if os(tvOS)
        case .quality:
            option("对比度","\(contrast)%") { contrast = nextValue(contrast,[80,90,100,110,120,130]) }
            option("黑位","\(blackPoint)%") { blackPoint = nextValue(blackPoint,[0,1,2,3,4,5]) }
            option("锐度","\(sharpness)%") { sharpness = nextValue(sharpness,[0,15,30,45,60]) }
            option("饱和度","\(saturation)%") { saturation = nextValue(saturation,[0,50,80,90,100,110,120,140]) }
            option("恢复原图画质","") {
                contrast = 100
                blackPoint = 0
                sharpness = 0
                saturation = 100
            }
        case .scrolling: scrollSettings
        case .playback: playbackSettings
        case .remote: remoteSettings
        #endif
        }
    }

    private func changeRules(_ update:(inout ChapterRules)->Void) {
        var draft = chapterRules
        update(&draft)
        chapterRules = draft
        draft.save(layoutKey)
        prepared = nil
        status = "已保存到本作品 · 可立即应用，或下次打开生效"
    }

    private func markRepeat() async {
        guard selection.source.indices.contains(sourceIndex) else { return }
        let page = selection.source[sourceIndex]
        applyingRules = true
        defer { applyingRules = false }
        let signature = await Task.detached { ChapterRules.signature(page) }.value
        guard let signature else { status = "当前页尚未下载，无法标记"; return }
        let removing = chapterRules.repeated.contains(signature)
        changeRules { rules in
            if removing { rules.repeated.remove(signature) } else { rules.repeated.insert(signature) }
        }
        status = removing ? "已取消此页标记" : "已标记原第\(sourceIndex+1)页 · 只跳过文件完全相同的页面"
    }

    @ViewBuilder private var chapterSettings: some View {
        option("章末行为",chapterMode) {
            if seamless { seamless = false; automatic = false }
            else if automatic { seamless = true; automatic = false }
            else { automatic = true }
            status = "当前档案 · " + chapterMode
        }
        option("80% 预加载",preloadEnabled ? "开启" : "关闭") {
            preloadEnabled.toggle()
            status = "只提前准备下一话的起始画面，不写入阅读进度"
        }
        option("切换时显示话名",chapterBanner ? "开启" : "关闭") { chapterBanner.toggle() }
        Text("本作品 · 跳过页面").font(.caption).foregroundStyle(.secondary)
        option("跳过片头","\(chapterRules.leading) 页") {
            changeRules { $0.leading = ($0.leading+1)%11 }
        }
        option("跳过片尾","\(chapterRules.trailing) 页") {
            changeRules { $0.trailing = ($0.trailing+1)%11 }
        }
        option("标记或取消重复页","原第\(sourceIndex+1)页") {
            Task { await markRepeat() }
        }.disabled(applyingRules)
        if !chapterRules.repeated.isEmpty {
            option("清除重复页标记","\(chapterRules.repeated.count) 项") { changeRules { $0.repeated.removeAll() } }
        }
        option("立即应用跳页规则","") { Task { await refreshSelection() } }.disabled(applyingRules)
        if chapterRules != ChapterRules() {
            option("本话临时显示全部","") { Task { await refreshSelection(showAll:true) } }.disabled(applyingRules)
        }
    }

    private var settingsPanel: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                if settingsSection != nil {
                    Button(action:backFromPanel) {
                        Image(systemName:"chevron.left").accessibilityLabel("返回分类")
                    }
                }
                Text(settingsSection?.rawValue ?? "阅读设置").font(.title2.bold())
                    .lineLimit(1).minimumScaleFactor(0.7)
                Spacer()
                Button("完成",action:dismissPanel)
            }
            Text(bookTitle(isSeries(folder.deletingLastPathComponent()) ? folder.deletingLastPathComponent() : folder))
                .lineLimit(1).foregroundStyle(.secondary)
            if settingsSection == .reading || settingsSection == .display || settingsSection == .manage {
                Text(layoutKey.isEmpty || UserDefaults.standard.data(forKey:layoutKey) == nil
                     ? "排版 · 沿用全局默认" : "排版 · 本作品自定义")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing:12) {
                    if let section = settingsSection {
                        settingsItems(section)
                    } else {
                        ForEach(SettingsSection.allCases,id:\.self) { section in
                            option(section.rawValue,settingsSummary(section)) {
                                status = ""
                                settingsSection = section
                            }.focused($categoryFocus,equals:section)
                            #if os(macOS)
                            .overlay {
                                if keyboardCategory == section {
                                    RoundedRectangle(cornerRadius:10).strokeBorder(.orange,lineWidth:2).allowsHitTesting(false)
                                }
                            }
                            #endif
                        }
                    }
                }.padding(12)
            }.id(settingsSection)
            Text(settingsHint).font(.caption).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
        }.font(.callout).padding(22)
            .background(Color(white:0.105),in:RoundedRectangle(cornerRadius:20))
    }

    private var settingsView: some View {
        let visible = settings && !zooming && !awaitingNext
        return ZStack {
            if visible {
                Color.black.opacity(0.99).ignoresSafeArea()
                    .transition(.opacity)
            }
            GeometryReader { box in
                HStack(spacing:18) {
                    if box.size.width > 600 {
                        ZStack {
                            if visible {
                                VStack(spacing:14) {
                                    PageSpread(pages:pages,spread:spread,plan:plan,layout:layout)
                                        .colorMultiply(tone).background(paper).clipShape(RoundedRectangle(cornerRadius:12))
                                    Text("预览 · " + (strip ? "连续滚动" : modes[mode]) + (hideNumber ? "" : " · 第" + sourceLabel + "页"))
                                        .font(.callout)
                                }.transition(.opacity)
                            }
                        }.frame(maxWidth:.infinity,maxHeight:.infinity)
                    }
                    ZStack {
                        if visible {
                            settingsPanel.transition(reduceMotion ? .opacity : .move(edge:.trailing).combined(with:.opacity))
                        }
                    }.frame(width:min(box.size.width,settingsWidth))
                }.frame(width:box.size.width,height:box.size.height)
            }.padding(20)
        }
        .allowsHitTesting(visible)
        .animation(reduceMotion ? .easeOut(duration:0.14) : .easeInOut(duration:0.27),value:visible)
        #if os(macOS)
        .onExitCommand(perform:visible ? backFromPanel : nil)
        #endif
    }
    #if os(tvOS)
    private let settingsWidth: CGFloat = 620
    #else
    private let settingsWidth: CGFloat = 310
    #endif
    #if os(tvOS)
    @AppStorage(Profiles.key("tv.interval")) private var interval = 8
    @AppStorage(Profiles.key("tv.touchSensitivity")) private var sensitivity = 100
    @AppStorage(Profiles.key("tv.touchInertia")) private var inertia = 28
    @AppStorage(Profiles.key("tv.keyAnimation")) private var keyAnimation = TVScrollOptions.Animation.normal
    @AppStorage(Profiles.key("tv.holdRate")) private var holdRate = 100
    private var scrollOptions: TVScrollOptions {
        TVScrollOptions(sensitivity:sensitivity,inertia:inertia,animation:keyAnimation,holdRate:holdRate,
                        snap:snap,guide:guide,picture:picture)
    }
    @AppStorage(Profiles.key("tv.scrollStep")) private var scrollStep = TVScrollStep.standard
    @AppStorage(Profiles.key("tv.scrollSpeed")) private var scrollSpeed = 60
    @AppStorage(Profiles.key("tv.brightness")) private var brightness = 100
    @AppStorage(Profiles.key("tv.warm")) private var warm = false
    @AppStorage(Profiles.key("tv.hideNumber")) private var hideNumber = false
    @State private var special:String?
    @State private var partner:URL?
    @State private var alternatives = [URL]()
    @State private var meter = ReadingMeter()
    @AppStorage(Profiles.key("scenes")) private var scenes = Data()
    @State private var zoomPage: Int?
    @State private var level = 1
    @State private var panOffset = CGSize.zero
    private var playing: Bool {
        playback.running && loaded && !pages.isEmpty && phase == .active && !blocked && !controls && saveError == nil
    }
    private var tone: Color {
        let white = Double(brightness)/100
        return Color(red:white,green:white*(warm ? 0.91 : 1),blue:white*(warm ? 0.76 : 1))
    }
    private func nextValue(_ value:Int, _ list:[Int]) -> Int {
        list[((list.firstIndex(of:value) ?? -1)+1)%list.count]
    }
    @AppStorage(Profiles.key("tv.buttons.v1")) private var buttonData = Data()
    @State private var shortcutNotice = ""
    private var buttons: ReadingButtons { ReadingButtons(buttonData) }

    private func bind(_ key:ReadingButtons.Key, to action:ReadingButtons.Action) {
        var updated = buttons
        updated[key] = action
        buttonData = updated.encoded
        status = "已保存 · " + updated.pagerKey.label + "打开分页器"
    }
    private func resetButtons() {
        buttonData = Data()
        status = "已恢复默认按键 · 单击确认打开分页器"
    }
    @ViewBuilder private var remoteSettings: some View {
        let mapping = buttons
        ForEach(ReadingButtons.Key.allCases,id:\.self) { key in
            Menu {
                ForEach(key.choices,id:\.self) { action in
                    Button { bind(key,to:action) } label: {
                        if mapping[key] == action { Label(action.label,systemImage:"checkmark") }
                        else { Text(action.label) }
                    }
                }
            } label: {
                optionLabel(key.label,mapping[key].label)
            }.buttonStyle(LibraryButtonStyle(compact:true))
        }
        option("恢复默认按键","") { resetButtons() }
        Text("连续滚动时，长按上下键始终滚动。默认轻按上下键滚动，分页时上键打开目录或设置，下键打开分页器。")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func shortcut(_ command:ReadingButtons.Action) {
        if command == .play { handle(.play); return }
        playback.stop()
        switch command {
        case .pager: controls = true
        case .zoom: zoom(index)
        case .settings: showSettings()
        case .directory: showDirectory()
        case .bookmark:
            let mark = PageMark(folder:folder,page:sourceIndex,fraction:session.progress.fraction)
            marks = mark.toggle(in:marks)
            PersonalState.touch(mark.root)
            shortcutNotice = mark.exists(in:marks) ? "已添加书签" : "已移除书签"
        case .scene:
            guard folder.path.hasPrefix(library.path+"/") else {
                shortcutNotice = "请先下载到本机再收藏名场面"
                return
            }
            let scene = highlight()
            scenes = scene.toggle(scenes)
            shortcutNotice = SavedScene.list(scenes).contains(where:{$0.id == scene.id}) ? "已收藏名场面" : "已移除名场面"
        case .panel: showExtra("分镜")
        case .mode:
            chooseMode((mode+1)%modes.count)
            shortcutNotice = modeTitle(mode)
        case .previous: turn(-1)
        case .next: turn(1)
        case .previousChapter,.nextChapter:
            guard let chapter = command == .previousChapter ? previous : next else {
                shortcutNotice = command == .previousChapter ? "已经是第一话" : "已经是最后一话"
                return
            }
            switchTo(chapter)
        case .narrow,.widen:
            var draft = layout
            let width = layout.width == 0 ? (strip ? 66 : 100) : layout.width
            let values = ReadingLayout.widths.filter { $0 > 0 }
            let target = command == .narrow ? values.last(where:{$0 < width}) : values.first(where:{$0 > width})
            if let target {
                draft.width = target
                draft.macStripWidth = nil
                apply(draft)
            }
            shortcutNotice = "图像宽度 \(target ?? width)%"
        case .vertical,.turn,.rapid,.off,.play: break
        }
    }

    @ViewBuilder private var scrollSettings: some View {
        option("上下键滚动距离",scrollStep.label) {
            let steps = TVScrollStep.allCases
            let current = steps.firstIndex(of:scrollStep) ?? 0
            scrollStep = steps[(current+1)%steps.count]
        }
        option("按键滚动动画",keyAnimation.label) {
            let speeds = TVScrollOptions.Animation.allCases
            keyAnimation = speeds[(keyAnimation.rawValue+1)%speeds.count]
        }
        option("长按滚动速度","\(holdRate)% 屏高/秒") { holdRate = nextValue(holdRate,TVScrollOptions.holdRates) }
        option("触控板灵敏度","\(sensitivity)%") { sensitivity = nextValue(sensitivity,TVScrollOptions.sensitivities) }
        option("滑动惯性上限",inertia < 0 ? "不限" : inertia == 0 ? "关闭" : "\(inertia)% 屏高") {
            inertia = nextValue(inertia,TVScrollOptions.limits)
        }
        option("智能停靠",snap ? "开启" : "关闭") { snap.toggle() }
        option("阅读位置辅助线",guide ? "开启" : "关闭") { guide.toggle() }
        option("恢复滚动默认值","") {
            snap = false
            guide = false
            scrollStep = .standard
            let defaults = TVScrollOptions()
            sensitivity = defaults.sensitivity
            inertia = defaults.inertia
            keyAnimation = defaults.animation
            holdRate = defaults.holdRate
        }
    }
    @ViewBuilder private var playbackSettings: some View {
        option("翻页间隔","\(interval) 秒") { interval = nextValue(interval,[3,5,8,12,20]) }
        option("自动滚动速度","\(scrollSpeed) 点/秒") { scrollSpeed = nextValue(scrollSpeed,[35,60,90,140]) }
        option("睡眠定时",playback.deadline.map { $0.formatted(date:.omitted,time:.shortened) + " 停止" } ?? "关闭") {
            let minutes = nextValue(playback.minutes,[0,15,30,60])
            playback.minutes = minutes
            playback.deadline = minutes == 0 ? nil : Date().addingTimeInterval(Double(minutes*60))
        }
    }
    private func zoom(_ page:Int) {
        playback.stop()
        controls = false
        panOffset = .zero
        level = 1
        zoomPage = page
    }
    private func handle(_ action:RemoteAction, viewport:CGSize = .zero) {
        guard pages.indices.contains(index), phase == .active else { return }
        if let page = zoomPage {
            var delta = CGSize.zero
            switch action {
            case .double: zoomPage = nil; return
            case .hold: zoomPage = nil; showSettings(); return
            case .select: level = (level+1)%Magnifier.levels.count
            case .drag(let movement): delta = movement
            case .move(let arrow,_):
                switch arrow {
                case .leftArrow: delta.width = viewport.width*0.2
                case .rightArrow: delta.width = -viewport.width*0.2
                case .upArrow: delta.height = viewport.height*0.2
                default: delta.height = -viewport.height*0.2
                }
            default: return
            }
            panOffset = Magnifier.offset(panOffset,delta:delta,ratio:pages[page].ratio,
                                         viewport:viewport,zoom:Magnifier.levels[level])
            return
        }
        guard !blocked else { return }
        if case .shortcut(let command) = action {
            if !controls { shortcut(command) }
            return
        }
        if case .play = action {
            controls = false
            playback.expired = false
            playback.running.toggle()
            return
        }
        playback.stop()
        guard !controls else { return }
        switch action {
        case .select: controls = true
        case .double: zoom(index)
        case .hold: showSettings()
        case .move(let direction,let repeating):
            switch direction {
            case .upArrow: if trail.chapters.count > 1 { showDirectory() } else { showSettings() }
            case .downArrow: controls = true
            default:
                let forward = (direction == .rightArrow) == forwardRight
                if !repeating || !forward || !(strip ? atBottom : spread.end == pages.count) {
                    turn(forward ? 1 : -1)
                }
            }
        default: break
        }
    }
    private func zoomTitle(_ page:Int) -> String {
        if !hideNumber { return "放大第\(selection.number(page)+1)页" }
        let count = spread.end-spread.start
        if count == 1 { return "放大当前页" }
        let slot = layout.rtl ? spread.end-1-page : page-spread.start
        return slot == 0 ? "放大左页" : slot == count-1 ? "放大右页" : "放大中页"
    }
    private func highlight() -> SavedScene {
        let root = folder.deletingLastPathComponent()
        return SavedScene(mark:PageMark(folder:folder,page:sourceIndex,fraction:session.progress.fraction),
            rect:CGRect(x:0,y:0,width:1,height:1),title:bookTitle(isSeries(root) ? root : folder),label:bookTitle(folder)+" · 第\(sourceIndex+1)页")
    }
    private var visibleIndices:[Int] {
        if strip || special != nil { return [sourceIndex] }
        return (spread.start..<spread.end).map(selection.number)
    }
    private var partnerKey:String { "bilingual."+layoutKey }
    private func counterpart(in root:URL) -> URL? {
        guard fm.fileExists(atPath:root.path) else { return nil }
        let targets = isSeries(root) ? orderedFolders(root) : [root]
        if let same = targets.first(where:{$0.lastPathComponent == folder.lastPathComponent}) { return same }
        let ordinal = trail.chapters.firstIndex(of:folder) ?? 0
        return targets.indices.contains(ordinal) ? targets[ordinal] : nil
    }
    private func showExtra(_ name:String) {
        playback.stop()
        controls = false
        special = name
    }
    private func phone(_ command:PadCommand) {
        guard special == nil,phase == .active,loaded,!pages.isEmpty else { return }
        if command == .back {
            if blocked { backFromPanel() } else if controls { controls = false } else { close() }
            return
        }
        if zooming && command == .zoom { zoomPage = nil;return }
        guard !blocked else { return }
        if command != .play { playback.stop() }
        switch command {
        case .menu: controls.toggle()
        case .play: handle(.play)
        case .next: controls = false;turn(1)
        case .previous: controls = false;turn(-1)
        case .zoom: zoom(index)
        case .scene: if folder.path.hasPrefix(library.path+"/") { scenes = highlight().toggle(scenes) }
        case .panel: showExtra("分镜")
        case .language: if partner != nil { showExtra("双语") } else { controls = true }
        case .back:break
        }
    }
    private var toolsMenu:some View {
        Menu("更多") {
            modeMenu
            Button("阅读设置",action:showSettings)
            ForEach(spread.start..<spread.end,id:\.self) { page in
                Button(zoomTitle(page)) { zoom(page) }
            }
            Button("自动阅读") { handle(.play) }
            Divider()
            Button("智能分镜") { showExtra("分镜") }
            if folder.path.hasPrefix(library.path+"/") {
                let scene = highlight()
                Button(SavedScene.list(scenes).contains(where:{$0.id == scene.id}) ? "取消收藏此页" : "收藏名场面") { scenes = scene.toggle(scenes) }
            }
            if partner != nil { Button("切换版本") { showExtra("双语") } }
            Menu("选择双语对照版本") {
                if UserDefaults.standard.string(forKey:partnerKey) != nil {
                    Button("取消配对") {
                        partner = nil
                        UserDefaults.standard.removeObject(forKey:partnerKey)
                    }
                }
                ForEach(alternatives,id:\.self) { root in
                    Button(bookTitle(root)) {
                        guard let target = counterpart(in:root) else { return }
                        UserDefaults.standard.set(root.lastPathComponent,forKey:partnerKey)
                        partner = target
                        showExtra("双语")
                    }.disabled(counterpart(in:root) == nil)
                }
            }
        }.task {
            let current = folder
            alternatives = await Task.detached {
                folders(library).filter{$0 != current && $0 != current.deletingLastPathComponent()}
            }.value
        }
    }
    private var tvReadingBar: some View {
        HStack(spacing: 24) {
            Button("图库",action:close)
            chapterBar(compact:true)
            Spacer(minLength: 0)
            if !hideNumber { Text("\(sourceLabel) / \(selection.source.count)").monospacedDigit() }
            let mark = PageMark(folder:folder,page:sourceIndex,fraction:session.progress.fraction)
            Button {
                marks = mark.toggle(in:marks); PersonalState.touch(mark.root)
            } label: {
                Image(systemName:mark.exists(in:marks) ? "bookmark.fill" : "bookmark")
            }.accessibilityLabel(mark.exists(in:marks) ? "取消书签" : "添加书签")
            toolsMenu
            Button("收起") { controls = false }
        }.font(.callout).focusSection()
    }
    @ViewBuilder private var tvOverlay: some View {
        if let page = zoomPage {
            GeometryReader { box in
                MagnifiedPage(page:pages[page],position:selection.number(page),zoom:Magnifier.levels[level],
                              offset:panOffset,tone:tone,hideNumber:hideNumber)
                    .overlay { RemoteSurface(magnified:true) { handle($0,viewport:box.size) } }
            }
        } else if !shortcutNotice.isEmpty && !blocked && !controls && !playing {
            Text(shortcutNotice).font(.caption).padding(14)
                .background(.black.opacity(0.8),in:Capsule()).allowsHitTesting(false)
                .task(id:shortcutNotice) {
                    do { try await Task.sleep(for:.seconds(1.2)) } catch { return }
                    shortcutNotice = ""
                }
        } else if playing || playback.expired {
            Text(playback.expired ? "定时结束 · 已停止自动阅读" :
                 strip ? "自动滚动 · \(scrollSpeed) 点/秒" : "自动翻页 · \(interval) 秒")
                .font(.caption).padding(12).background(.black.opacity(0.8),in:Capsule())
                .allowsHitTesting(false)
                .task(id:playback.expired) {
                    guard playback.expired else { return }
                    do { try await Task.sleep(for:.seconds(3)) } catch { return }
                    playback.expired = false
                }
        }
    }
    private func autoFlip() async {
        while playing && !strip && !Task.isCancelled {
            do { try await Task.sleep(for:.seconds(interval)) } catch { return }
            guard playing, !Task.isCancelled else { return }
            turn(1)
        }
    }
    private func sleepTimer() async {
        guard let deadline = playback.deadline else { return }
        do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
        guard !Task.isCancelled, playback.deadline == deadline else { return }
        playback.expire()
        confirming = false
        save()
    }
    #endif
    private var modeMenu: some View {
        Menu {
            ForEach([4,1,2,3,0],id: \.self) { value in
                Button { chooseMode(value) } label: {
                    if mode == value { Label(modeTitle(value),systemImage:"checkmark") }
                    else { Text(modes[value]) }
                }
            }
        } label: { Text(modeTitle(mode)) }.buttonCursor()
    }

    @State private var controls = false
    @FocusState private var focused: Int?
    @State private var loaded = false
    @Environment(\.scenePhase) private var phase
    @State private var session = ReadingSession()
    @State private var confirming = false
    @State private var atBottom = false
    #if os(tvOS)
    private var zooming: Bool { zoomPage != nil || special != nil }
    #else
    private var zooming: Bool { false }
    private var tone: Color { .white }
    private var hideNumber: Bool { false }
    #endif
    @State private var saveError: String?

    private func save() {
        guard loaded, !pages.isEmpty else { return }
        session.cancelPending()
        saveError = nil
        do { try session.progress.save(folder) }
        catch { saveError = error.localizedDescription }
    }

    @State private var trail = ReadingTrail([])
    @State private var directory = false
    @State private var unreadOnly = false
    @State private var beforeJump: PageMark?
    #if os(macOS)
    @State private var windowIsFullScreen = false
    @State private var keyboardCategory: SettingsSection?
    @State private var keyboardChapter: URL?
    @State private var keyboardScroll: (id: UUID, direction: Int)?
    #endif

    private func jumpWithinChapter(to page: Int, fraction: CGFloat = 0, rememberPosition: Bool = true) {
        guard pages.indices.contains(page) else { return }
        let target = selection.number(page)
        guard target != sourceIndex || fraction != session.progress.fraction else { return }
        if rememberPosition {
            beforeJump = PageMark(folder:folder,page:sourceIndex,fraction:session.progress.fraction)
        }
        session.progress.page = target
        session.progress.fraction = fraction
        session.progress.readAt = Date()
        index = page
        if strip { revision += 1 }
        save()
    }

    private func returnBeforeJump() {
        guard let mark = beforeJump else {
            save()
            if saveError == nil { restoreChapter?() }
            return
        }
        jumpWithinChapter(to:selection.position(mark.page),fraction:mark.fraction)
        beforeJump = nil
        controls = false
    }
    @State private var seconds = 3
    @State private var interrupted = false
    @AppStorage(Profiles.key("advanceAutomatically")) private var automatic = true
    @FocusState private var activeChapter: URL?
    @FocusState private var primary: Bool
    @Environment(\.displayScale) private var displayScale
    private var nearEnd: Bool {
        loaded && ChapterSelection.shouldPreload(end:spread.end,count:pages.count)
    }
    private var previous: URL? { trail.neighbor(folder,-1) }
    private var next: URL? { trail.neighbor(folder,1) }
    private var blocked: Bool { directory || confirming || settings || zooming || awaitingNext }
    private var seriesTitle: String { bookTitle(folder.deletingLastPathComponent()) }
    private var completion: String {
        let total = trail.chapters.count
        return "已读 \(trail.completed) / \(total) 话 · \(trail.completed * 100 / max(1,total))%"
    }

    private func switchTo(_ chapter: URL) {
        guard chapter != folder else { dismissPanel(); return }
        save()
        guard saveError == nil else { return }
        confirming = false
        directory = false
        open(chapter,prepared?.folder == chapter ? prepared : nil)
    }

    private func dismissPanel() {
        awaitingNext = false
        #if os(tvOS)
        playback.stop()
        zoomPage = nil
        #endif
        settings = false
        directory = false
        confirming = false
        controls = false
        focused = strip ? nil : -1
    }

    private func showDirectory() {
        #if os(tvOS)
        playback.stop()
        #endif
        confirming = false
        controls = false
        directory = true
    }

    private func markEarlier() {
        do { try trail.markEarlier(than:folder) }
        catch { saveError = error.localizedDescription }
        trail = ReadingTrail(trail.chapters)
    }

    @ViewBuilder private func chapterBar(compact: Bool) -> some View {
        if trail.chapters.count > 1 {
            HStack(spacing:compact ? 8 : 22) {
                Button("上一话") { if let previous { switchTo(previous) } }.disabled(previous == nil)
                Button("章节目录",action:showDirectory)
                Button("下一话") { if let next { switchTo(next) } }.disabled(next == nil)
                Spacer()
                if !compact {
                    Text(bookTitle(folder)).lineLimit(1).truncationMode(.head)
                    Text(completion).foregroundStyle(.secondary)
                }
            }.font(.callout)
        }
    }

    private var directoryChapters: [URL] {
        trail.chapters.filter { !unreadOnly || trail.records[$0]?.completed != true }
    }

    private var directoryPanel: some View {
        VStack(alignment:.leading,spacing:20) {
            HStack {
                Text(seriesTitle).font(.title2.bold()).lineLimit(1)
                Spacer()
                Text(completion).foregroundStyle(.secondary)
            }
            ProgressView(value:Double(trail.completed),total:Double(max(1,trail.chapters.count))).tint(.orange)
            HStack(spacing:24) {
                Button("返回阅读",action:dismissPanel)
                Button(unreadOnly ? "显示全部" : "只看未读") { unreadOnly.toggle() }
                if let unread = trail.firstUnread {
                    Button("首个未读") { switchTo(unread) }
                }
                if previous != nil {
                    Button("此前全部标为已读",action:markEarlier)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:tileSize),spacing:22)],spacing:24) {
                        ForEach(directoryChapters,id:\.self) { url in
                            Button { switchTo(url) } label: {
                                HStack {
                                    Text(bookTitle(url)).lineLimit(1).minimumScaleFactor(0.65).truncationMode(.head)
                                    Spacer(minLength:2)
                                    if url == folder { Image(systemName:"book.fill").font(.caption) }
                                    if trail.records[url]?.completed == true { Image(systemName:"checkmark.circle.fill") }
                                }.padding(14).frame(maxWidth:.infinity)
                                .background(url == folder ? Color.orange.opacity(0.42) : .white.opacity(0.1),in:RoundedRectangle(cornerRadius:10))
                            }
                            .buttonStyle(LibraryButtonStyle(compact:true))
                            .focused($activeChapter,equals:url).id(url)
                            #if os(macOS)
                            .overlay {
                                if keyboardChapter == url {
                                    RoundedRectangle(cornerRadius:10).strokeBorder(.orange,lineWidth:2).allowsHitTesting(false)
                                }
                            }
                            #endif
                        }
                    }.padding(18)
                }
                .task {
                    proxy.scrollTo(folder,anchor:.center)
                    try? await Task.sleep(for:.milliseconds(140))
                    if !Task.isCancelled { activeChapter = folder }
                }
                #if os(macOS)
                .onAppear { keyboardChapter = directoryChapters.contains(folder) ? folder : directoryChapters.first }
                .onChange(of:keyboardChapter) { _, item in
                    if let item { proxy.scrollTo(item,anchor:.center) }
                }
                #endif
                .onChange(of:unreadOnly) { _, only in
                    #if os(macOS)
                    keyboardChapter = only ? trail.firstUnread : folder
                    #endif
                    if let target = only ? trail.firstUnread : folder {
                        proxy.scrollTo(target,anchor:.center)
                        activeChapter = target
                    } else {
                        activeChapter = nil
                    }
                }
            }
        }
        #if os(iOS)
        .padding(12)
        #else
        .padding(38)
        #endif
        .frame(maxWidth:1400,maxHeight:760)
            .background(Color(white:0.105),in:RoundedRectangle(cornerRadius:24))
    }
    #if os(tvOS)
    private let tileSize: CGFloat = 300
    #else
    private let tileSize: CGFloat = 152
    #endif

    private var counting: Bool {
        confirming && automatic && !seamless && !interrupted && !prefetchFailed && next != nil
    }

    private func interruptCountdown() {
        guard counting else { return }
        interrupted = true
        #if os(tvOS)
        playback.stop()
        #endif
    }

    private var finishPanel: some View {
        VStack(spacing:26) {
            Image(systemName:"checkmark.circle.fill").font(.largeTitle).foregroundStyle(.orange)
            Text(trail.firstUnread == nil ? "已全部读完" : "本话已读完").font(.title.bold())
            Text(bookTitle(folder) + "   ·   " + completion).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
            if prefetchFailed { Text("下一话未能提前载入，可手动重试或返回阅读。").font(.caption) }
            if let next {
                Button("继续阅读 · " + bookTitle(next) + (counting ? "   \(seconds) 秒" : "")) {
                    switchTo(next)
                }.focused($primary).buttonStyle(.borderedProminent).tint(.orange).buttonCursor()
                if counting {
                    Text("任意操作取消本次倒计时").font(.caption)
                } else if interrupted {
                    Text("本次倒计时已取消").font(.caption)
                }
            } else if let unread = trail.firstUnread {
                Button("前往未读 · " + bookTitle(unread)) { switchTo(unread) }.focused($primary)
            }
            HStack(spacing:26) {
                Button("返回阅读",action:dismissPanel)
                if trail.chapters.count > 1 { Button("章节目录",action:showDirectory) }
                Button("返回图库",action:close)
            }
        }.padding(36).background(Color(white:0.105),in:RoundedRectangle(cornerRadius:24))
        .onAppear { primary = true }
        .background { if counting { CountdownInput(action:interruptCountdown).allowsHitTesting(false) } }
        .task(id:counting && phase == .active) {
            guard let next, counting, phase == .active else { return }
            while seconds > 0 {
                do { try await Task.sleep(for:.seconds(1)) } catch { return }
                guard counting, phase == .active, !Task.isCancelled else { return }
                seconds -= 1
            }
            switchTo(next)
        }
    }


    private struct PreloadRequest: Equatable {
        let chapter: URL
        let rules: ChapterRules
        let style: ReadingLayout
    }
    private var preloadRequest: PreloadRequest? {
        guard phase == .active, let next, awaitingNext || (preloadEnabled && nearEnd) else { return nil }
        return PreloadRequest(chapter:next,rules:chapterRules,style:layout)
    }
    private func prepareNext(size:CGSize) async {
        guard let request = preloadRequest else {
            prepared = nil
            prefetchFailed = false
            return
        }
        prepared = nil
        prefetchFailed = false
        let resume = trail.records[request.chapter]?.page ?? 0
        let scale = displayScale
        let work = Task.detached(priority:.utility) {
            try await PreparedChapter.prepare(request.chapter,rules:request.rules,layout:request.style,
                                              resume:resume,size:size,scale:scale)
        }
        let result = try? await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
        guard !Task.isCancelled, preloadRequest == request else { return }
        prepared = result
        prefetchFailed = result == nil
        if awaitingNext {
            awaitingNext = false
            if let result { open(request.chapter,result) }
            else {
                confirming = true
                #if os(tvOS)
                playback.stop()
                #endif
            }
        }
    }

    private func installSelection(_ content: ChapterSelection, resume:Int) {
        selection = content
        let images = content.visible
        let position = content.position(resume)
        if content.number(position) != resume { session.progress.fraction = 0 }
        session.progress.page = content.number(position)
        session.progress.readAt = Date()
        originals = images
        pages = images
        plan = PagePlan(images,layout)
        index = position
        appliedTrim = 0
        revision += 1
        loaded = true
        save()
    }

    private func refreshSelection(showAll:Bool = false) async {
        let source = selection.source
        let rules = showAll ? ChapterRules() : chapterRules
        applyingRules = true
        defer { applyingRules = false }
        let result = await Task.detached { try? rules.select(source) }.value
        guard !Task.isCancelled, let result, settings, chapterRules == rules || showAll else { return }
        installSelection(result,resume:sourceIndex)
        dismissPanel()
        let hidden = source.count-result.order.count
        chapterNotice = hidden == 0 ? "本话显示全部页面" : "本话跳过 \(hidden) 页 · 当前为原第 \(sourceIndex+1) 页"
    }

    private func loadChapter() async {
        let target = folder
        let explicit = jump.flatMap { $0.matches(target) ? $0 : nil }
        let ready = initial?.folder == target ? initial : nil
        let job = Task.detached {
            let parent = target.deletingLastPathComponent()
            let key = ReadingLayout.key(for:target)
            let rules = ChapterRules.load(key)
            let trail = ReadingTrail(isSeries(parent) ? orderedFolders(parent) : [target])
            let content: ChapterSelection
            if let ready, ready.rules == rules, explicit == nil { content = ready.selection }
            else {
                let raw = (try? await Page.readingPages(target)) ?? []
                content = (try? rules.select(raw,keeping:explicit?.page)) ?? ChapterSelection()
            }
            return (key,rules,trail,content)
        }
        let (key,rules,snapshot,content) = await withTaskCancellationHandler(operation:{ await job.value },onCancel:{ job.cancel() })
        guard !Task.isCancelled else { return }
        layoutKey = key
        chapterRules = rules
        trail = snapshot
        session.progress = snapshot.records[folder] ?? ReadingProgress()
        if let explicit {
            session.progress.page = explicit.page
            session.progress.fraction = explicit.fraction
        }
        #if os(tvOS)
        if let name = UserDefaults.standard.string(forKey:partnerKey),validName(name) {
            partner = counterpart(in:library.appendingPathComponent(name,isDirectory:true))
        }
        #endif
        layout = ReadingLayout.load(key,fallback:deviceLayoutDefault)
        installSelection(content,resume:session.progress.page)
        if chapterBanner, switched {
            chapterNotice = bookTitle(folder) + " · 原第 \(sourceIndex+1) 页"
        }
        focused = -1
    }

    private func reachedEnd() {
        guard !controls, !blocked, !pages.isEmpty else { return }
        session.progress.completed = true
        session.progress.markedAt = Date()
        save()
        guard saveError == nil else { return }
        trail.records[folder] = session.progress
        if seamless, let next, !prefetchFailed {
            if let prepared, prepared.folder == next, prepared.layout == layout, prepared.rules == chapterRules { open(next,prepared) }
            else { awaitingNext = true }
            return
        }
        seconds = 3
        interrupted = false
        confirming = true
        #if os(tvOS)
        if !counting { playback.stop() }
        #endif
    }

    private func scroll(_ page: Int, _ fraction: CGFloat, _ bottom: Bool) {
        atBottom = bottom
        index = page
        session.progress.page = selection.number(page)
        session.progress.fraction = fraction
        session.progress.readAt = Date()
        session.schedule(folder) { saveError = $0 }
    }

    func turn(_ delta: Int) {
        guard !pages.isEmpty, !blocked else { return }
        if delta == 1 && (strip ? atBottom : spread.end == pages.count) {
            reachedEnd()
            return
        }
        index = plan.group(index,offset:delta).start
    }
    #if os(macOS)
    private func handleMacKey(_ event: NSEvent) -> Bool {
        let keyCode = event.readingKeyCode
        if blocked {
            if !event.isARepeat { interruptCountdown() }
            if keyCode == 53 {
                if !event.isARepeat {
                    backFromPanel()
                }
                return true
            }
            if settings, settingsSection == nil {
                let sections = SettingsSection.allCases
                switch keyCode {
                case 126, 125:
                    let current = keyboardCategory.flatMap { sections.firstIndex(of:$0) }
                    let next = current.map { $0 + (keyCode == 126 ? -1 : 1) } ?? 0
                    keyboardCategory = sections[min(max(0,next),sections.count-1)]
                    return true
                case 49:
                    if let keyboardCategory, !event.isARepeat {
                        status = ""
                        settingsSection = keyboardCategory
                        return true
                    }
                default: break
                }
            }
            if directory {
                let chapters = directoryChapters
                if keyCode == 49, let target = keyboardChapter ?? chapters.first {
                    if !event.isARepeat { switchTo(target) }
                    return true
                }
                if let target = keyboardGridIndex(keyCode,
                    current:keyboardChapter.flatMap { chapters.firstIndex(of:$0) },count:chapters.count,columns:1) {
                    keyboardChapter = chapters[target]
                    return true
                }
            }
            return false
        }
        let flags = event.modifierFlags
        guard !flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else { return false }
        if keyCode == 53 {
            if !event.isARepeat {
                if controls { controls = false }
                else if let window = event.window, window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
                else { close() }
            }
            return true
        }
        guard !pages.isEmpty else { return false }
        if keyCode == 125 {
            if !event.isARepeat { controls = true }
            return true
        }
        if controls {
            switch keyCode {
            case 49, 126:
                if !event.isARepeat { controls = false }
                return true
            case 123, 124:
                let direction = (keyCode == 124) == forwardRight ? 1 : -1
                let target = plan.group(index,offset:direction).start
                if target != spread.start { jumpWithinChapter(to:target,rememberPosition:false) }
                return true
            default: return false
            }
        }
        if event.isARepeat && [49,121,forwardRight ? 124 : 123].contains(keyCode) &&
            (strip ? atBottom : spread.end == pages.count) { return true }
        if strip {
            let direction: Int
            switch keyCode {
            case 126, 116: direction = -1
            case 121: direction = 1
            case 49: direction = flags.contains(.shift) ? -1 : 1
            default: direction = 0
            }
            if direction != 0 {
                if atBottom && direction > 0 {
                    if !event.isARepeat { reachedEnd() }
                } else {
                    keyboardScroll = (UUID(),direction)
                }
                return true
            }
        }
        switch keyCode {
        case 123: turn(forwardRight ? -1 : 1)
        case 124: turn(forwardRight ? 1 : -1)
        case 49: turn(flags.contains(.shift) ? -1 : 1)
        case 115: jumpWithinChapter(to:0)
        case 119: jumpWithinChapter(to:pages.count-1)
        case 116: turn(-1)
        case 121: turn(1)
        case 126 where !strip: turn(-1)
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "1", "2", "3": chooseMode(Int(event.charactersIgnoringModifiers ?? "") ?? 1)
            case "m": if !event.isARepeat { chooseMode((mode+1)%5) }
            case "f": if !event.isARepeat { event.window?.toggleFullScreen(nil) }
            default: return false
            }
        }
        return true
    }
    #endif

    private var readingPages: some View {
        Group {
            if strip {
                #if os(macOS)
                GeometryReader { box in
                    let size = layout.available(box.size.width,strip:true)
                    MacStrip(pages:pages,width:size,gap:CGFloat(layout.gap),index:index,fraction:session.progress.page == sourceIndex ? session.progress.fraction : 0,
                             changed:scroll,end:reachedEnd,keyboardScroll:keyboardScroll)
                }
                #elseif os(tvOS)
                // Release strip focus during zoom. Remount at the saved page fraction.
                if !zooming {
                    TVReader(pages:pages,layout:layout,index:$index,paused:controls || blocked || phase != .active,
                             fraction:session.progress.fraction,changed:scroll,end:reachedEnd,
                             toggle:{ handle(.select) },buttons:buttons,step:scrollStep,options:scrollOptions,rate:playing ? CGFloat(scrollSpeed) : 0,
                             remote:{ handle($0) })
                        .id("\(snap)-\(pictureID)")
                        .padding(.vertical,CGFloat(margin))
                        .ignoresSafeArea()
                }
                #else
                TVReader(pages: pages, layout:layout, index: $index, paused: controls || blocked,
                         fraction:session.progress.fraction, changed:scroll, end:reachedEnd,
                         toggle: { controls.toggle() }).ignoresSafeArea()
                #endif
            } else {
                PageSpread(pages:pages,spread:spread,plan:plan,layout:layout).frame(maxWidth: .infinity,maxHeight: .infinity)
                #if !os(tvOS)
                .gesture(DragGesture(minimumDistance: 30).onEnded { v in
                    let d = v.translation
                    let forward = abs(d.width) > abs(d.height) ? (d.width > 0) == layout.rtl : d.height < 0
                    turn(forward ? 1 : -1)
                 })
                #endif
            }
        }
        .colorMultiply(tone)
        #if os(tvOS)
        .padding(.vertical,strip ? 0 : CGFloat(margin))
        #endif
        .id(strip ? "\(revision)-\(layout.width)-\(layout.gap)-\(appliedTrim)" : "pages")
        .contentShape(Rectangle())
        #if os(macOS)
        .onTapGesture { controls.toggle() }
        .focusable().focusEffectDisabled()
        #elseif os(iOS)
        .onTapGesture { if !strip { controls.toggle() } }
        #else
        .overlay {
            if !strip && !controls && !blocked && phase == .active {
                RemoteSurface(magnified:false,buttons:buttons) { handle($0) }
            }
        }
        #endif
    }

    private func readingPager(size: CGSize) -> some View {
        let compact = size.height < 550 || size.width < 560
        return VStack(spacing: compact ? 6 : 14) {
            if let next, nearEnd, preloadEnabled {
                let state = prepared?.folder == next ? "已预加载" : prefetchFailed ? "预加载失败" : "正在预加载"
                Text(state + " · " + bookTitle(next)).font(.caption).lineLimit(1).foregroundStyle(.orange)
            }
            #if os(tvOS)
            tvReadingBar
            #else
            chapterBar(compact:compact)
            HStack {
                #if os(macOS)
                let mark = PageMark(folder:folder,page:sourceIndex,fraction:session.progress.fraction)
                Button(mark.exists(in:marks) ? "取消书签" : "添加书签") { marks = mark.toggle(in:marks); PersonalState.touch(mark.root) }
                #else
                Button(action:close) { Symbol("collections_bookmark","图库") }
                modeMenu
                Button("阅读设置",action:showSettings)
                #endif
                Spacer()
                Text("\(sourceLabel) / \(selection.source.count)").monospacedDigit()
                Button { controls = false } label: { Symbol("expand_more","收起") }
            }
            #endif
            if beforeJump != nil || restoreChapter != nil {
                Button("返回跳转前位置",action:returnBeforeJump)
            }
            ReadingThumbnails(pages:pages,selection:selection,spread:spread,index:index,
                              compact:compact,forwardRight:forwardRight,focused:$focused) { page in
                jumpWithinChapter(to:page)
                controls = false
            }
        }.padding(compact ? 8 : 24).background(.black.opacity(0.65)).background(.ultraThinMaterial)
    }

    private var readingSurface: some View {
        ZStack(alignment: .bottom) {
            paper.ignoresSafeArea()
            if pages.isEmpty {
                if loaded { Button("无可读图片 · 返回图库", action: close) } else { ProgressView() }
            } else {
                ReadingViewport(expanded:$controls,strip:strip,pages:pages,spread:spread,plan:plan,layout:layout,tone:tone) {
                    readingPages
                } pager: { size in
                    readingPager(size:size)
                }
            }
        }
        .disabled(blocked)
        .overlay {
            if blocked && !settings && !zooming && !awaitingNext {
                ZStack {
                    Color.black.opacity(0.78).ignoresSafeArea()
                    if directory {
                        #if os(iOS)
                        directoryPanel.padding(6)
                        #else
                        directoryPanel.padding(24)
                        #endif
                    }
                    else { finishPanel.scrollOnPhone() }
                }
                #if os(macOS)
                .onExitCommand(perform:backFromPanel)
                #endif
            }
        }
        .overlay { settingsView }
        .background {
            GeometryReader { box in
                Color.clear.task(id:preloadRequest) {
                    await prepareNext(size:box.size)
                }
            }
        }
        .overlay(alignment:.top) {
            if !chapterNotice.isEmpty || awaitingNext {
                Text(awaitingNext ? "正在准备下一话…" : chapterNotice)
                    .font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                    .padding(.horizontal,24).padding(.vertical,12)
                    .background(.black.opacity(0.82),in:Capsule()).foregroundStyle(.white)
                    .padding(.top,18).allowsHitTesting(false)
                    .task(id:chapterNotice) {
                        do { try await Task.sleep(for:.seconds(2)) } catch { return }
                        chapterNotice = ""
                    }
            }
        }
        .animation(.easeInOut(duration:0.2),value:strip)
    }

    var body: some View {
        readingSurface
        #if os(macOS)
        .background(ReadingInput(single: !strip, rtl:layout.rtl, overlay:controls || blocked,
                                 turn:turn,key:handleMacKey,fullScreenChanged:{ windowIsFullScreen = $0 }))
        .modifier(ReadingToolbarVisibility(isFullScreen:windowIsFullScreen))
        .toolbar {
            Button(action:close) { Symbol("collections_bookmark","图库") }
            modeMenu
            Button("阅读设置",action:showSettings).disabled(blocked)
            if strip {
                Slider(value:Binding(get:{ layout.macStripWidth ?? 880 },set:{ width in
                    var draft = layout
                    draft.width = 0
                    draft.macStripWidth = width
                    apply(draft)
                }),in:ReadingLayout.stripWidthRange).frame(width:110).disabled(blocked)
            }
            Button { turn(forwardRight ? -1 : 1) } label: { Symbol("chevron_left",forwardRight ? "上一页" : "下一页") }
            Button { turn(forwardRight ? 1 : -1) } label: { Symbol("chevron_right",forwardRight ? "下一页" : "上一页") }
            Button { controls.toggle() } label: { Symbol("photo_library","分页器") }
            Menu {
                Text("1 / 2 / 3 · 单页 / 双页 / 三页")
                Text(layout.rtl ? "双指向右或向上滑动翻到下一页" : "双指向左或向上滑动翻到下一页")
                Text("空格或 Enter · 下一页，按住 Shift · 上一页")
                Text("↓ · 打开分页器，↑ · 收起分页器")
                Text("Page Up / Down · 翻页或滚动一屏")
                Button("首页    Home") { jumpWithinChapter(to:0) }
                Button("末页    End") { jumpWithinChapter(to:pages.count-1) }
                Button("返回跳转前位置",action:returnBeforeJump).disabled((beforeJump == nil && restoreChapter == nil) || blocked)
                Button("显示或收起分页器") { controls.toggle() }
                Button("切换阅读模式    M") { chooseMode((mode+1)%5) }
                Button("切换全屏    F") { NSApp.keyWindow?.toggleFullScreen(nil) }
                Text("Esc · 收起分页器、退出全屏或返回图库")
            } label: { Symbol("keyboard","阅读快捷键") }.buttonCursor().help("阅读快捷键")
        }
        #elseif os(tvOS)
        .environment(\.readerPicture,picture)
        .task(id:edgePage?.id) {
            guard let page = edgePage else { edgePaper = .black; return }
            let rgb = await Task.detached(priority:.utility) {
                try? await page.fetch()
                return page.decode(limit:128).map(TVPicture.edgeColor)
            }.value
            guard !Task.isCancelled, let rgb else { return }
            edgePaper = Color(red:rgb[0],green:rgb[1],blue:rgb[2])
        }
        .overlay(alignment:.topTrailing) { tvOverlay }
        .overlay {
            if let special {
                DetailReader(folder:folder,pages:originals,numbers:selection.order,index:$index,rtl:layout.rtl,paired:partner,panels:special == "分镜") { self.special = nil }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:.mangaPad)) { event in
            interruptCountdown()
            if let value = event.object as? String,let command = PadCommand(rawValue:value) { phone(command) }
        }
        .task(id:loaded && phase == .active) {
            guard loaded,phase == .active,!pages.isEmpty else { return }
            while !Task.isCancelled {
                meter.visit(folder,visibleIndices,running:true)
                do { try await Task.sleep(for:.seconds(10)) } catch { return }
            }
        }
        .onChange(of:visibleIndices) { _,_ in
            if loaded && phase == .active && !pages.isEmpty { meter.visit(folder,visibleIndices,running:true) }
        }
        .onDisappear { if loaded && !pages.isEmpty { meter.visit(folder,visibleIndices,running:false) } }
        .task(id:playing && !strip) { await autoFlip() }
        .task(id:playback.deadline) { await sleepTimer() }
        .onChange(of:phase) { _,value in if value != .active {
            playback.stop()
            if loaded && !pages.isEmpty { meter.visit(folder,visibleIndices,running:false) }
        } }
        .onChange(of:automatic) { _,enabled in if !enabled && confirming { playback.stop() } }
        .onChange(of:saveError) { _,error in if error != nil { playback.stop() } }
        .onExitCommand {
            playback.stop()
            if special != nil { special = nil } else if blocked { backFromPanel() } else if controls { controls = false } else { close() }
        }
        .onChange(of: controls) { _,show in if !blocked { focused = show ? index : (strip ? nil : -1) } }
        #endif
        .alert("保存阅读记录失败",isPresented:Binding(get:{ saveError != nil },set:{ if !$0 { saveError = nil } })) {
            Button("确定") {}
        } message: { Text(saveError ?? "") }
        .onChange(of:index) { _,page in
            guard loaded, !pages.isEmpty, session.progress.page != selection.number(page) else { return }
            session.progress.page = selection.number(page)
            session.progress.fraction = 0
            session.progress.readAt = Date()
        }
        .task(id:index) {
            guard loaded, !strip, !pages.isEmpty else { return }
            do { try await Task.sleep(nanoseconds:180_000_000) } catch { return }
            session.progress.enqueue(folder) { saveError = $0 }
        }
        #if !os(macOS)
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)) { _ in Page.clearBitmaps() }
        #endif
        .onChange(of:phase) { _,value in if value != .active {
            interruptCountdown()
            save()
            if value == .background { Page.clearBitmaps() }
        } }
        .onDisappear { save() }
        #if os(tvOS)
        .task(id:loaded) {
            guard loaded,let source = RemoteSource.progressSource(folder) else { return }
            var sent:ReadingProgress?
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(2)) } catch { return }
                if let record = ReadingProgress.load(folder),record != sent,record.readAt != nil {
                    do { try await source.exchange(folder); sent = record } catch { continue }
                }
            }
        }
        .onDisappear {
            if let source = RemoteSource.progressSource(folder) {
                Task { try? await source.exchange(folder) }
            }
        }
        #endif
        .task(id:loaded ? revision*10 + layout.trim : -1) {
            guard loaded else { return }
            let strength = layout.trim
            if strength == 0 { pages = originals; appliedTrim = 0; return }
            let source = originals
            let current = spread
            let job = Task.detached(priority:.userInitiated) { () -> [Page] in
                var result = source
                for i in current.start..<current.end {
                    if Task.isCancelled { return [] }
                    result[i] = source[i].trimmed(strength)
                }
                return result
            }
            let preview = await job.value
            guard !Task.isCancelled, !preview.isEmpty else { return }
            if !strip { pages = preview }
            let work = Task.detached(priority:.utility) { () -> [Page] in
                var result = preview
                for i in source.indices where !(current.start..<current.end).contains(i) {
                    guard !Task.isCancelled else { return [] }
                    result[i] = source[i].trimmed(strength)
                }
                return result
            }
            let result = await withTaskCancellationHandler(operation:{ await work.value },onCancel:{ work.cancel() })
            guard !Task.isCancelled, !result.isEmpty else { return }
            pages = result
            appliedTrim = strength
        }
        .task { await loadChapter() }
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

private func keyboardGridIndex(_ key: UInt16, current: Int?, count: Int, columns: Int) -> Int? {
    guard count > 0 else { return nil }
    let offset: Int
    switch key {
    case 123: offset = -1
    case 124: offset = 1
    case 125: offset = columns
    case 126: offset = -columns
    default: return nil
    }
    return current.map { min(max(0,$0+offset),count-1) } ?? 0
}

private struct ReadingToolbarVisibility: ViewModifier {
    let isFullScreen: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.windowToolbarFullScreenVisibility(.onHover)
        } else {
            content.toolbar(isFullScreen ? .hidden : .automatic, for:.windowToolbar)
        }
    }
}

private extension NSEvent {
    var readingKeyCode: UInt16 {
        switch keyCode {
        case 36, 76: return 49 // Return and keypad Enter share Space's action.
        default: return keyCode
        }
    }
}

private struct ReadingInput: NSViewRepresentable {
    let single: Bool
    let rtl: Bool
    let overlay: Bool
    let turn: (Int) -> Void
    let key: (NSEvent) -> Bool
    var fullScreenChanged: ((Bool) -> Void)? = nil

    final class Surface: NSView {
        var input: ReadingInput?
        var monitor: Any?
        var swipe = PageSwipe()
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard let window else { return }
            if #unavailable(macOS 15.0), input?.fullScreenChanged != nil {
                let center = NotificationCenter.default
                center.addObserver(self,selector:#selector(fullScreenStateChanged(_:)),name:NSWindow.didEnterFullScreenNotification,object:window)
                center.addObserver(self,selector:#selector(fullScreenStateChanged(_:)),name:NSWindow.didExitFullScreenNotification,object:window)
                DispatchQueue.main.async { [weak self] in self?.updateFullScreen() }
            }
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
                if let step = self.swipe.accept(dx: (input.rtl ? sign : -sign) * event.scrollingDeltaX, dy: sign * event.scrollingDeltaY,
                    time: event.timestamp, began: event.phase.contains(.began),
                    phased: !event.phase.isEmpty, precise: event.hasPreciseScrollingDeltas) {
                    input.turn(step)
                }
                return nil
            }
        }
        @objc private func fullScreenStateChanged(_ notification: Notification) {
            updateFullScreen()
        }

        private func updateFullScreen() {
            guard let window else { return }
            input?.fullScreenChanged?(window.styleMask.contains(.fullScreen))
        }

        func removeMonitor() {
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.input = self
        return view
    }
    func updateNSView(_ view: Surface, context: Context) { view.input = self }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.removeMonitor() }
}
#endif

#if os(macOS)
// Use actual document coordinates so even a single tall page resumes mid-image.
// MARK: - Continuous scrolling on macOS

private struct MacStrip: NSViewRepresentable {
    let pages: [Page]
    let width: CGFloat
    let gap: CGFloat
    let index: Int
    let fraction: CGFloat
    let changed: (Int,CGFloat,Bool) -> Void
    let end: () -> Void
    let keyboardScroll: (id: UUID, direction: Int)?

    func makeNSView(context: Context) -> StripView { StripView() }
    func updateNSView(_ view: StripView, context: Context) {
        view.configure(self)
    }

    final class Canvas: NSView {
        override var isFlipped: Bool { true }
    }

    final class StripView: NSScrollView {
        private let canvas = Canvas()
        private var input: MacStrip?
        private var frames = [CGRect]()
        private var visible = [Int:NSHostingView<Picture>]()
        private var pool = [NSHostingView<Picture>]()
        private var page = -1
        private var updating = false
        private var lastSize = CGSize.zero
        private var lastWheel = -Double.infinity
        private var startedAtBottom = false
        private var bottom: Bool { documentVisibleRect.maxY >= canvas.frame.height - 0.5 }

        func configure(_ next: MacStrip) {
            let resize = input?.width != next.width
            if input == nil {
                drawsBackground = false
                hasVerticalScroller = true
                verticalScrollElasticity = .none
                documentView = canvas
                contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self,selector:#selector(moved),name:NSView.boundsDidChangeNotification,object:contentView)
            }
            let scrollRequest = next.keyboardScroll
            let shouldScroll = input != nil && input?.keyboardScroll?.id != scrollRequest?.id
            input = next
            if resize || page != next.index { reposition() }
            if shouldScroll, let scrollRequest {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.input?.keyboardScroll?.id == scrollRequest.id else { return }
                    let y = documentVisibleRect.minY + CGFloat(scrollRequest.direction) * contentSize.height * 0.85
                    contentView.scroll(to:NSPoint(x:0,y:max(0,min(y,canvas.frame.height-contentSize.height))))
                    reflectScrolledClipView(contentView)
                }
            }
        }

        override func layout() {
            super.layout()
            if lastSize != contentSize { reposition() }
        }

        private func reposition() {
            guard let input, !updating, contentSize.height > 0, input.width > 0 else { return }
            updating = true
            lastSize = contentSize
            let w = min(input.width,contentSize.width)
            var y: CGFloat = 0
            for tile in visible.values { tile.removeFromSuperview() }
            visible.removeAll()
            pool.removeAll()
            frames = input.pages.map {
                let rect = CGRect(x:(contentSize.width-w)/2,y:y,width:w,height:$0.height(at:w))
                y = rect.maxY + input.gap
                return rect
            }
            y = frames.last?.maxY ?? 0
            canvas.setFrameSize(CGSize(width:contentSize.width,height:y))
            page = input.index
            let target = frames[page]
            contentView.scroll(to:NSPoint(x:0,y:max(0,min(y-contentSize.height,target.minY+target.height*input.fraction))))
            updating = false
            DispatchQueue.main.async { [weak self] in self?.moved() }
        }

        @objc private func moved() {
            guard !updating, let input, !frames.isEmpty else { return }
            let rect = documentVisibleRect
            let area = rect.insetBy(dx:0,dy:-rect.height)
            let range = frames.visiblePages(in:area)
            for i in visible.keys where !range.contains(i) {
                if let tile = visible.removeValue(forKey:i) {
                    tile.removeFromSuperview()
                    if pool.count < 6 { pool.append(tile) }
                }
            }
            for i in range where visible[i] == nil {
                let picture = Picture(page:input.pages[i],width:frames[i].width)
                let tile = pool.popLast() ?? NSHostingView(rootView:picture)
                tile.rootView = picture
                tile.sizingOptions = []
                tile.frame = frames[i]
                if visible[i] == nil { visible[i] = tile; canvas.addSubview(tile) }
            }
            let i = frames.firstPage(at:rect.minY)
            if i < frames.count {
                page = i
                input.changed(i,max(0,rect.minY-frames[i].minY)/frames[i].height,bottom)
            }
        }

        override func scrollWheel(with event: NSEvent) {
            if event.momentumPhase.isEmpty {
                if event.phase.contains(.began) || (event.phase.isEmpty && event.timestamp - lastWheel > 0.22) {
                    startedAtBottom = bottom
                }
                lastWheel = event.timestamp
                if startedAtBottom && bottom && event.scrollingDeltaY < 0 {
                    startedAtBottom = false
                    input?.end()
                }
            }
            super.scrollWheel(with:event)
        }
    }
}
#endif

private struct MergeEditor: View {
    @State var plan: MergePlan
    let items:[URL]
    let commit:(MergePlan,URL)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var error = ""
    @State private var search = ""
    @State private var expanded = false
    @FocusState private var editingTitle:Bool
    @AppStorage("merge.suggest") private var suggest = true

    private func choose(_ item:URL) {
        if plan.sources.contains(item) {
            plan.sources.removeAll { $0 == item }
            if plan.cover == item { plan.cover = nil }
        } else {
            plan.names[item] = plan.names[item] ?? ChapterName(bookTitle(item)).chapter
            plan.sources.append(item)
            plan.sort()
        }
    }

    private func row(_ url:URL) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Button { choose(url) } label: {
                Label(bookTitle(url),systemImage:"checkmark.circle.fill").lineLimit(2)
            }.accessibilityHint("取消选择这话")
            HStack {
                TextField("章节名",text:Binding(get:{plan.names[url] ?? ""},set:{plan.names[url] = $0}))
                    #if !os(tvOS)
                    .textFieldStyle(.roundedBorder)
                    #endif
                if let i = plan.sources.firstIndex(of:url) {
                    Button { if i > 0 { plan.sources.swapAt(i,i-1) } } label: { Image(systemName:"arrow.up") }
                        .disabled(i == 0).accessibilityLabel("上移")
                    Button { if i+1 < plan.sources.count { plan.sources.swapAt(i,i+1) } } label: { Image(systemName:"arrow.down") }
                        .disabled(i+1 == plan.sources.count).accessibilityLabel("下移")
                }
                if plan.target == nil {
                    Button { plan.cover = url } label: {
                        Image(systemName:(plan.cover ?? plan.sources.first) == url ? "photo.fill" : "photo")
                    }.accessibilityLabel("用作封面")
                }
            }
            Divider()
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Text(plan.target == nil ? "合并为漫画" : "添加到已有漫画").font(.title.bold())
            if plan.automatic { Text("已找到同名漫画，确认后才会移动单话。").font(.callout).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:16) {
                    Menu {
                        Button("新建漫画") { plan.target = nil }
                        ForEach(items.filter(isSeries),id:\.self) { series in
                            Button(bookTitle(series)) { plan.target = series }
                        }
                    } label: { Label(plan.target.map(bookTitle) ?? "新建漫画",systemImage:"folder") }
                    if plan.target == nil {
                        TextField("漫画名称",text:$plan.title)
                            .focused($editingTitle)
                            #if !os(tvOS)
                            .onAppear { if plan.fromDrop { editingTitle = true } }
                            #endif
                            #if !os(tvOS)
                            .textFieldStyle(.roundedBorder)
                            #endif
                        Text("默认使用第一话封面，点图片图标可换封面。").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("已选 \(plan.sources.count) 话").bold()
                        Spacer()
                        Button("按话数排序") { plan.sort() }
                    }
                    ForEach(plan.sources,id:\.self) { row($0) }
                    Button(expanded || plan.sources.isEmpty ? "选择单话" : "＋ 添加其他单话") { expanded.toggle() }
                    if expanded || plan.sources.isEmpty {
                        TextField("搜索单话",text:$search)
                        ForEach(items.filter { !isSeries($0) && !plan.sources.contains($0) &&
                            (search.isEmpty || bookTitle($0).localizedStandardContains(search)) },id:\.self) { url in
                            Button { choose(url); expanded = true } label: { Label(bookTitle(url),systemImage:"plus.circle") }
                        }
                    }
                    #if !os(tvOS)
                    Toggle("导入后推荐归类",isOn:$suggest)
                    #endif
                }.padding(12)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Button(plan.automatic ? "保持独立" : "取消") { dismiss() }
                Spacer()
                Button(plan.target == nil ? "确认合并" : "确认添加") {
                    do {
                        let result = try plan.apply()
                        commit(plan,result)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).tint(.orange)
                    .disabled(plan.sources.count < (plan.target == nil ? 2 : 1) ||
                        (plan.target == nil && plan.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty))
                    #if os(macOS)
                    .keyboardShortcut(.defaultAction)
                    #endif
            }
        }.padding(24)
        #if os(macOS)
        .frame(width:510,height:570)
        #elseif os(tvOS)
        .frame(maxWidth:1150)
        #endif
    }
}

#if os(macOS)
private struct CountdownInput: NSViewRepresentable {
    let action: () -> Void
    final class Monitor: NSView { var token: Any? }
    func makeNSView(context: Context) -> Monitor {
        let view = Monitor()
        view.token = NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.leftMouseDown,.rightMouseDown,.otherMouseDown,.scrollWheel,.magnify,.swipe]) { [weak view] event in
            if let window = view?.window, event.window === window,
               event.type != .keyDown || !event.isARepeat { action() }
            return event
        }
        return view
    }
    func updateNSView(_ view: Monitor, context: Context) {}
    static func dismantleNSView(_ view: Monitor, coordinator: ()) {
        if let token = view.token { NSEvent.removeMonitor(token) }
    }
}
#else
import UIKit.UIGestureRecognizerSubclass

private struct CountdownInput: UIViewRepresentable {
    let action: () -> Void
    final class Observer: UIGestureRecognizer {
        var action: (() -> Void)?
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed; action?() }
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) { state = .failed; action?() }
    }
    final class Host: UIView {
        let observer = Observer(target:nil,action:nil)
        override func didMoveToWindow() {
            super.didMoveToWindow()
            observer.view?.removeGestureRecognizer(observer)
            window?.addGestureRecognizer(observer)
        }
    }
    func makeUIView(context: Context) -> Host {
        let host = Host()
        host.observer.action = action
        host.observer.cancelsTouchesInView = false
        let buttons: [UIPress.PressType] = [.upArrow,.downArrow,.leftArrow,.rightArrow,.select,.menu,.playPause]
        host.observer.allowedPressTypes = buttons.map { NSNumber(value:$0.rawValue) }
        return host
    }
    func updateUIView(_ view: Host, context: Context) {}
    static func dismantleUIView(_ view: Host, coordinator: ()) {
        view.observer.action = nil
        view.observer.view?.removeGestureRecognizer(view.observer)
    }
}
#endif
