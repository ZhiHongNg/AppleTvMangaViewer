import Foundation
import SwiftUI
import CryptoKit
import Network

enum Storage {
    static let chunks = URL.cachesDirectory.appending(path:"MangaReader/Partial")
    static let online = URL.cachesDirectory.appending(path:"MangaReader/Online")
    static func files(_ root:URL) -> [URL] {
        guard let list = fm.enumerator(at:root,includingPropertiesForKeys:[.isRegularFileKey,.fileSizeKey,.contentModificationDateKey,.isSymbolicLinkKey]) else { return [] }
        return list.compactMap { value in
            guard let url = value as? URL, let info = try? url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
                  info.isRegularFile == true,info.isSymbolicLink != true else { return nil }
            return url
        }
    }
    static func size(_ url:URL) -> Int64 { Int64((try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
    static func bytes(_ url:URL) -> Int64 { files(url).reduce(0){$0+size($1)} }
    static func label(_ size:Int64) -> String { ByteCountFormatter.string(fromByteCount:size,countStyle:.file) }
    static func part(_ hash:String) -> URL {
        chunks.appendingPathComponent(Data(SHA256.hash(data:Data(hash.utf8))).map{String(format:"%02x",$0)}.joined())
    }
    static func trim(limit:Int64) {
        let cache = (files(ReaderCache.root)+files(chunks)+files(online).filter{$0.pathExtension == "page"}).map {
            ($0,size($0),(try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast)
        }
        var total = cache.reduce(Int64(0)){$0+$1.1}
        guard total>limit else { return }
        for (file,size,_) in cache.sorted(by:{$0.2<$1.2}) where total>limit {
            if (try? fm.removeItem(at:file)) != nil { total -= size }
        }
    }
    static func enforce() {
        let mb = UserDefaults.standard.integer(forKey:"cacheMB")
        if mb>0 { trim(limit:Int64(mb)*1048576) }
    }
    // Replace exact duplicates with same-volume clones. Each path remains independently writable.
    static func deduplicate(_ root:URL) throws -> Int {
        var known = [Data:URL](), count = 0
        for file in files(root) where !file.lastPathComponent.hasPrefix(".") && size(file)<=maxPage {
            let data = try Data(contentsOf:file,options:.mappedIfSafe)
            let hash = Data(SHA256.hash(data:data))
            guard let original = known[hash] else { known[hash] = file; continue }
            let temp = file.deletingLastPathComponent().appendingPathComponent("."+UUID().uuidString)
            guard clonefile(original.path,temp.path,0) == 0 else { continue }
            defer { try? fm.removeItem(at:temp) }
            if fm.contentsEqual(atPath:temp.path,andPath:file.path) && rename(temp.path,file.path) == 0 { count += 1 }
        }
        return count
    }
}

struct SyncPolicy {
    var mode = "全部同步"
    var count = 3
    var manual = Set<URL>()
    static let modes = ["全部同步","仅未读章节","最近章节","阅读窗口","手动选择"]
    func chapters(_ urls:[URL]) -> [URL] {
        switch mode {
        case "仅未读章节": return urls.filter { ReadingProgress.load($0)?.completed != true }
        case "最近章节": return Array(urls.suffix(max(1,count)))
        case "阅读窗口":
            let trail = ReadingTrail(urls)
            let position = trail.resume.flatMap { urls.firstIndex(of:$0) } ?? 0
            return urls.enumerated().compactMap { abs($0.offset-position)<=count ? $0.element : nil }
        case "手动选择": return urls.filter(manual.contains)
        default: return urls
        }
    }
}

struct PersonalState: Codable,Equatable {
    let favorite:Bool
    let marks:[PageMark]
    let modified:Date
    let layout:ReadingLayout?
    let layoutDate:Date
    var isValid: Bool {
        layout?.isValid != false && marks.allSatisfy(\.isValid)
    }

    static func touch(_ key:String) { guard Profiles.primary else { return }; UserDefaults.standard.set(Date(),forKey:"personal."+key) }
    static func read(_ root:URL) -> Self {
        let d = UserDefaults.standard, name = root.lastPathComponent, key = ReadingLayout.key(for:root)
        let favorites = (try? JSONDecoder().decode(Set<String>.self,from:d.data(forKey:"tv.favorites") ?? Data())) ?? []
        let marks = PageMark.list(d.data(forKey:"tv.pageMarks") ?? Data()).filter{$0.root == name}
        return Self(favorite:favorites.contains(name),marks:marks,modified:d.object(forKey:"personal."+name) as? Date ?? .distantPast,
                    layout:d.data(forKey:key) == nil ? nil : ReadingLayout.load(key),layoutDate:d.object(forKey:"modified."+key) as? Date ?? .distantPast)
    }
    func merge(_ other:Self) -> Self {
        let newest = modified > other.modified ? self : other
        let legacy = modified == .distantPast && other.modified == .distantPast
        var combined = newest.marks
        if legacy {
            // Before edit timestamps, both devices could have independent bookmarks.
            var seen = Set<String>()
            combined = (marks + other.marks).filter { seen.insert($0.id).inserted }
        }
        let style = layoutDate > other.layoutDate || (layoutDate == other.layoutDate && layout != nil) ? self : other
        return Self(favorite:legacy ? favorite || other.favorite : newest.favorite,marks:combined,modified:newest.modified,layout:style.layout,layoutDate:style.layoutDate)
    }
    func install(_ root:URL) {
        let d = UserDefaults.standard, name = root.lastPathComponent, key = ReadingLayout.key(for:root)
        let state = Self.read(root).merge(self)
        var favorites = (try? JSONDecoder().decode(Set<String>.self,from:d.data(forKey:"tv.favorites") ?? Data())) ?? []
        if state.favorite { favorites.insert(name) } else { favorites.remove(name) }
        var list = PageMark.list(d.data(forKey:"tv.pageMarks") ?? Data()).filter{$0.root != name}
        for var mark in state.marks where mark.isValid {
            mark.root = name
            list.append(mark)
        }
        d.set(try? JSONEncoder().encode(favorites),forKey:"tv.favorites")
        d.set(try? JSONEncoder().encode(list),forKey:"tv.pageMarks")
        d.set(state.modified,forKey:"personal."+name)
        if let value = state.layout { value.save(key) } else if state.layoutDate != .distantPast { d.removeObject(forKey:key) }
        d.set(state.layoutDate,forKey:"modified."+key)
    }
}

struct ShelfTitle: Codable,Identifiable {
    let id:UUID
    let name:String
    let chapters:[ShelfChapter]
}
struct ShelfChapter: Codable,Identifiable {
    let id:UUID
    let name:String
}
struct ShelfPage:Codable {
    let ratio:CGFloat
    let token:String
}
struct ShelfCall: Codable {
    let verb:String
    var chapter:UUID?
    var number:Int?
    var token:String?
    var progress:ReadingProgress?
}

#if os(macOS)
@MainActor final class MangaHost:ObservableObject {
    @Published var active = false
    @Published var status = "仅限已配对设备"
    private var server:NWListener?
    private var chapters = [UUID:URL]()
    private var connections = [UUID:Channel]()
    func stop() {
        server?.cancel()
        server = nil
        for connection in connections.values { connection.close() }
        connections.removeAll()
        chapters.removeAll()
        active = false
        status = "共享已关闭"
    }
    func start() {
        stop()
        do {
            let listener = try NWListener(using:.tcp,on:49877)
            let tag = Identity.tag(try Identity.load().publicKey.rawRepresentation)
            listener.service = NWListener.Service(name:"MangaDex · "+tag,type:"_mangashelf._tcp")
            server = listener
            active = true
            status = "正在启动…"
            listener.stateUpdateHandler = { [weak self,weak listener] state in
                Task { @MainActor in
                    guard let self,let listener,self.server === listener else { return }
                    switch state {
                    case .ready: self.status = "共享中 · 仅限已配对设备"
                    case .failed(let error): self.stop(); self.status = error.localizedDescription
                    default:break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self,weak listener] socket in
                Task { @MainActor in
                    guard let self,let listener,self.server === listener,self.connections.count<16 else { socket.cancel(); return }
                    await self.respond(socket)
                }
            }
            listener.start(queue:.main)
        } catch { stop(); status = error.localizedDescription }
    }
    nonisolated static func catalog() throws -> ([ShelfTitle],[UUID:URL]) {
        var books = [ShelfTitle](), paths = [UUID:URL]()
        for root in orderedFolders(library) {
            let id = try OutgoingBook.identifier(root)
            let parts = try (isSeries(root) ? orderedFolders(root) : [root]).map { folder in
                let key = try OutgoingBook.identifier(folder)
                guard paths[key] == nil else { throw PairError("作品标识重复") }
                paths[key] = folder
                return ShelfChapter(id:key,name:bookTitle(folder))
            }
            if !parts.isEmpty { books.append(ShelfTitle(id:id,name:bookTitle(root),chapters:parts)) }
        }
        let mounted = try MountedShelf.catalog()
        books.insert(contentsOf:mounted.0,at:0)
        paths.merge(mounted.1) { old,_ in old }
        return (books,paths)
    }
    private func respond(_ socket:NWConnection) async {
        let id = UUID(), pipe = Channel(socket)
        connections[id] = pipe
        defer { pipe.close(); connections[id] = nil }
        do {
            let peer = try await pipe.handshake(Identity.load(),client:false)
            let known = UserDefaults.standard.dictionary(forKey:"pairedReaders") as? [String:Data] ?? [:]
            guard known.values.contains(peer) else { return }
            let request = try JSONDecoder().decode(ShelfCall.self,from:await pipe.read(4096,timeout:10))
            guard active else { return }
            if request.verb == "catalog" || chapters.isEmpty {
                let result = try await Task.detached { try Self.catalog() }.value
                guard connections[id] != nil else { return }
                chapters = result.1
                if request.verb == "catalog" { try await pipe.write(JSONEncoder().encode(result.0)); return }
            }
            guard let key = request.chapter,let folder = chapters[key] else { return }
            let response = try await Task.detached { try Self.answer(request,folder,key) }.value
            try await pipe.write(response)
        } catch { if active { status = "请求中断 · 共享仍开启" } }
    }
    nonisolated static func answer(_ request:ShelfCall,_ folder:URL,_ key:UUID) throws -> Data {
        let marker = folder.appendingPathComponent(".sync-id")
        let external = MountedShelf.contains(folder) && MountedShelf.identity(folder) == key
        if !external {
            guard folder.resolvingSymlinksInPath().path.hasPrefix(library.resolvingSymlinksInPath().path+"/"),
                  (try? String(contentsOf:marker,encoding:.utf8)) == key.uuidString else { throw CocoaError(.fileReadNoSuchFile) }
        }
        if request.verb == "progress" {
            if external { return try MountedShelf.progress(key,request.progress) }
            if let record = request.progress { try record.save(folder) }
            return try JSONEncoder().encode(ReadingProgress.load(folder) ?? ReadingProgress())
        }
        let pages = try Page.chapter(folder)
        func signature(_ page:Page) -> String { digest(Data((page.id.lastPathComponent+(ReaderCache.stamp(page.id) ?? "")).utf8)) }
        if request.verb == "pages" {
            return try JSONEncoder().encode(pages.map { ShelfPage(ratio:$0.ratio,token:signature($0)) })
        }
        guard request.verb == "image",let index = request.number,pages.indices.contains(index),
              signature(pages[index]) == request.token, try FileStamp(pages[index].id).size <= maxPage else { throw CocoaError(.fileReadCorruptFile) }
        return try Data(contentsOf:pages[index].id,options:.mappedIfSafe)
    }
}
#endif

#if os(tvOS)
struct RemoteSource: Codable, Sendable {
    let address:String
    let key:UUID
    static func read(_ folder:URL) -> Self? {
        guard folder.path.hasPrefix(Storage.online.path+"/") else { return nil }
        return try? JSONDecoder().decode(Self.self,from:Data(contentsOf:folder.appendingPathComponent(".source")))
    }
    static func progressSource(_ folder:URL) -> Self? {
        guard Profiles.primary else { return nil }
        if let remote = read(folder) { return remote }
        let d = UserDefaults.standard
        guard d.bool(forKey:"progressAuto"),let address = d.string(forKey:"shelfAddress"),
            let text = try? String(contentsOf:folder.appendingPathComponent(".progress-id"),encoding:.utf8),
            let key = UUID(uuidString:text) else { return nil }
        return Self(address:address,key:key)
    }
    static func call(_ address:String,_ request:ShelfCall) async throws -> Data {
        let endpoint:NWEndpoint
        if address.hasPrefix("MangaDex · ") { endpoint = .service(name:address,type:"_mangashelf._tcp",domain:"local.",interface:nil) }
        else if let ip = IPv4Address(address) { endpoint = .hostPort(host:.ipv4(ip),port:49877) }
        else { throw PairError("请选择 Mac 或输入局域网 IPv4 地址") }
        let pipe = Channel(NWConnection(to:endpoint,using:.tcp))
        defer { pipe.close() }
        return try await withTaskCancellationHandler(operation:{
            let peer = try await pipe.handshake(Identity.load(),client:true)
            let known = UserDefaults.standard.dictionary(forKey:"pairedReaders") as? [String:Data] ?? [:]
            guard known[Identity.tag(peer)] == peer else { throw PairError("请先通过接收漫画与 Mac 配对") }
            try await pipe.write(JSONEncoder().encode(request))
            return try await pipe.read(maxPage,timeout:25)
        },onCancel:{pipe.close()})
    }
    func prepare(_ folder:URL) async throws -> [Page] {
        let file = folder.appendingPathComponent(".pages")
        let index:[ShelfPage]
        do {
            let result = try await Self.call(address,ShelfCall(verb:"pages",chapter:key))
            let items = try JSONDecoder().decode([ShelfPage].self,from:result)
            guard items.count<=15000,items.allSatisfy({$0.ratio>0 && $0.ratio<10000 && $0.token.utf8.count<128}) else { throw CocoaError(.fileReadCorruptFile) }
            try result.write(to:file,options:.atomic)
            index = items
        } catch {
            index = try JSONDecoder().decode([ShelfPage].self,from:Data(contentsOf:file))
        }
        return index.enumerated().map { number,item in
            let path = Storage.part(item.token).lastPathComponent+".page"
            return Page(id:folder.appendingPathComponent(path),ratio:item.ratio,remote:RemoteImage(source:self,number:number,token:item.token))
        }
    }
    func exchange(_ folder:URL) async throws {
        guard Profiles.primary else { return }
        let local = ReadingProgress.load(folder)
        let bytes = try await Self.call(address,ShelfCall(verb:"progress",chapter:key,progress:local))
        guard Profiles.primary,!Task.isCancelled else { return }
        let merged = try JSONDecoder().decode(ReadingProgress.self,from:bytes)
        if merged != local && merged != ReadingProgress() { try merged.save(folder) }
    }
}
struct RemoteImage:Sendable {
    let source:RemoteSource
    let number:Int
    let token:String
}
extension Page {
    static func readingPages(_ folder:URL) async throws -> [Page] {
        if let source = RemoteSource.read(folder) { return try await source.prepare(folder) }
        return try chapter(folder)
    }
    func fetch() async throws {
        guard let remote,!fm.fileExists(atPath:id.path) else { return }
        try Task.checkCancellation()
        let data = try await RemoteSource.call(remote.source.address,ShelfCall(verb:"image",chapter:remote.source.key,number:remote.number,token:remote.token))
        guard CGImageSourceCreateWithData(data as CFData,nil) != nil else { throw CocoaError(.fileReadCorruptFile) }
        try data.write(to:id,options:.atomic)
    }
}
@MainActor final class ShelfClient:ObservableObject {
    @Published var address = UserDefaults.standard.string(forKey:"shelfAddress") ?? ""
    @Published var hosts = [String]()
    @Published var catalog = [ShelfTitle]()
    @Published var status = "在已配对的 Mac 上开启「共享图库」"
    @Published var busy = false
    private var browser:NWBrowser?
    private var operation:Task<Void,Never>?
    func discover() {
        browser?.cancel()
        let scan = NWBrowser(for:.bonjour(type:"_mangashelf._tcp",domain:nil),using:.tcp)
        browser = scan
        scan.browseResultsChangedHandler = { [weak self] results,_ in
            Task { @MainActor in
                let known = UserDefaults.standard.dictionary(forKey:"pairedReaders") as? [String:Data] ?? [:]
                self?.hosts = results.compactMap {
                    if case let .service(name,_,_,_) = $0.endpoint,known.keys.contains(where:{name.hasSuffix($0)}) { return name }
                    return nil
                }.sorted()
            }
        }
        scan.start(queue:.main)
        if !address.isEmpty { cached() }
    }
    func stop() { browser?.cancel(); operation?.cancel() }
    var cache:URL { Storage.online.appendingPathComponent(Storage.part(address).lastPathComponent) }
    func cached() {
        catalog = (try? JSONDecoder().decode([ShelfTitle].self,from:Data(contentsOf:cache.appendingPathComponent(".catalog")))) ?? []
        if !catalog.isEmpty { status = "上次目录 · 可打开已缓存页面" }
    }
    func connect() {
        guard !busy else { return }
        busy = true
        status = "正在获取目录…"
        operation = Task {
            defer { busy = false }
            do {
                let data = try await RemoteSource.call(address,ShelfCall(verb:"catalog"))
                let titles = try JSONDecoder().decode([ShelfTitle].self,from:data)
                guard Set(titles.map(\.id)).count == titles.count, titles.allSatisfy({Set($0.chapters.map(\.id)).count == $0.chapters.count}) else { throw CocoaError(.fileReadCorruptFile) }
                try fm.createDirectory(at:cache,withIntermediateDirectories:true)
                try data.write(to:cache.appendingPathComponent(".catalog"),options:.atomic)
                UserDefaults.standard.set(address,forKey:"shelfAddress")
                catalog = titles
                status = "已连接 · \(catalog.count) 部漫画"
            } catch { cached(); status = "连接失败 · 可查看已缓存内容" }
        }
    }
    func access(_ book:ShelfTitle,download:Bool,open:@escaping(URL)->Void) {
        guard !busy else { return }
        busy = true
        let base = cache.appendingPathComponent(book.id.uuidString,isDirectory:true)
        operation = Task {
            defer { busy = false }
            do {
                try fm.createDirectory(at:base,withIntermediateDirectories:true)
                try markSeries(base)
                try MangaInfo(title:book.name).save(base)
                var chapters = [URL]()
                for chapter in book.chapters {
                    let url = base.appendingPathComponent(chapter.id.uuidString,isDirectory:true)
                    try fm.createDirectory(at:url,withIntermediateDirectories:true)
                    try MangaInfo(title:chapter.name).save(url)
                    try JSONEncoder().encode(RemoteSource(address:address,key:chapter.id)).write(to:url.appendingPathComponent(".source"),options:.atomic)
                    try Data(chapter.id.uuidString.utf8).write(to:url.appendingPathComponent(".progress-id"),options:.atomic)
                    chapters.append(url)
                }
                let names = chapters.map(\.lastPathComponent)
                UserDefaults.standard.set(names,forKey:base.path)
                try JSONEncoder().encode(names).write(to:base.appendingPathComponent(".order"),options:.atomic)
                guard let first = chapters.first else { throw CocoaError(.fileReadNoSuchFile) }
                if !download {
                    let target = ReadingTrail(chapters).resume ?? first
                    if let source = RemoteSource.read(target) { try? await source.exchange(target) }
                    if !Task.isCancelled { open(target) }
                    return
                }
                let temp = try stage()
                defer { try? fm.removeItem(at:temp) }
                try markSeries(temp)
                try MangaInfo(title:book.name).save(temp)
                for (i,folder) in chapters.enumerated() {
                    let dest = temp.appendingPathComponent(String(format:"chapter-%05d",i+1))
                    try fm.createDirectory(at:dest,withIntermediateDirectories:true)
                    try MangaInfo(title:book.chapters[i].name).save(dest)
                    try Data(book.chapters[i].id.uuidString.utf8).write(to:dest.appendingPathComponent(".progress-id"))
                    let pages = try await Page.readingPages(folder)
                    guard !pages.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                    for (n,page) in pages.enumerated() {
                        try Task.checkCancellation()
                        status = "下载第 \(i+1) 话 · \(n+1) / \(pages.count) 页"
                        try await page.fetch()
                        try fm.copyItem(at:page.id,to:dest.appendingPathComponent(String(format:"%05d.img",n+1)))
                    }
                }
                _ = try finish(temp,validName(book.name) ? book.name : book.id.uuidString)
                status = "已下载到本机图库 · "+book.name
            } catch { status = "未完成 · "+error.localizedDescription }
        }
    }
}
#endif

#if !os(tvOS)
extension Page {
    static func readingPages(_ folder:URL) async throws -> [Page] { try chapter(folder) }
    func fetch() async throws {}
}
#endif

#if os(tvOS)
struct OnlinePanel:View {
    @StateObject private var client = ShelfClient()
    @State private var search = ""
    let reload:()->Void
    let open:(URL)->Void
    var body: some View {
        VStack(alignment:.leading,spacing:24) {
            Text("局域网图库").font(.title.bold())
            Text(client.status).foregroundStyle(.secondary)
            HStack(spacing:24) {
                TextField("Mac 的 IPv4 地址",text:$client.address).onChange(of:client.address) { _,_ in client.cached() }
                Menu("已配对的 Mac") {
                    ForEach(client.hosts,id:\.self) { name in Button(name) { client.address = name; client.connect() } }
                }.disabled(client.hosts.isEmpty)
                Button("连接",action:client.connect)
            }.disabled(client.busy)
            if client.busy { Button("取消") { client.stop(); client.discover() } }
            if !client.catalog.isEmpty {
                TextField("搜索远程漫画",text:$search)
                LazyVStack(spacing:24) {
                    ForEach(client.catalog.filter { search.isEmpty || $0.name.localizedStandardContains(search) }) { book in
                        HStack(spacing:32) {
                            VStack(alignment:.leading) {
                                Text(book.name).font(.headline).lineLimit(1)
                                Text("\(book.chapters.count) 话").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("在线阅读") { client.access(book,download:false,open:open) }
                            Button("下载到本机") { client.access(book,download:true,open:open) }
                        }.padding(24).background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:18))
                    }
                }.disabled(client.busy)
            }
        }.onChange(of:client.status) { _,value in if value.hasPrefix("已下载到本机图库") { reload() } }
        .onAppear { client.discover() }.onDisappear { client.stop() }
    }
}

struct StoragePanel:View {
    let items:[GalleryEntry]
    let reload:()->Void
    @AppStorage("cacheMB") private var limit = 0
    @AppStorage("progressAuto") private var auto = false
    @State private var sizes = [URL:Int64]()
    @State private var info = ""
    @State private var confirm:GalleryEntry?
    @State private var busy = false
    private func update(_ work:@escaping () throws -> String) {
        busy = true
        let snapshot = items
        Task {
            let result = await Task.detached {
                let message:String
                do { message = try work() } catch { message = error.localizedDescription }
                let sizes = Dictionary(uniqueKeysWithValues:snapshot.map { ($0.id,Storage.bytes($0.id)) })
                let bytes = Storage.bytes(ReaderCache.root)+Storage.bytes(Storage.chunks)+Storage.files(Storage.online).filter{$0.pathExtension == "page"}.reduce(0){$0+Storage.size($1)}
                return (sizes,message+"  ·  缓存 "+Storage.label(bytes))
            }.value
            (sizes,info) = result
            busy = false
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:26) {
            Text("本机存储 · "+Storage.label(sizes.values.reduce(0,+))).font(.title2.bold())
            Text(busy ? "正在整理…" : info).foregroundStyle(.secondary)
            HStack(spacing:26) {
                Menu(limit == 0 ? "缓存不限" : "缓存 \(limit) MB") {
                    ForEach([0,256,512,1024,2048],id:\.self) { mb in
                        Button(mb == 0 ? "不限" : "\(mb) MB") { limit = mb; update { Storage.trim(limit:mb == 0 ? Int64.max : Int64(mb)*1048576); return "已应用" } }
                    }
                }
                Button("清理缓存") { update { Storage.trim(limit:0); return "已清理预览、续传和在线图片" } }
                Button("合并重复资源") { update { "已克隆 \(try Storage.deduplicate(library)) 份相同资源" } }
            }
            Toggle("自动同步已配对 Mac 的阅读进度",isOn:$auto)
            Text("需先连接局域网图库。清理只影响电视副本，保留阅读记录和 Mac 原图。").font(.caption)
            ForEach(items) { item in
                HStack {
                    Text(item.info.title).lineLimit(1)
                    Spacer()
                    Text(Storage.label(sizes[item.id,default:0]))
                    Button("清理已读 · \(item.completed)") { confirm = item }.disabled(item.completed == 0)
                }
            }
        }.disabled(busy).onAppear { update { "共 \(items.count) 部" } }
        .alert("清理已读章节的电视图片？",isPresented:Binding(get:{confirm != nil},set:{if !$0 {confirm = nil}}),presenting:confirm) { item in
            Button("取消",role:.cancel) {}
            Button("清理",role:.destructive) {
                update {
                    for chapter in item.trail.chapters where ReadingProgress.load(chapter)?.completed == true {
                        if let record = ReadingProgress.load(chapter) { try record.save(chapter) }
                        for page in try Page.chapter(chapter) { try fm.removeItem(at:page.id) }
                    }
                    return "已清理已读图片，可重新同步"
                }
                reload()
            }
        } message: { item in Text(item.info.title+" · 未同步的图片请先确认有备份。") }
    }
}
#endif
