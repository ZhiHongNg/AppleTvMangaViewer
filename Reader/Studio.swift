#if os(macOS) || os(iOS)
import SwiftUI
import PDFKit
import CryptoKit

struct ImportDraft: Identifiable {
    let id = UUID()
    let title: String
    let folder: URL
    let pages: Int
    let chapters: [String]
    let issues: [String]
    let fingerprint: String
    var selected: Bool
    #if os(iOS)
    static let formats = ["zip","cbz","epub","pdf"]
    #else
    static let formats = ["zip","cbz","rar","cbr","epub","pdf"]
    #endif
    static let images = ["jpg","jpeg","png","webp","avif","gif","heic","tif","tiff","bmp","img"]

    #if os(macOS)
    // Stream a named member, never extract archive paths or links onto the filesystem.
    static func archive(_ url:URL,member:String? = nil) throws -> Data {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/bsdtar")
        p.arguments = member.map { ["-xOf",url.path,"--",$0] } ?? ["-tf",url.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { if p.isRunning { p.terminate() }; try? pipe.fileHandleForReading.close() }
        var result = Data()
        while let chunk = try pipe.fileHandleForReading.read(upToCount:65536), !chunk.isEmpty {
            guard result.count+chunk.count <= maxPage else { throw CocoaError(.fileReadTooLarge) }
            result.append(chunk)
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    #endif

    static func prepare(_ input:URL,at base:URL,seriesAllowed:Bool) throws -> Self {
        let directory = try input.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true
        let raw = (directory ? input : input.deletingPathExtension()).lastPathComponent
        let name = directory ? MangaInfo.read(input)?.title ?? raw : raw
        let out = base.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:out,withIntermediateDirectories:true)
        var errors = [String](), total = 0, bytes = 0, fingerprint = SHA256()
        func append(_ data:Data,_ label:String,_ destination:URL) throws {
            try Task.checkCancellation()
            bytes += data.count
            guard total < 15000, data.count <= maxPage, bytes <= 8_589_934_592 else { throw CocoaError(.fileReadTooLarge) }
            guard let src = CGImageSourceCreateWithData(data as CFData,nil),
                  CGImageSourceCreateThumbnailAtIndex(src,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:320] as CFDictionary) != nil,
                  CGImageSourceGetStatusAtIndex(src,0) == .statusComplete else {
                errors.append("损坏图片 " + label); return
            }
            try fm.createDirectory(at:destination,withIntermediateDirectories:true)
            total += 1
            let ext = (label as NSString).pathExtension.lowercased()
            try data.write(to:destination.appendingPathComponent(String(format:"%05d.",total)+(images.contains(ext) ? ext : "img")))
            fingerprint.update(data:Data(SHA256.hash(data:data)))
            if total == 1 { try saveCover(data,for:out) }
        }
        func unpack(_ file:URL,_ target:URL) throws {
            let ext = file.pathExtension.lowercased()
            if ext == "pdf" {
                guard let pdf = PDFDocument(url:file),!pdf.isLocked, pdf.pageCount <= 5000 else { throw CocoaError(.fileReadCorruptFile) }
                for i in 0..<pdf.pageCount {
                    try autoreleasepool {
                        guard let page = pdf.page(at:i) else { throw CocoaError(.fileReadCorruptFile) }
                        let rect = page.bounds(for:.cropBox)
                        let scale = 2800/max(1,rect.width,rect.height)
                        let image = page.thumbnail(of:CGSize(width:rect.width*scale,height:rect.height*scale),for:.cropBox)
                        #if os(iOS)
                        guard let data = image.jpegData(compressionQuality:0.93) else { throw CocoaError(.fileReadCorruptFile) }
                        #else
                        guard let cg = image.cgImage(forProposedRect:nil,context:nil,hints:nil),
                              let data = NSBitmapImageRep(cgImage:cg).representation(using:.jpeg,properties:[.compressionFactor:0.93]) else { throw CocoaError(.fileReadCorruptFile) }
                        #endif
                        try append(data,"\(i+1).jpg",target)
                    }
                }
            } else if formats.contains(ext) {
                #if os(iOS) || MOBILE_IMPORT_TEST
                let archive = try ComicArchive(file)
                let paths = try ext == "epub" ? archive.epubPages() : archive.paths.filter { path in
                    images.contains((path as NSString).pathExtension.lowercased()) &&
                    !path.split(separator:"/").contains { $0.hasPrefix(".") || $0 == "__MACOSX" }
                }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                guard paths.count <= 15000 else { throw CocoaError(.fileReadTooLarge) }
                let grouped = ext != "epub" && seriesAllowed && target == out &&
                    Set(paths.map { ($0 as NSString).deletingLastPathComponent }).count > 1
                for path in paths {
                    try autoreleasepool {
                        var dest = target
                        if grouped {
                            let group = path.split(separator:"/").dropLast().last.map(String.init) ?? "正文"
                            guard validName(group) else { throw CocoaError(.fileReadInvalidFileName) }
                            dest = target.appendingPathComponent(group,isDirectory:true)
                        }
                        try append(archive.read(path),path,dest)
                    }
                }
                #else
                if ext == "epub" {
                    let scratch = base.appendingPathComponent(UUID().uuidString)
                    try fm.createDirectory(at:scratch,withIntermediateDirectories:true)
                    defer { try? fm.removeItem(at:scratch) }
                    try ComicEPUB(url:file).unpack(to:scratch)
                    for page in try Page.chapter(scratch) { try append(Data(contentsOf:page.id),page.id.lastPathComponent,target) }
                    if let data = try? Data(contentsOf:coverFile(scratch)) { try saveCover(data,for:target) }
                } else {
                    let paths = String(decoding:try archive(file),as:UTF8.self).split(separator:"\n").map(String.init)
                        .filter { images.contains(($0 as NSString).pathExtension.lowercased()) && !$0.contains("__MACOSX/") }
                        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                    guard paths.count <= 15000 else { throw CocoaError(.fileReadTooLarge) }
                    let parents = Set(paths.map { ($0 as NSString).deletingLastPathComponent })
                    for path in paths {
                        let parts = path.components(separatedBy:"/").filter{$0 != "."}
                        guard parts.allSatisfy(validName),!path.contains("*"),!path.contains("?") else { throw CocoaError(.fileReadInvalidFileName) }
                        let group = parts.dropLast().last ?? "正文"
                        let dest = parents.count > 1 && seriesAllowed && target == out ? out.appendingPathComponent(group) : target
                        let escaped = path.replacingOccurrences(of:"[",with:"\\[")
                        try append(archive(file,member:escaped),path,dest)
                    }
                }
                #endif
            } else {
                try append(Data(contentsOf:file,options:.mappedIfSafe),file.lastPathComponent,target)
            }
        }
        if directory {
            let children = seriesAllowed ? folders(input) : []
            func members(_ dir:URL) throws -> [URL] {
                try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:.skipsHiddenFiles).filter {
                    let flags = try $0.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
                    return flags.isRegularFile == true && flags.isSymbolicLink != true && (images+formats).contains($0.pathExtension.lowercased())
                }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            }
            let direct = try members(input)
            let grouped = !children.isEmpty || direct.contains { formats.contains($0.pathExtension.lowercased()) }
            for file in direct {
                let group = formats.contains(file.pathExtension.lowercased()) ? file.deletingPathExtension().lastPathComponent : "正文"
                try unpack(file,grouped && seriesAllowed ? out.appendingPathComponent(group) : out)
            }
            for dir in children {
                for file in try members(dir) { try unpack(file,out.appendingPathComponent(dir.lastPathComponent)) }
            }
        } else { try unpack(input,out) }
        guard total > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let groups = folders(out)
        if !groups.isEmpty { try markSeries(out) }
        if directory, fm.fileExists(atPath:coverFile(input).path),
           let data = try? Data(contentsOf:coverFile(input),options:.mappedIfSafe) { try? saveCover(data,for:out) }
        let names = groups.map(\.lastPathComponent)
        let numbers = names.compactMap { Episode($0)?.number }.sorted()
        for (a,b) in zip(numbers,numbers.dropFirst()) where b>a+1 { errors.append(b == a+2 ? "疑缺第 \(a+1) 话" : "疑缺第 \(a+1)–\(b-1) 话") }
        let specials = names.filter{$0.contains("番外") || $0.contains("卷") || $0.lowercased().hasPrefix("vol")}
        if !specials.isEmpty { errors.append("卷 / 番外 " + specials.prefix(4).joined(separator:"、")) }
        let hash = Data(fingerprint.finalize()).base64EncodedString()
        try Data(hash.utf8).write(to:out.appendingPathComponent(".import-hash"))
        if directory, let info = MangaInfo.read(input) { try info.save(out) }
        return Self(title:validName(name) ? name : raw,folder:out,pages:total,chapters:names,issues:errors,fingerprint:hash,selected:true)
    }
}

#endif

#if os(macOS)
#if !CHECKS
struct ImportBatch: Identifiable {
    let id = UUID()
    let urls:[URL]
    let destination:URL
}
struct ImportPreview: View {
    let batch:ImportBatch
    let done:(String,[URL])->Void
    @State private var scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    @State private var drafts = [ImportDraft]()
    @State private var warnings = [String]()
    @State private var running = true
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Text("导入预览").font(.largeTitle.bold())
            Text("将写入「\(batch.destination == library ? "所有漫画" : bookTitle(batch.destination))」 · 跳过损坏图片，原文件保留").foregroundStyle(.secondary)
            if running { ProgressView("正在解码并检查重复内容…") }
            List {
                ForEach($drafts) { $entry in
                    HStack {
                        Toggle("",isOn:$entry.selected).labelsHidden()
                        Cover(folder:entry.folder).frame(width:56,height:80)
                        VStack(alignment:.leading,spacing:6) {
                            Text(entry.title).font(.headline)
                            Text("\(entry.chapters.count) 个章节目录 · \(entry.pages) 页").foregroundStyle(.secondary)
                            Text(entry.issues.prefix(4).joined(separator:"  ")).foregroundStyle(.orange)
                        }
                    }
                }
                ForEach(warnings.indices,id:\.self) { Text(warnings[$0]).foregroundStyle(.orange) }
            }
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("导入所选 \(drafts.filter(\.selected).count) 部") {
                    var names = [String]()
                    for item in drafts where item.selected {
                        do { names.append(try finish(item.folder,item.title,in:batch.destination).lastPathComponent) }
                        catch { warnings.append(item.title + " · " + error.localizedDescription) }
                    }
                    drafts.removeAll { !fm.fileExists(atPath:$0.folder.path) }
                    done("已导入 \(names.count) 部",names.map { batch.destination.appendingPathComponent($0,isDirectory:true) })
                    if !drafts.contains(where:\.selected) { dismiss() }
                }.disabled(running || !drafts.contains(where:\.selected)).buttonStyle(.borderedProminent).tint(.orange)
            }
        }.padding(24).frame(width:680,height:580).background(Color(white:0.12))
        .task {
            let base = scratch, input = batch
            let job = Task.detached {
                let existing = folders(input.destination)
                var titles = Set(existing.map(bookTitle))
                var hashes = Set(existing.compactMap { try? String(contentsOf:$0.appendingPathComponent(".import-hash"),encoding:.utf8) })
                var result = [ImportDraft](), failed = [String]()
                for url in input.urls {
                    if Task.isCancelled { break }
                    do {
                        var draft = try ImportDraft.prepare(url,at:base,seriesAllowed:input.destination == library)
                        let sameTitle = !titles.insert(draft.title).inserted
                        let sameContent = !hashes.insert(draft.fingerprint).inserted
                        if sameTitle || sameContent {
                            draft.selected = false
                            failed.append(draft.title + " · 可能重复，默认跳过")
                        }
                        result.append(draft)
                    } catch { failed.append(url.lastPathComponent + " · " + error.localizedDescription) }
                }
                return (result,failed)
            }
            let result = await withTaskCancellationHandler(operation:{await job.value},onCancel:{job.cancel()})
            if Task.isCancelled { try? fm.removeItem(at:base); return }
            (drafts,warnings) = result
            running = false
        }.onDisappear { if !running { try? fm.removeItem(at:scratch) } }
    }
}
#endif

#if !CHECKS
private struct SmartShelf: Codable, Identifiable {
    var id = UUID()
    let name:String
    let query:String
    let status:String
    let genre:String
}

struct Studio: View {
    let roots:[URL]
    let categorize:(Set<URL>,String)->Void
    let read:(URL,PageMark?)->Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @AppStorage("tv.favorites") private var favorites = Data()
    @AppStorage("tv.pageMarks") private var marks = Data()
    @AppStorage("smartShelves") private var shelves = Data()
    @State private var all = [GalleryEntry]()
    @State private var sizes = [URL:Int64]()
    @State private var selection = Set<URL>()
    @State private var query = ""
    @State private var status = "全部"
    @State private var genre = "全部分类"
    @State private var title = ""
    @State private var author = ""
    @State private var group = ""
    @State private var category = ""
    @State private var shelfName = ""
    @State private var grid = false
    @State private var editing = false
    @State private var onlyFavorites = false
    @State private var order = "最近添加"
    @State private var notice = ""
    @State private var refresh = 0
    private var rules:[SmartShelf] { (try? JSONDecoder().decode([SmartShelf].self,from:shelves)) ?? [] }
    private var saved:Set<String> { (try? JSONDecoder().decode(Set<String>.self,from:favorites)) ?? [] }
    private var results:[GalleryEntry] {
        let keys = saved
        return GalleryEntry.results(all,query:query,status:status,genre:genre,sort:order).filter { !onlyFavorites || keys.contains($0.key) }
    }
    private var chosen:[GalleryEntry] { results.filter { selection.contains($0.id) } }
    private func setFavorite(_ add:Bool) {
        var keys = saved
        for item in chosen {
            if add { keys.insert(item.key) } else { keys.remove(item.key) }
            PersonalState.touch(item.key)
        }
        favorites = (try? JSONEncoder().encode(keys)) ?? favorites
    }
    private func apply() {
        var count = 0
        do {
            for (i,book) in chosen.enumerated() {
                var info = book.info
                if !title.isEmpty { info.title = title.replacingOccurrences(of:"{标题}",with:info.title).replacingOccurrences(of:"{序号}",with:String(i+1)) }
                if !author.isEmpty { info.author = author }
                if !group.isEmpty { info.group = group }
                if !category.isEmpty { info.genre = category }
                try info.save(book.id)
                count += 1
            }
            if !category.isEmpty { categorize(Set(chosen.map(\.id)),category) }
            notice = "已更新 \(count) 部作品"
            title = ""; author = ""; group = ""; category = ""
        } catch { notice = "已更新 \(count) 部 · " + error.localizedDescription }
        editing = false
        refresh += 1
    }
    @State private var compact = false

    private var filters: some View {
        HStack {
            Picker("阅读状态",selection:$status) {
                ForEach(["全部","未读","阅读中","已读"],id:\.self) { Text($0) }
            }.labelsHidden()
            Picker("分类",selection:$genre) {
                ForEach(["全部分类"] + Set(all.map(\.genre)).sorted(),id:\.self) { Text($0) }
            }.labelsHidden()
            Toggle("收藏",isOn:$onlyFavorites)
            Menu("智能分类") {
                ForEach(rules) { rule in
                    Button(rule.name) { query = rule.query; status = rule.status; genre = rule.genre; onlyFavorites = false }
                }
                Menu("删除规则") {
                    ForEach(rules) { rule in Button(rule.name) { shelves = (try? JSONEncoder().encode(rules.filter{$0.id != rule.id})) ?? shelves } }
                }
            }.fixedSize()
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("资源管理").font(.title.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Text("\(results.count) 部 · " + ByteCountFormatter.string(fromByteCount:results.reduce(0){$0+sizes[$1.id,default:0]},countStyle:.file))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("排序",selection:$order) {
                    ForEach(["最近添加","最近阅读","名称"],id:\.self) { Text($0) }
                }.labelsHidden().fixedSize()
                Button(grid ? "列表" : "网格") { grid.toggle() }
            }
            if compact {
                TextField("搜索标题、作者、译名或汉化组",text:$query).textFieldStyle(.roundedBorder)
                filters
            } else {
                HStack {
                    TextField("搜索标题、作者、译名或汉化组",text:$query).textFieldStyle(.roundedBorder)
                    filters.fixedSize()
                }
            }
            HStack {
                TextField("智能分类名称",text:$shelfName).textFieldStyle(.roundedBorder)
                Button("保存智能分类") {
                    shelves = (try? JSONEncoder().encode(rules+[SmartShelf(name:shelfName,query:query,status:status,genre:genre)])) ?? shelves
                    shelfName = ""
                }.disabled(shelfName.isEmpty)
                Menu("我的书签") {
                    ForEach(PageMark.list(marks)) { mark in
                        if let item = all.first(where:{$0.key == mark.root}),let url = item.trail.chapters.first(where:mark.matches) {
                            Button(item.info.title + " · " + bookTitle(url) + " · 第\(mark.page+1)页") { dismiss(); read(url,mark) }
                        }
                    }
                }.fixedSize()
            }
            ZStack {
                if grid {
                    ScrollView {
                        LazyVGrid(columns:[GridItem(.adaptive(minimum:130))]) {
                            ForEach(results) { book in
                                Button {
                                    if !selection.insert(book.id).inserted { selection.remove(book.id) }
                                } label: {
                                    Cover(folder:book.id).overlay { if selection.contains(book.id) { RoundedRectangle(cornerRadius:12).strokeBorder(.orange,lineWidth:4) } }
                                }.buttonStyle(.plain)
                                .animation(reduceMotion ? nil : .easeOut(duration:0.14),value:selection.contains(book.id))
                            }
                        }
                    }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with:.offset(y:8)))
                } else if compact {
                    List(results,selection:$selection) { item in
                        HStack {
                            Cover(folder:item.id).frame(width:32,height:46)
                            VStack(alignment:.leading) {
                                Text(item.info.title).font(.headline).lineLimit(1)
                                Text(item.status + " · \(item.completed) / \(item.trail.chapters.count) 话")
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if saved.contains(item.key) { Image(systemName:"heart.fill") }
                        }.tag(item.id)
                    }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with:.offset(y:8)))
                } else {
                    Table(results,selection:$selection) {
                        TableColumn("封面") { item in Cover(folder:item.id).frame(width:44,height:64) }.width(56)
                        TableColumn("漫画名称") { item in
                            VStack(alignment:.leading) {
                                Text((saved.contains(item.key) ? "♥  " : "")+item.info.title).font(.headline)
                                Text(item.credits.isEmpty ? item.genre : item.credits).foregroundStyle(.secondary)
                            }
                        }
                        TableColumn("阅读状态") { item in Text(item.status) }.width(84)
                        TableColumn("已读 / 章节") { item in Text("\(item.completed) / \(item.trail.chapters.count)") }.width(90)
                        TableColumn("占用空间") { item in Text(ByteCountFormatter.string(fromByteCount:sizes[item.id,default:0],countStyle:.file)) }.width(100)
                    }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with:.offset(y:8)))
                }
            }
            .animation(.easeOut(duration:reduceMotion ? 0.12 : 0.22),value:grid)
            HStack {
                Button("全选") { selection = Set(results.map(\.id)) }
                Button("清空") { selection.removeAll() }
                Text("已选 \(chosen.count) 部").foregroundStyle(.secondary)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : .easeOut(duration:0.18),value:chosen.count)
                Spacer()
                if compact {
                    Menu("收藏") {
                        Button("添加收藏") { setFavorite(true) }
                        Button("取消收藏") { setFavorite(false) }
                    }.fixedSize().disabled(chosen.isEmpty)
                } else {
                    Button("收藏") { setFavorite(true) }.disabled(chosen.isEmpty)
                    Button("取消收藏") { setFavorite(false) }.disabled(chosen.isEmpty)
                }
                Button("批量编辑") { editing = true }.disabled(chosen.isEmpty).buttonStyle(.borderedProminent).tint(.orange)
            }
            if !notice.isEmpty { Text(notice).foregroundStyle(.orange) }
        }.padding(16)
        .frame(minWidth:380,idealWidth:820,minHeight:320,idealHeight:604)
        .onGeometryChange(for:Bool.self,of:{ $0.size.width < 680 }) { compact = $0 }
        .background(Color(white:0.12))
        .sheet(isPresented:$editing) {
            VStack(alignment:.leading,spacing:16) {
                Text("批量修改 \(chosen.count) 部作品").font(.title.bold())
                Text("留空保留原值。重命名只更新显示标题，文件夹和进度保持不变。")
                TextField("名称模板，例如 {序号} · {标题}",text:$title)
                TextField("作者",text:$author)
                TextField("汉化组",text:$group)
                TextField("分类",text:$category)
                HStack { Button("取消") { editing = false }; Spacer(); Button("保存",action:apply) }
            }.padding(24).frame(width:500)
        }
        .task(id:refresh) {
            let inputs = roots
            let snapshot = await Task.detached {
                (inputs.map(GalleryEntry.init),Dictionary(uniqueKeysWithValues:inputs.map{($0,Storage.bytes($0))}))
            }.value
            (all,sizes) = snapshot
        }
    }
}
#endif
#endif

#if os(iOS) || MOBILE_IMPORT_TEST
enum DocumentImport {
    static func load(_ url:URL) throws -> URL {
        guard url.isFileURL, (ImportDraft.formats + ImportDraft.images).contains(url.pathExtension.lowercased())
        else { throw CocoaError(.fileReadUnsupportedScheme) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let scratch = try stage()
        defer { try? fm.removeItem(at:scratch) }
        var error: NSError?
        var result: Result<ImportDraft,Error>?
        NSFileCoordinator().coordinate(readingItemAt:url,options:[],error:&error) { file in
            result = Result {
                let flags = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
                guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw CocoaError(.fileReadInvalidFileName) }
                return try ImportDraft.prepare(file,at:scratch,seriesAllowed:true)
            }
        }
        if let error { throw error }
        guard let draft = try result?.get() else { throw CocoaError(.fileReadUnknown) }
        if let failure = draft.issues.first(where:{ $0.hasPrefix("损坏图片 ") }) {
            throw NSError(domain:"DocumentImport",code:1,userInfo:[NSLocalizedDescriptionKey:failure])
        }
        return try finish(draft.folder,draft.title)
    }
}
#endif
