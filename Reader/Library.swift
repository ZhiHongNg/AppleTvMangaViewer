import Foundation
import ImageIO

let fm = FileManager.default
#if os(macOS) || os(iOS)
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
        pattern:
            #"(?i)^(?:(?:chapter|chap|ch|episode|ep|第)[\s._-]*)?([0-9]{1,5})(?:\s*[话話章回])?((?:[\s_：:（(\-].*|\.[0-9]+.*)?)$"#
    )

    init?(_ raw: String) {
        let text =
            raw.trimmingCharacters(in: .whitespaces).applyingTransform(.fullwidthToHalfwidth, reverse: false)
            ?? raw
        let name = text as NSString
        guard let match = Self.pattern.firstMatch(in: text, range: NSRange(location: 0, length: name.length)),
            let value = Int(name.substring(with: match.range(at: 1)))
        else { return nil }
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
        let left = a.lastPathComponent
        let right = b.lastPathComponent
        switch (Episode(left), Episode(right)) {
        case (let x?, let y?) where x.number != y.number: return x.number < y.number
        case (_?, nil): return true
        case (nil, _?): return false
        default: return left.localizedStandardCompare(right) == .orderedAscending
        }
    }
}

struct MangaInfo: Codable, Equatable {
    var title: String
    var author = ""
    var translation = ""
    var group: String?
    var genre: String?
    var publication: String?

    static func file(_ folder: URL) -> URL {
        folder.appendingPathComponent(".manga-info.json")
    }

    static func read(_ folder: URL) -> MangaInfo? {
        guard let data = try? Data(contentsOf: file(folder)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(_ folder: URL) throws {
        let clean = MangaInfo(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            author: author.trimmingCharacters(in: .whitespacesAndNewlines),
            translation: translation.trimmingCharacters(in: .whitespacesAndNewlines),
            group: group?.trimmingCharacters(in:.whitespacesAndNewlines),
            genre: genre?.trimmingCharacters(in:.whitespacesAndNewlines),
            publication: publication?.trimmingCharacters(in:.whitespacesAndNewlines))
        guard !clean.title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard Self.read(folder) != clean else { return }
        try encoder.encode(clean).write(to: Self.file(folder), options: .atomic)
    }
}

func bookTitle(_ folder: URL) -> String {
    if let info = MangaInfo.read(folder) { return info.title }
    let raw = folder.lastPathComponent
    return isSeries(folder) ? raw : Episode(raw)?.title ?? raw
}

func folders(_ root: URL) -> [URL] {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
    let items =
        (try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
    return items.filter {
        let info = try? $0.resourceValues(forKeys: keys)
        return info?.isDirectory == true && info?.isSymbolicLink == false
    }.sorted(by: Episode.ordered)
}

// Preserve natural episode order for folders absent from the saved order.
func orderedFolders(_ root: URL, defaults: UserDefaults = .standard) -> [URL] {
    #if os(tvOS)
    if root.path.hasPrefix(Storage.online.path+"/"),let bytes = try? Data(contentsOf:root.appendingPathComponent(".order")),
       let order = try? JSONDecoder().decode([String].self,from:bytes) {
        return order.filter { UUID(uuidString:$0) != nil }.map { root.appendingPathComponent($0,isDirectory:true) }
    }
    #endif
    let items = folders(root)
    let order = defaults.stringArray(forKey: root.path) ??
        (try? JSONDecoder().decode([String].self,from:Data(contentsOf:root.appendingPathComponent(".merge-order"))))
    guard let order, !order.isEmpty else { return items }
    var ranks = [String: Int]()
    for (index, name) in order.enumerated() where ranks[name] == nil {
        ranks[name] = index
    }
    return items.sorted {
        ranks[$0.lastPathComponent, default: .max] < ranks[$1.lastPathComponent, default: .max]
    }
}

func markSeries(_ folder: URL) throws { try Data().write(to: folder.appendingPathComponent(".series")) }
func isSeries(_ folder: URL) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(".series").path) }
func finish(_ staging: URL, _ name: String, in parent: URL = library) throws -> URL {
    guard validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
    var number = 1
    while true {
        let title = number == 1 ? name : "\(name) (\(number))"
        let url = parent.appendingPathComponent(title, isDirectory: true)
        if !fm.fileExists(atPath: url.path) {
            try fm.moveItem(at: staging, to: url)
            return url
        }
        number += 1
    }
}

func coverFile(_ folder: URL) -> URL {
    folder.appendingPathComponent(".cover")
}

let maxPage = 32 * 1024 * 1024

func saveCover(_ bytes: Data, for folder: URL) throws {
    guard bytes.count <= maxPage,
        let source = CGImageSourceCreateWithData(bytes as CFData, nil),
        CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 400,
            ] as CFDictionary) != nil
    else { throw CocoaError(.fileReadCorruptFile) }
    try bytes.write(to: coverFile(folder), options: .atomic)
}

#if os(macOS)
    func downloadCover(_ url: URL, for folder: URL) async throws {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw URLError(.unsupportedURL)
        }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let (stream, response) = try await URLSession.shared.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard response.expectedContentLength <= maxPage else { throw CocoaError(.fileReadTooLarge) }

        // Content-Length can be missing or refer to the compressed response.
        var bytes = Data()
        for try await byte in stream {
            guard bytes.count < maxPage else { throw CocoaError(.fileReadTooLarge) }
            bytes.append(byte)
        }
        try saveCover(bytes, for: folder)
    }

    func importCover(_ image: URL, for folder: URL) throws {
        let handle = try FileHandle(forReadingFrom: image)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: maxPage + 1) ?? Data()
        guard bytes.count <= maxPage else { throw CocoaError(.fileReadTooLarge) }
        try saveCover(bytes, for: folder)
    }
#endif

struct MergeIssue: LocalizedError {
    let errorDescription: String?
    init(_ text:String) { errorDescription = text }
}

struct ChapterName {
    let title:String
    let chapter:String
    private static let suffix = try! NSRegularExpression(pattern:
        #"(?i)^(.+?)(?:[\s._\-—·:：\[【(（]+(?:第|ch(?:apter)?\.?|ep(?:isode)?\.?)?|第|ch(?:apter)?\.?|ep(?:isode)?\.?|(?=\d+(?:话|話|章|回))|(?<=卷)(?=\d)|(?=0\d+$))\s*(\d{1,5}(?:\.\d+)?|[零〇一二三四五六七八九十百千两]+)\s*(?:话|話|章|回)?[\]】)）]?$"#)
    private static let extra = try! NSRegularExpression(pattern:#"^(.+?)[\s._\-—·:：]*(番外(?:篇)?(?:\s*\d+)?|特别篇|序章|终章)$"#)
    init(_ raw:String) {
        let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        let ns = text as NSString
        for regex in [Self.suffix,Self.extra] {
            guard let match = regex.firstMatch(in:text,range:NSRange(location:0,length:ns.length)) else { continue }
            let base = ns.substring(with:match.range(at:1)).trimmingCharacters(in:CharacterSet(charactersIn:" ._-—·:："))
            let token = ns.substring(with:match.range(at:2))
            guard !base.isEmpty else { continue }
            title = base
            if regex === Self.extra { chapter = token }
            else if let first = token.components(separatedBy:".").first, let n = Int(first) {
                chapter = String(n) + token.dropFirst(first.count)
            } else {
                let f = NumberFormatter()
                f.numberStyle = .spellOut
                f.locale = Locale(identifier:"zh_CN")
                chapter = f.number(from:token)?.stringValue ?? "第"+token+"话"
            }
            return
        }
        title = ""
        chapter = text
    }
    static func stem(_ name:String) -> String {
        name.lowercased().hasSuffix(".epub") ? String(name.dropLast(5)) : name
    }

    static func sharedTitle(_ first:String,_ second:String) -> String {
        let a = stem(first), b = stem(second)
        let left = Self(a), right = Self(b)
        if !left.title.isEmpty && key(left.title) == key(right.title) { return left.title }
        if key(a) == key(b) { return a }
        // Remove the whole numeric suffix, including any shared leading zero.
        let trim = CharacterSet(charactersIn:" ._-—·:：")
        let common = a.commonPrefix(with:b,options:[.caseInsensitive,.widthInsensitive])
        let prefix = common.replacingOccurrences(of:#"[0-9]+$"#,with:"",options:.regularExpression)
            .trimmingCharacters(in:trim)
        return prefix.count >= 2 ? prefix : ""
    }

    static func key(_ name:String) -> String {
        name.trimmingCharacters(in:.whitespacesAndNewlines).folding(options:[.caseInsensitive,.widthInsensitive],locale:nil)
    }
    static func numberKey(_ name:String) -> String {
        let token = Self("作品 "+name).chapter
        return key(token)
    }
}

struct MergePlan: Identifiable {
    let id = UUID()
    var title:String
    var target:URL?
    var sources:[URL]
    var names:[URL:String]
    var cover:URL?
    var seriesID:UUID?
    var fromDrop = false
    var automatic = false
    var adopting = false

    init(seed:URL,libraryItems:[URL],destination:URL? = nil) {
        let parsed = ChapterName(bookTitle(seed))
        let base = parsed.title
        title = base.isEmpty ? bookTitle(seed) : base
        target = destination
        if destination == nil && !base.isEmpty {
            let matches = libraryItems.filter { isSeries($0) && ChapterName.key(bookTitle($0)) == ChapterName.key(base) }
            if matches.count == 1 { target = matches.first }
        }
        sources = [seed]
        names = [:]
        if target == nil && !base.isEmpty {
            sources = libraryItems.filter {
                !isSeries($0) && ChapterName.key(ChapterName(bookTitle($0)).title) == ChapterName.key(base)
            }
        }
        for item in sources { names[item] = ChapterName(bookTitle(item)).chapter }
        sort()
    }

    static func dropped(_ sources:[URL],onto target:URL) -> Self? {
        let singles = sources.filter { $0.path != target.path && !isSeries($0) }
        guard let first = singles.first else { return nil }
        let append = isSeries(target)
        let items = append ? singles : singles + [target]
        var plan = Self(seed:first,libraryItems:items,destination:append ? target : nil)
        plan.fromDrop = true
        plan.sources = items
        if !append {
            plan.title = ChapterName.sharedTitle(bookTitle(first),bookTitle(target))
        }
        var labels = Set<String>()
        for (index,url) in items.enumerated() {
            let name = ChapterName.stem(bookTitle(url))
            let parsed = ChapterName(name)
            var label = parsed.chapter
            if !plan.title.isEmpty && name.hasPrefix(plan.title) {
                let suffix = name.dropFirst(plan.title.count).trimmingCharacters(in:.whitespaces)
                if !suffix.isEmpty && suffix.allSatisfy(\.isNumber) { label = suffix }
            }
            if !labels.insert(ChapterName.numberKey(label)).inserted {
                label = name + " (\(index+1))"
            }
            plan.names[url] = label
        }
        plan.sort()
        return plan
    }

    mutating func sort() {
        let labels = names
        sources.sort {
            let left = labels[$0] ?? "", right = labels[$1] ?? ""
            if let x = Double(left), let y = Double(right), x != y { return x < y }
            return left.localizedStandardCompare(right) == .orderedAscending
        }
    }

    static func suggestions(_ items:[URL]) -> [Self] {
        let series = items.filter(isSeries)
        let groups = Dictionary(grouping:items.filter { !isSeries($0) }) { ChapterName.key(ChapterName(bookTitle($0)).title) }
        return groups.compactMap { key,group in
            guard !key.isEmpty, let seed = group.first else { return nil }
            var plan = Self(seed:seed,libraryItems:series + group)
            guard group.count > 1 || plan.target != nil else { return nil }
            for url in group where !plan.sources.contains(url) {
                plan.sources.append(url)
                plan.names[url] = ChapterName(bookTitle(url)).chapter
            }
            plan.sort()
            return plan
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    struct Move: Codable {
        let original:String
        let chapter:String
        let info:MangaInfo?
    }
    struct Step: Codable {
        let created:Bool
        let moves:[Move]
        let order:[String]
    }
    static func log(_ root:URL) -> URL { root.appendingPathComponent(".chapter-merges") }
    static func history(_ root:URL) throws -> [Step] {
        guard fm.fileExists(atPath:log(root).path) else { return [] }
        return try JSONDecoder().decode([Step].self,from:Data(contentsOf:log(root)))
    }
    static func identity(_ url:URL) -> UUID? {
        if let data = try? Data(contentsOf:url.appendingPathComponent(".sync-manifest")),
           let manifest = try? JSONDecoder().decode(Manifest.self,from:data),let id = manifest.identity { return id }
        return (try? String(contentsOf:url.appendingPathComponent(".sync-id"),encoding:.utf8)).flatMap(UUID.init(uuidString:))
    }

    private static let lock = NSLock()
    func apply(in base:URL = library, defaults:UserDefaults = .standard) throws -> URL {
        try Self.lock.withLock {
            let clean = title.trimmingCharacters(in:.whitespacesAndNewlines)
            let available = Set(folders(base).map { $0.standardizedFileURL.path })
            guard sources.count >= (target == nil && !adopting ? 2 : 1), Set(sources.map(\.path)).count == sources.count,
                  sources.allSatisfy({ available.contains($0.standardizedFileURL.path) && !isSeries($0) }) else {
                throw MergeIssue("新建漫画需选择至少两话，请检查所选单话是否还在图库中。")
            }
            guard target != nil || validName(clean) else { throw MergeIssue("请输入有效的漫画名称。") }
            let sameName = sources.contains { ChapterName.key($0.lastPathComponent) == ChapterName.key(clean) }
            let folderName = sameName ? clean + "（合集）" : clean
            let root = target ?? base.standardizedFileURL.appendingPathComponent(folderName,isDirectory:true)
            if target != nil {
                guard available.contains(root.standardizedFileURL.path),isSeries(root) else { throw MergeIssue("目标漫画已变动。") }
            } else if fm.fileExists(atPath:root.path) { throw MergeIssue("已有同名作品，请改名或选择已有漫画。") }
            let prior = orderedFolders(root,defaults:defaults).map(\.lastPathComponent)
            var used = Set(prior.map(ChapterName.numberKey))
            let moves = try sources.map { source -> Move in
                let name = (names[source] ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
                guard validName(name),used.insert(ChapterName.numberKey(name)).inserted,
                      !fm.fileExists(atPath:root.appendingPathComponent(name).path) else {
                    throw MergeIssue("章节名无效或重复：\(name)。请修改名称后再试。")
                }
                return Move(original:source.lastPathComponent,chapter:name,info:MangaInfo.read(source))
            }
            var history = try Self.history(root)
            history.append(Step(created:target == nil,moves:moves,order:prior))
            let style = ReadingLayout.key(for:sources[0],defaults:defaults)
            var created = false
            var moved = [Move]()
            do {
                if target == nil {
                    try fm.createDirectory(at:root,withIntermediateDirectories:false)
                    created = true
                    try markSeries(root)
                    let id = seriesID ?? UUID()
                    try Data(id.uuidString.utf8).write(to:root.appendingPathComponent(".sync-id"))
                    let choice = cover ?? sources[0]
                    let image = coverFile(choice)
                    if fm.fileExists(atPath:image.path) { try fm.copyItem(at:image,to:coverFile(root)) }
                    else if cover != nil, let page = ReaderCache.summary(choice).first {
                        try fm.copyItem(at:page.id,to:coverFile(root))
                    }
                    if var info = moves.first?.info { info.title = clean; try info.save(root) }
                    else if sameName { try MangaInfo(title:clean).save(root) }
                }
                for (source,move) in zip(sources,moves) {
                    let dest = root.appendingPathComponent(move.chapter,isDirectory:true)
                    try fm.moveItem(at:source,to:dest)
                    moved.append(move)
                    if !adopting,var info = move.info {
                        info.title = Episode(move.chapter)?.title ?? move.chapter
                        try info.save(dest)
                    }
                }
                try JSONEncoder().encode(history).write(to:Self.log(root),options:.atomic)
            } catch {
                for move in moved.reversed() {
                    let dest = root.appendingPathComponent(move.chapter)
                    try fm.moveItem(at:dest,to:base.appendingPathComponent(move.original))
                    try move.info?.save(base.appendingPathComponent(move.original))
                }
                if created && folders(root).isEmpty {
                    try? fm.removeItem(at:root)
                }
                throw error
            }
            let order = prior + moves.map(\.chapter)
            defaults.set(order,forKey:root.path)
            try? JSONEncoder().encode(order).write(to:root.appendingPathComponent(".merge-order"),options:.atomic)
            if target == nil,let data = defaults.data(forKey:style) {
                let key = ReadingLayout.key(for:root,defaults:defaults)
                defaults.set(data,forKey:key)
                defaults.set(Date(),forKey:"modified."+key)
            }
            Self.migrate(moves,root:root,reverse:false,defaults:defaults)
            return root
        }
    }

    static func undo(_ root:URL,defaults:UserDefaults = .standard) throws {
        try lock.withLock {
            var steps = try history(root)
            guard let step = steps.popLast(),isSeries(root) else { throw MergeIssue("没有可撤销的合并。") }
            let base = root.deletingLastPathComponent()
            let present = Set(folders(root).map(\.lastPathComponent))
            guard step.moves.allSatisfy({ validName($0.original) && validName($0.chapter) && present.contains($0.chapter)
                && !fm.fileExists(atPath:base.appendingPathComponent($0.original).path) }) else {
                throw MergeIssue("章节已变动或原名称已被占用，无法安全撤销。")
            }
            let before = step.moves.map { MangaInfo.read(root.appendingPathComponent($0.chapter)) }
            var returned = [Move]()
            do {
                for move in step.moves {
                    let url = base.appendingPathComponent(move.original,isDirectory:true)
                    try fm.moveItem(at:root.appendingPathComponent(move.chapter),to:url)
                    returned.append(move)
                    try move.info?.save(url)
                }
                if step.created && folders(root).isEmpty {
                    // Retain any later edits to the series metadata outside the visible library.
                    try fm.moveItem(at:root,to:base.appendingPathComponent(".undone-"+UUID().uuidString))
                } else {
                    try JSONEncoder().encode(steps).write(to:log(root),options:.atomic)
                }
            } catch {
                for (i,move) in returned.enumerated().reversed() {
                    let url = root.appendingPathComponent(move.chapter)
                    try fm.moveItem(at:base.appendingPathComponent(move.original),to:url)
                    try before[i]?.save(url)
                }
                throw error
            }
            defaults.set(step.order,forKey:root.path)
            if isSeries(root) {
                try? JSONEncoder().encode(step.order).write(to:root.appendingPathComponent(".merge-order"),options:.atomic)
            }
            migrate(step.moves,root:root,reverse:true,defaults:defaults)
        }
    }

    private static func migrate(_ moves:[Move],root:URL,reverse:Bool,defaults d:UserDefaults) {
        let name = root.lastPathComponent
        #if os(macOS)
        if let data = d.data(forKey:"mangaCategories"),
           var categories = try? JSONDecoder().decode([MangaCategory].self,from:data) {
            for i in categories.indices {
                for move in moves {
                    let key = "merged.category."+categories[i].id.uuidString+"/"+move.original
                    if reverse {
                        if d.bool(forKey:key) { categories[i].folders.insert(move.original) }
                        if !isSeries(root) { categories[i].folders.remove(name) }
                    } else {
                        let contained = categories[i].folders.remove(move.original) != nil
                        d.set(contained,forKey:key)
                        if contained { categories[i].folders.insert(name) }
                    }
                }
            }
            d.set(try? JSONEncoder().encode(categories),forKey:"mangaCategories")
        }
        #endif
        let keys = d.dictionaryRepresentation().keys
        let prefixes = Set([""] + keys.filter { $0.hasPrefix("profile.") && ($0.hasSuffix(".tv.pageMarks") || $0.hasSuffix(".tv.favorites")) }
            .map { String($0.dropLast(12)) })
        for prefix in prefixes {
            let markKey = prefix+"tv.pageMarks", favKey = prefix+"tv.favorites"
            var marks = PageMark.list(d.data(forKey:markKey) ?? Data())
            var favorites = (try? JSONDecoder().decode(Set<String>.self,from:d.data(forKey:favKey) ?? Data())) ?? []
            for move in moves {
                let old = move.original
                let destination = reverse ? root.deletingLastPathComponent().appendingPathComponent(old) : root.appendingPathComponent(move.chapter)
                for i in marks.indices where marks[i].root == (reverse ? name : old) && marks[i].chapter == (reverse ? move.chapter : "") {
                    marks[i] = PageMark(folder:destination,page:marks[i].page,fraction:marks[i].fraction)
                }
                if reverse {
                    if d.bool(forKey:prefix+"merged.favorite."+name+"/"+old) { favorites.insert(old) }
                } else {
                    let saved = favorites.remove(old) != nil
                    d.set(saved,forKey:prefix+"merged.favorite."+name+"/"+old)
                    if saved { favorites.insert(name) }
                }
            }
            if reverse && !isSeries(root) { favorites.remove(name) }
            d.set(try? JSONEncoder().encode(marks),forKey:markKey)
            d.set(try? JSONEncoder().encode(favorites),forKey:favKey)
        }
        d.set(Date(),forKey:"personal."+name)
    }
}

#if os(macOS)
struct MangaCategory: Codable, Identifiable {
    let id: UUID
    var name: String
    // Display titles can change independently of the library folder.
    var folders = Set<String>()
}

#endif
