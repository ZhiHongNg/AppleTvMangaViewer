import Foundation

// Store relative chapter names so bookmarks survive changes to the sandbox path.
struct PageMark: Codable, Identifiable, Equatable {
    var root: String
    let chapter: String
    let page: Int
    let fraction: Double
    var id: String { "\(root)/\(chapter)/\(page)" }

    init(folder:URL,page:Int,fraction:Double) {
        let parent = folder.deletingLastPathComponent()
        let series = isSeries(parent)
        root = (series ? parent : folder).lastPathComponent
        chapter = series ? folder.lastPathComponent : ""
        self.page = page
        self.fraction = fraction
    }
    // The UI displays page + 1. Discard invalid records from old caches as well as peers.
    var isValid: Bool {
        (chapter.isEmpty || validName(chapter)) && (0..<Int.max).contains(page)
            && (0...1).contains(fraction)
    }

    func matches(_ folder: URL) -> Bool {
        id == PageMark(folder:folder,page:page,fraction:0).id
    }
    static func list(_ data:Data) -> [Self] {
        let marks = (try? JSONDecoder().decode([Self].self, from: data)) ?? []
        return marks.filter(\.isValid)
    }
    func exists(in data:Data) -> Bool { Self.list(data).contains { $0.id == id } }
    func toggle(in data:Data) -> Data {
        var all = Self.list(data)
        if let i = all.firstIndex(where:{$0.id == id}) { all.remove(at:i) }
        else { all.insert(self,at:0) }
        return (try? JSONEncoder().encode(all)) ?? data
    }
}

struct GalleryEntry: Identifiable {
    let id: URL
    let info: MangaInfo
    let trail: ReadingTrail
    let added: Date
    let updated: Date
    let fresh: Set<String>
    let terms: String
    let latest: Date?
    let completed: Int
    let labels: [URL:String]
    var key: String { id.lastPathComponent }
    var genre: String { if let genre = info.genre, !genre.isEmpty { return genre }; return "未分类" }
    var status: String {
        if completed > 0 && completed == trail.chapters.count { return "已读" }
        return latest != nil || completed > 0 ? "阅读中" : "未读"
    }
    var start: URL? { trail.resume ?? trail.firstUnread ?? trail.chapters.first }
    var credits: String {
        [info.author,info.group,info.publication].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:"  ·  ")
    }
    var seenKey: String { Profiles.key("tv.seen." + key) }
    func acknowledge() {
        UserDefaults.standard.set(trail.chapters.map(\.lastPathComponent),forKey:seenKey)
    }

    init(_ url:URL) {
        id = url
        info = MangaInfo.read(url) ?? MangaInfo(title:bookTitle(url))
        terms = [info.title,info.author,info.translation,info.group ?? "",url.lastPathComponent].joined(separator:" ")
        let chapters = isSeries(url) ? orderedFolders(url) : [url]
        trail = ReadingTrail(chapters)
        completed = trail.completed
        latest = trail.latest
        labels = Dictionary(uniqueKeysWithValues:chapters.map { ($0,bookTitle($0)) })
        func created(_ item:URL) -> Date {
            (try? item.resourceValues(forKeys:[.creationDateKey]).creationDate) ?? .distantPast
        }
        added = created(url)
        updated = chapters.map(created).max() ?? added
        let names = Set(chapters.map(\.lastPathComponent))
        let key = Profiles.key("tv.seen." + url.lastPathComponent)
        if let seen = UserDefaults.standard.stringArray(forKey:key) {
            fresh = names.subtracting(seen)
        } else {
            fresh = []
            UserDefaults.standard.set(Array(names),forKey:key)
        }
    }

    static func results(_ all:[Self],query:String,status:String,genre:String,sort:String) -> [Self] {
        let words = query.split(whereSeparator:\.isWhitespace).map(String.init)
        return all.filter { entry in
            (status == "全部" || status == entry.status) && (genre == "全部分类" || genre == entry.genre)
            && words.allSatisfy { entry.terms.localizedStandardContains($0) }
        }.sorted { a,b in
            if sort == "最近阅读", a.latest != b.latest { return (a.latest ?? .distantPast) > (b.latest ?? .distantPast) }
            if sort == "最近添加", a.added != b.added { return a.added > b.added }
            return a.info.title.localizedStandardCompare(b.info.title) == .orderedAscending
        }
    }
}

#if os(tvOS)
import SwiftUI

struct GalleryRoute {
    var tab = "首页"
    var detail: URL?
    var query = ""
    var status = "全部"
    var sort = "最近添加"
    var genre = "全部分类"
    var reverse = false
    var origin: String?
    var restore: String?
}

private struct Spotlight: View {
    let entry: GalleryEntry
    var showcase = false
    @State private var image: CGImage?
    var body: some View {
        GeometryReader { box in
            ZStack(alignment:.trailing) {
                Color(white:0.12)
                if let image {
                    Image(decorative:image,scale:1).resizable().scaledToFill()
                        .frame(width:box.size.width,height:box.size.height).clipped()
                        .blur(radius:50).opacity(0.72)
                }
                LinearGradient(colors:[.black.opacity(0.8),.black.opacity(0.42),.clear],startPoint:.leading,endPoint:.trailing)
                if showcase {
                    HStack(spacing:18) {
                        ForEach(Array(entry.trail.chapters.prefix(3).reversed()),id:\.self) { url in
                            Cover(folder:url)
                                .frame(width:210,height:300)
                                .shadow(color:.black.opacity(0.42),radius:10,y:6)
                        }
                    }.padding(.trailing,44)
                }
            }.frame(width:box.size.width,height:box.size.height).clipped()
        }.clipShape(RoundedRectangle(cornerRadius:32))
        .task(id:entry.id) {
            let item = entry
            let job = Task.detached {
                let custom = Page(id:coverFile(item.id),ratio:1)
                return custom.decode(limit:1400) ?? item.trail.chapters.first.flatMap { ReaderCache.summary($0).first?.decode(limit:1400) }
            }
            let result = await job.value
            if !Task.isCancelled { image = result }
        }
    }
}

struct Gallery: View {
    @Binding var route: GalleryRoute
    let revision: Int
    let message: String
    let scan: () -> Void
    let open: (URL,PageMark?) -> Void
    let receive: (Bool) -> Void
    let actions: (URL) -> AnyView
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("progressAuto") private var progressAuto = false
    @AppStorage(Profiles.key("tv.favorites")) private var favorites = Data()
    @AppStorage(Profiles.key("tv.pageMarks")) private var marks = Data()
    @AppStorage(Profiles.key("chapterListMode")) private var listMode = true
    @FocusState private var focus: String?
    @State private var items = [GalleryEntry]()
    @State private var resume = [ResumeItem]()
    @State private var loading = true
    @State private var reload = 0
    @State private var restore = 0

    private var saved: Set<String> { (try? JSONDecoder().decode(Set<String>.self,from:favorites)) ?? [] }
    private func favorite(_ item:GalleryEntry) {
        var keys = saved
        if !keys.insert(item.key).inserted { keys.remove(item.key) }
        if let data = try? JSONEncoder().encode(keys) { favorites = data; PersonalState.touch(item.key) }
    }
    private var selected: GalleryEntry? { items.first { $0.id == route.detail } }
    private var matches: [GalleryEntry] {
        GalleryEntry.results(items,query:route.query,status:route.status,genre:route.genre,sort:route.sort)
    }
    private func read(_ chapter:URL, _ target:String,mark:PageMark? = nil) {
        route.restore = target
        open(chapter,mark)
    }
    private func details(_ item:GalleryEntry,from:String) {
        route.origin = from
        route.detail = item.id
        route.restore = "start"
        LibraryClicks.shared.play(entering:true)
        item.acknowledge()
        restore += 1
    }
    private func back() {
        if route.detail != nil {
            route.detail = nil
            route.restore = route.origin
            route.origin = nil
        } else {
            route = GalleryRoute()
        }
        restore += 1
    }
    private let secondaryTabs = ["分类","在线","更多","设置"]

    private func navigationFocus(for tab: String) -> String {
        secondaryTabs.contains(tab) ? "navMenu" : "nav" + tab
    }

    private func tab(_ name:String) {
        route = GalleryRoute(tab:name)
        focus = navigationFocus(for: name)
    }
    private func load() async {
        let job = Task.detached(priority:.userInitiated) {
            Storage.enforce()
            let roots = orderedFolders(library)
            var all = [GalleryEntry]()
            for url in roots {
                if Task.isCancelled { break }
                all.append(GalleryEntry(url))
            }
            let trails = Dictionary(uniqueKeysWithValues:all.map { ($0.id,$0.trail) })
            return (all.sorted { $0.updated > $1.updated },ResumeItem.shelf(roots,trails:trails))
        }
        let result = await withTaskCancellationHandler(operation:{await job.value},onCancel:{job.cancel()})
        guard !Task.isCancelled else { return }
        items = result.0
        resume = result.1
        loading = false
        if route.detail != nil && selected == nil { back() }
        else { restore += 1 }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if selected == nil {
                HStack(spacing:30) {
                    Text("MangaDex").font(.system(size:46,weight:.heavy))
                    Spacer()
                    ForEach(["首页","图库","收藏","搜索"],id:\.self) { name in
                        Button { tab(name) } label: {
                            Text(name).font(.callout.bold()).padding(.horizontal,26).padding(.vertical,14)
                                .background(route.tab == name ? Color.orange.opacity(0.54) : Color.white.opacity(0.08),in:RoundedRectangle(cornerRadius:10))
                        }.focused($focus,equals:"nav"+name).buttonStyle(LibraryButtonStyle(compact:true))
                    }
                    let active = secondaryTabs.contains(route.tab)
                    Menu {
                        ForEach(secondaryTabs,id:\.self) { name in
                            Button {
                                tab(name)
                            } label: {
                                if route.tab == name { Label(name,systemImage:"checkmark") }
                                else { Text(name) }
                            }
                        }
                    } label: {
                        Label(active ? route.tab : "更多",systemImage:"ellipsis.circle")
                            .font(.callout.bold()).padding(.horizontal,26).padding(.vertical,14)
                            .background(active ? Color.orange.opacity(0.54) : Color.white.opacity(0.08),in:RoundedRectangle(cornerRadius:10))
                    }.focused($focus,equals:"navMenu").buttonStyle(LibraryButtonStyle(compact:true))
                }.focusSection().padding(.bottom,12)
            }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.orange).lineLimit(1) }
            if loading {
                ProgressView("正在整理图库…").frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment:.leading,spacing:26) {
                            if let item = selected { detail(item) }
                            else { content }
                        }.padding(24).frame(maxWidth:.infinity,alignment:.leading)
                    }
                    .id(route.detail?.path ?? route.tab)
                    .transition(reduced ? .opacity : .opacity.combined(with:.offset(y:12)))
                    .task(id:restore) {
                        guard let key = route.restore else { return }
                        await Task.yield()
                        proxy.scrollTo(key)
                        do { try await Task.sleep(for:.milliseconds(170)) } catch { return }
                        focus = key
                        route.restore = nil
                    }
                }
            }
        }.padding(.horizontal,18)
        .animation(.timingCurve(0.2,0.72,0.25,1,duration:reduced ? 0.12 : 0.26),value:route.detail)
        .animation(.easeOut(duration:reduced ? 0.12 : 0.20),value:route.tab)
        .task(id:progressAuto && !loading && phase == .active) {
            guard Profiles.primary,progressAuto,!loading,phase == .active else { return }
            while !Task.isCancelled {
                var changed = false
                for chapter in items.flatMap({$0.trail.chapters}) {
                    guard !Task.isCancelled else { return }
                    guard let source = RemoteSource.progressSource(chapter) else { continue }
                    let old = ReadingProgress.load(chapter)
                    do { try await source.exchange(chapter) } catch { break }
                    if ReadingProgress.load(chapter) != old { changed = true }
                }
                if changed { reload += 1 }
                do { try await Task.sleep(for:.seconds(90)) } catch { return }
            }
        }
        .task(id:[revision,reload]) { await load() }
        .onChange(of:phase) { _,value in if value == .active { reload += 1 } }
        .onExitCommand(perform: focus == "nav首页" && route.tab == "首页" && route.detail == nil ? nil : {
            if route.detail != nil || route.tab != "首页" { back() }
            else { focus = "nav首页" }
        })
    }

    @ViewBuilder private var content: some View {
        if route.tab == "更多" {
            if Profiles.primary { Button("扫描可合并的单话",action:scan) }
            ExtrasHub(items:items) { url,mark in read(url,navigationFocus(for:"更多"),mark:mark) }
        } else if route.tab == "在线" {
            OnlinePanel(reload:{reload += 1}) { read($0,navigationFocus(for:"在线")) }
        } else if route.tab == "设置" {
            Text("设备与传输").font(.title.bold())
            if !Profiles.primary { Text("切回主档案后可管理设备同步和存储。") }
            else {
            Button("从 Mac 接收漫画") { receive(false) }
            Button("设备信息与配对") { receive(true) }
            StoragePanel(items:items) { reload += 1 }
            }
        } else if items.isEmpty {
            Text("图库还是空的").font(.title.bold())
            Button("从 Mac 接收第一部漫画") { receive(false) }
        } else if route.tab == "首页" {
            let index = Dictionary(uniqueKeysWithValues:items.map { ($0.id,$0) })
            let recent = resume.compactMap { index[$0.id] }
            if let hero = recent.first ?? items.first { banner(hero) }
            if !recent.isEmpty { row("继续阅读",recent) }
            row("最近更新",items)
            row("我的收藏",items.filter { saved.contains($0.key) })
        } else if route.tab == "收藏" {
            bookmarks
            let picks = items.filter { saved.contains($0.key) }
            Text("我的收藏  ·  \(picks.count)").font(.headline)
            if picks.isEmpty { Text("在作品详情中选择「收藏」，或长按封面添加。").foregroundStyle(.secondary) }
            grid(picks)
        } else {
            filters
            let result = matches
            Text("\(result.count) 部作品").font(.headline)
            if result.isEmpty {
                Text("没有匹配的作品").foregroundStyle(.secondary)
                Button("清除筛选") { route.query = ""; route.status = "全部"; route.genre = "全部分类" }
            }
            grid(result)
        }
    }
    private func summary(_ item:GalleryEntry) -> some View {
        VStack(alignment:.leading,spacing:14) {
            Text(item.info.title).font(.system(size:58,weight:.bold)).lineLimit(1).minimumScaleFactor(0.65)
            if !item.credits.isEmpty { Text(item.credits).font(.callout).lineLimit(1) }
            else if let chapter = item.start, let label = item.labels[chapter], label != item.info.title {
                Text(label).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            let count = item.trail.chapters.count
            let ratio = Double(item.completed)/Double(max(1,count))
            Text("已读 \(item.completed) / \(count) 话   ·   \(Int(ratio*100))%").font(.callout)
            ProgressView(value:ratio).tint(.orange).frame(width:540)
        }
    }
    @ViewBuilder private func startButton(_ item:GalleryEntry) -> some View {
        if let url = item.start {
            Button { read(url,"start") } label: {
                Label(item.status == "已读" ? "重新打开" : item.latest == nil ? "开始阅读" : "继续阅读",systemImage:"play.fill")
            }.focused($focus,equals:"start").id("start")
        }
    }
    private func banner(_ item:GalleryEntry) -> some View {
        VStack(alignment:.leading,spacing:30) {
            summary(item)
            HStack(spacing:36) {
                startButton(item)
                Button("详情") { details(item,from:"info") }.focused($focus,equals:"info").id("info")
            }
        }.frame(width:850,alignment:.leading).padding(.leading,56)
            .frame(maxWidth:.infinity,minHeight:350,alignment:.leading)
            .background { Spotlight(entry:item,showcase:true) }.focusSection()
    }
    private func favoriteButton(_ item:GalleryEntry) -> some View {
        Button { favorite(item) } label: {
            let active = saved.contains(item.key)
            Label(active ? "取消收藏" : "收藏",systemImage:active ? "heart.fill" : "heart")
        }
    }
    private func detail(_ item:GalleryEntry) -> some View {
        VStack(alignment:.leading,spacing:34) {
            HStack(spacing:52) {
                Cover(folder:item.id).frame(width:260,height:372)
                VStack(alignment:.leading,spacing:30) {
                    summary(item)
                    HStack(spacing:34) {
                        startButton(item)
                        favoriteButton(item)
                        Menu("更多") { actions(item.id) }
                        Button("返回",action:back)
                    }
                }
                Spacer()
            }.padding(30).background { Spotlight(entry:item).opacity(0.45) }.focusSection()
            HStack(spacing:38) {
                Text("章节  ·  \(item.trail.chapters.count)").font(.headline)
                Spacer()
                Button(route.reverse ? "倒序" : "正序") { route.reverse.toggle() }
                Button(listMode ? "显示封面" : "显示列表") { listMode.toggle() }
            }.font(.callout)
            let chapters = route.reverse ? Array(item.trail.chapters.reversed()) : item.trail.chapters
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:32),count:listMode ? 2 : 5),spacing:30) {
                ForEach(chapters,id:\.self) { url in
                    let key = "chapter"+url.lastPathComponent
                    Button { read(url,key) } label: {
                        VStack(spacing:6) {
                            if !listMode { Cover(folder:url).transition(.opacity) }
                            HStack {
                                Text(item.labels[url] ?? "")
                                    .lineLimit(listMode ? 2 : 1,reservesSpace:listMode)
                                    .minimumScaleFactor(listMode ? 1 : 0.67)
                                Spacer()
                                if item.trail.records[url]?.completed == true { Image(systemName:"checkmark.circle.fill") }
                                else if item.fresh.contains(url.lastPathComponent) { Text("新").bold() }
                                else if item.trail.records[url]?.readAt != nil { Image(systemName:"book.fill") }
                            }.font(.callout).padding(16).background(.white.opacity(0.11),in:RoundedRectangle(cornerRadius:10))
                        }
                    }.buttonStyle(LibraryButtonStyle(compact:listMode)).focused($focus,equals:key).id(key)
                        .contextMenu { actions(url) }
                }
            }.padding(.vertical,12)
                .animation(reduced ? nil : .timingCurve(0.22,0.75,0.26,1,duration:0.28),value:listMode)
                .animation(reduced ? nil : .easeInOut(duration:0.22),value:route.reverse)
        }
    }
    private func row(_ title:String,_ entries:[GalleryEntry]) -> some View {
        VStack(alignment:.leading,spacing:0) {
            Text(title).font(.headline)
            if entries.isEmpty { Text("在详情页收藏喜欢的漫画").font(.callout).foregroundStyle(.secondary).padding(.top,16) }
            ScrollViewReader { horizontal in
                ScrollView(.horizontal,showsIndicators:false) {
                    LazyHStack(spacing:36) {
                        ForEach(entries) { item in
                            card(item,section:title).frame(width:240)
                        }
                    }.padding(.vertical,24).padding(.horizontal,16)
                }.onAppear {
                    if let key = route.restore, key.hasPrefix(title) { horizontal.scrollTo(key,anchor:.center) }
                }
            }
        }.focusSection()
    }
    private func grid(_ entries:[GalleryEntry]) -> some View {
        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:36),count:6),spacing:40) {
            ForEach(entries) { item in card(item,section:"grid") }
        }.padding(.vertical,16)
    }
    private func card(_ item:GalleryEntry,section:String) -> some View {
        let key = section+item.key
        let recent = section == "继续阅读" ? resume.first { $0.id == item.id } : nil
        return Button {
            if let recent { read(recent.chapter,key) }
            else { details(item,from:key) }
        } label: {
            VStack(alignment:.leading,spacing:10) {
                Cover(folder:item.id).id(revision)
                    .overlay(alignment:.topTrailing) {
                        HStack {
                            if saved.contains(item.key) { Image(systemName:"heart.fill").foregroundStyle(.orange) }
                            if !item.fresh.isEmpty { Text("+\(item.fresh.count) 话") }
                        }.font(.caption.bold()).padding(9).background(.black.opacity(0.68),in:Capsule())
                            .padding(10).opacity(saved.contains(item.key) || !item.fresh.isEmpty ? 1 : 0)
                    }
                Text(item.info.title).font(.system(size:26,weight:.semibold)).lineLimit(1).minimumScaleFactor(0.78)
                Text(recent?.detail ?? "\(item.status)  ·  \(item.trail.chapters.count) 话")
                    .font(.system(size:22)).foregroundStyle(.secondary).lineLimit(1)
            }.padding(6)
        }.buttonStyle(LibraryButtonStyle(compact:false)).focused($focus,equals:key).id(key)
        .contextMenu {
            Button("查看详情") { details(item,from:key) }
            favoriteButton(item)
            if let recent { Button("从继续阅读移除") { recent.hide(); reload += 1 } }
            actions(item.id)
        }
    }
    @ViewBuilder private var filters: some View {
        if route.tab == "搜索" { TextField("搜索名称、译名、作者或汉化组",text:$route.query) }
        HStack(spacing:32) {
            if route.tab == "分类" {
                Menu(route.genre) {
                    ForEach(["全部分类"] + Set(items.map(\.genre)).sorted(),id:\.self) { genre in
                        Button(genre) { route.genre = genre }
                    }
                }
            }
            ForEach(["全部","未读","阅读中","已读"],id:\.self) { status in
                Button { route.status = status } label: {
                    HStack { if status == route.status { Image(systemName:"checkmark") }; Text(status) }
                }
            }
            Spacer()
            Menu("排序 · " + route.sort) {
                ForEach(["最近添加","最近阅读","名称"],id:\.self) { sort in
                    Button(sort) { route.sort = sort }
                }
            }
        }.font(.callout).padding(.vertical,14)
    }
    @ViewBuilder private var bookmarks: some View {
        let list = PageMark.list(marks)
        Text("书签  ·  \(list.count)").font(.headline)
        if list.isEmpty { Text("阅读时按确认，再选择书签图标。").font(.callout).foregroundStyle(.secondary) }
        else {
            ScrollView(.horizontal,showsIndicators:false) {
                LazyHStack(spacing:30) {
                    ForEach(list) { mark in
                        let item = items.first { $0.key == mark.root }
                        let chapter = item?.trail.chapters.first { mark.matches($0) }
                        let key = "mark"+mark.id
                        Button {
                            if let chapter { read(chapter,key,mark:mark) }
                            else { marks = mark.toggle(in:marks); PersonalState.touch(mark.root) }
                        } label: {
                            VStack(alignment:.leading,spacing:10) {
                                Label(item?.info.title ?? mark.root,systemImage:"bookmark.fill")
                                Text(chapter.flatMap { item?.labels[$0] }.map { $0+" · 第\(mark.page+1)页" } ?? "文件已移除 · 清理书签").font(.caption)
                            }.lineLimit(1).frame(width:410,alignment:.leading).padding(22)
                             .background(.white.opacity(0.1),in:RoundedRectangle(cornerRadius:10))
                        }.buttonStyle(LibraryButtonStyle(compact:true)).focused($focus,equals:key).id(key)
                        .contextMenu { Button("移除书签") { marks = mark.toggle(in:marks); PersonalState.touch(mark.root) } }
                    }
                }.padding(12)
            }.focusSection()
        }
    }
}
#endif
