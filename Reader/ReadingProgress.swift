import Foundation

// Mac sidecars live in Application Support. TV sidecars are legacy input.
struct ReadingProgress: Codable, Equatable {
    var page = 0
    var fraction: Double = 0
    var readAt: Date?
    var completed = false
    var markedAt: Date?

    private static func file(_ folder: URL) -> URL {
        folder.appendingPathComponent(".reading.json")
    }

    private static let writer = DispatchQueue(label:"MangaReader.progress",qos:.utility)

    #if os(tvOS)
    // The TV image library can be evicted. Synced chapters keep the Mac UUID
    // across reinstallation of a book. One-off imports get a local identifier.
    private static func key(_ folder: URL, create: Bool) throws -> String? {
        let marker = folder.appendingPathComponent(".progress-id")
        if let text = try? String(contentsOf:marker,encoding:.utf8), let id = UUID(uuidString:text) {
            return "reading." + id.uuidString
        }
        guard create else { return nil }
        let id = syncedID(folder) ?? UUID()
        try Data(id.uuidString.utf8).write(to:marker,options:.atomic)
        return "reading." + id.uuidString
    }

    // Upgrade previously synced TV books even before their next transfer.
    private static func syncedID(_ folder: URL) -> UUID? {
        let root = folder.deletingLastPathComponent()
        let chapter = isSeries(root)
        let url = (chapter ? root : folder).appendingPathComponent(".sync-manifest")
        guard let data = try? Data(contentsOf:url),
              let manifest = try? JSONDecoder().decode(Manifest.self,from:data) else { return nil }
        return chapter ? manifest.chapterIDs?[folder.lastPathComponent] : manifest.identity
    }

    static func bind(_ manifest: Manifest, root: URL) throws {
        guard let book = manifest.identity else { return }
        try writer.sync {
            for name in manifest.readingKeys {
                guard let id = name.isEmpty ? book : manifest.chapterIDs?[name] else { continue }
                let folder = name.isEmpty ? root : root.appendingPathComponent(name)
                let marker = folder.appendingPathComponent(".progress-id")
                let existing = try? String(contentsOf:marker,encoding:.utf8)
                if existing == id.uuidString { continue }
                let prior = read(folder)
                try Data(id.uuidString.utf8).write(to:marker,options:.atomic)
                if let prior { try prior.write(folder) }
            }
        }
    }
    #endif

    private static func read(_ folder: URL, profile:String = Profiles.active) -> Self? {
        let legacy = profile.isEmpty ? (try? Data(contentsOf:file(folder))).flatMap { try? JSONDecoder().decode(Self.self,from:$0) } : nil
        #if os(tvOS)
        if let key = try? key(folder,create:false), let data = UserDefaults.standard.data(forKey:Profiles.key(key,profile:profile)),
           let record = try? JSONDecoder().decode(Self.self,from:data) {
            return legacy.map { record.merged(with:$0) } ?? record
        }
        #endif
        return legacy
    }

    static func load(_ folder: URL) -> Self? {
        writer.sync {
            let record = read(folder)
            #if os(tvOS)
            if let record, fm.fileExists(atPath:file(folder).path) { try? record.write(folder) }
            #endif
            return record
        }
    }

    func merged(with other: Self) -> Self {
        var result = self
        if let date = other.readAt, date > (readAt ?? .distantPast) {
            result.page = max(0, other.page)
            result.fraction = min(1, max(0, other.fraction))
            result.readAt = date
        }
        if let date = other.markedAt, date > (markedAt ?? .distantPast) {
            result.completed = other.completed
            result.markedAt = date
        }
        return result
    }

    private func write(_ folder: URL, profile:String = Profiles.active) throws {
        let old = Self.read(folder,profile:profile)
        let next = (old ?? Self()).merged(with:self)
        #if os(tvOS)
        if let key = try Self.key(folder,create:true) {
            let data = try JSONEncoder().encode(next)
            let defaults = UserDefaults.standard
            if defaults.data(forKey:Profiles.key(key,profile:profile)) != data { defaults.set(data,forKey:Profiles.key(key,profile:profile)) }
        }
        #else
        if old != next {
            try JSONEncoder().encode(next).write(to:Self.file(folder),options:.atomic)
        }
        #endif
    }

    func save(_ folder: URL) throws {
        try Self.writer.sync { try write(folder) }
    }

    func enqueue(_ folder: URL, failure: @escaping (String) -> Void) {
        let profile = Profiles.active
        Self.writer.async {
            do { try write(folder,profile:profile) }
            catch { DispatchQueue.main.async { failure(error.localizedDescription) } }
        }
    }

    static func mark(_ folder: URL, completed: Bool) throws {
        try Self(completed: completed, markedAt: Date()).save(folder)
    }
}

final class ReadingSession {
    var progress = ReadingProgress()
    private var lastFlush = Date.distantPast

    private var pending: DispatchWorkItem?

    func cancelPending() {
        pending?.cancel()
        pending = nil
    }

    // Limit writes while moving, then persist the final offset after motion stops.
    func schedule(_ folder: URL, failure: @escaping (String) -> Void) {
        cancelPending()
        let snapshot = progress
        if shouldFlush() {
            snapshot.enqueue(folder,failure:failure)
        } else {
            let item = DispatchWorkItem { snapshot.enqueue(folder,failure:failure) }
            pending = item
            DispatchQueue.main.asyncAfter(deadline:.now() + 0.18,execute:item)
        }
    }

    private func shouldFlush() -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastFlush) >= 0.5 else { return false }
        lastFlush = now
        return true
    }
}

// Use the same chapter order as the library, including any custom ordering.
struct ReadingTrail {
    let chapters: [URL]
    var records: [URL:ReadingProgress]

    init(_ chapters: [URL]) {
        self.chapters = chapters
        records = [:]
        for chapter in chapters { records[chapter] = ReadingProgress.load(chapter) }
    }

    var completed: Int { chapters.reduce(0) { $0 + (records[$1]?.completed == true ? 1 : 0) } }
    var firstUnread: URL? { chapters.first { records[$0]?.completed != true } }
    var latest: Date? { records.values.compactMap(\.readAt).max() }
    var resume: URL? {
        guard let latest, let index = chapters.firstIndex(where:{ records[$0]?.readAt == latest }) else { return nil }
        return chapters[index...].first { records[$0]?.completed != true } ?? firstUnread
    }

    func neighbor(_ url: URL, _ offset: Int) -> URL? {
        guard let i = chapters.firstIndex(of:url), chapters.indices.contains(i + offset) else { return nil }
        return chapters[i + offset]
    }

    func markEarlier(than chapter: URL) throws {
        guard let index = chapters.firstIndex(of:chapter) else { return }
        for item in chapters[..<index] where records[item]?.completed != true {
            try ReadingProgress.mark(item,completed:true)
        }
    }
}

struct ResumeItem: Identifiable {
    let id: URL
    let chapter: URL
    let title: String
    let detail: String
    let progress: Double
    let lastRead: Date
    let cover: URL?
    let count: Int
    private var key: String { Profiles.key("resume.hide." + id.lastPathComponent) }

    func hide(in defaults: UserDefaults = .standard) {
        defaults.set([lastRead.timeIntervalSince1970,Double(count)],forKey:key)
    }

    static func shelf(_ roots: [URL], defaults: UserDefaults = .standard, trails: [URL:ReadingTrail] = [:]) -> [Self] {
        var result = [Self]()
        for root in roots {
            if Task.isCancelled { break }
            let series = isSeries(root)
            let trail = trails[root] ?? ReadingTrail(series ? orderedFolders(root,defaults:defaults) : [root])
            guard let date = trail.latest, let chapter = trail.resume else { continue }
            let summary = ReaderCache.summary(chapter)
            guard summary.count > 0 else { continue }
            let record = trail.records[chapter] ?? ReadingProgress()
            let page = min(max(0,record.page),summary.count-1)
            let prefix = series ? bookTitle(chapter) + " · " : ""
            let custom = coverFile(root)
            let cover = fm.fileExists(atPath:custom.path) ? custom : summary.first?.id
            let item = Self(id:root,chapter:chapter,title:bookTitle(root),
                detail:prefix + "第\(page+1) / \(summary.count)页",
                progress:(Double(page)+1)/Double(summary.count),lastRead:date,cover:cover,count:trail.chapters.count)
            if let hidden = defaults.array(forKey:item.key) as? [Double], hidden.count == 2,
               date.timeIntervalSince1970 <= hidden[0], hidden[1] == Double(item.count) { continue }
            result.append(item)
        }
        return result.sorted { $0.lastRead > $1.lastRead }
    }
}

// Store source page numbers everywhere outside the current reader, even when
// a chapter is presented with some pages hidden.
struct ChapterRules: Codable, Hashable, Sendable {
    var leading = 0
    var trailing = 0
    var repeated = Set<String>()

    static func load(_ key: String) -> Self {
        guard let data = UserDefaults.standard.data(forKey:"chapters."+key),
              let rules = try? JSONDecoder().decode(Self.self,from:data) else { return Self() }
        return rules
    }
    func save(_ key: String) {
        guard !key.isEmpty, let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data,forKey:"chapters."+key)
    }

    static func signature(_ page: Page) -> String? {
        guard let stamp = try? FileStamp(page.id) else { return nil }
        let file = ReaderCache.file(page.id,".repeat")
        if let cached = try? String(contentsOf:file,encoding:.utf8), cached.hasPrefix(stamp.token+"\n") {
            return String(cached.dropFirst(stamp.token.count+1))
        }
        guard let data = try? Data(contentsOf:page.id,options:.mappedIfSafe) else { return nil }
        let value = digest(data)
        ReaderCache.store(Data((stamp.token+"\n"+value).utf8),at:file)
        return value
    }

    func select(_ pages:[Page], keeping explicit:Int? = nil) throws -> ChapterSelection {
        let first = max(0,min(leading,pages.count))
        let end = pages.count - max(0,min(trailing,pages.count))
        var order = [Int]()
        for i in pages.indices {
            try Task.checkCancellation()
            guard i >= first && i < end else { continue }
            if !repeated.isEmpty, let value = Self.signature(pages[i]), repeated.contains(value) { continue }
            order.append(i)
        }
        // Don't lose a short chapter or make an explicit bookmark/OCR result unreachable.
        if order.isEmpty { order = Array(pages.indices) }
        if let explicit, pages.indices.contains(explicit), !order.contains(explicit) {
            order.insert(explicit,at:order.firstIndex(where:{ $0 > explicit }) ?? order.endIndex)
        }
        return ChapterSelection(source:pages,order:order)
    }
}

struct ChapterSelection: Sendable {
    var source = [Page]()
    var order = [Int]()
    var visible: [Page] { order.map { source[$0] } }
    func position(_ raw:Int) -> Int {
        order.firstIndex(where:{ $0 >= raw }) ?? max(0,order.count-1)
    }
    func number(_ position:Int) -> Int { order.indices.contains(position) ? order[position] : position }
    static func shouldPreload(end:Int,count:Int) -> Bool {
        count > 0 && (end*5 >= count*4 || end >= count-2)
    }
}

struct PreparedChapter: Sendable {
    let folder: URL
    let selection: ChapterSelection
    let rules: ChapterRules
    let layout: ReadingLayout

    static func prepare(_ folder:URL, rules:ChapterRules, layout:ReadingLayout, resume:Int,
                        size:CGSize, scale:CGFloat) async throws -> Self {
        let all = try await Page.readingPages(folder)
        let selection = try rules.select(all)
        let pages = selection.visible
        guard !pages.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let plan = PagePlan(pages,layout)
        let group = plan.group(selection.position(resume))
        var first = [Page]()
        for i in group.start..<group.end {
            try Task.checkCancellation()
            try await pages[i].fetch()
            first.append(pages[i].trimmed(layout.trim))
        }
        let width = max(1,layout.available(size.width,strip:plan.strip)-CGFloat(layout.gap*(first.count-1)))
        let height = min(size.height,width/first.reduce(CGFloat.zero){ $0 + $1.ratio })
        for page in first {
            try Task.checkCancellation()
            let limit = plan.strip ? page.pixelLimit(width:width,scale:scale)
                : page.pixelLimit(width:size.width,height:height,scale:scale)
            guard page.preload(limit:limit) else { throw CocoaError(.fileReadCorruptFile) }
        }
        return Self(folder:folder,selection:selection,rules:rules,layout:layout)
    }
}
