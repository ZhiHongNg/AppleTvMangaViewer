import Foundation
#if os(iOS)
import UIKit
#endif
import ImageIO

import CryptoKit

// Validate individual files as well as the directory. In-place edits need not
// update a directory timestamp. Never resolve a filename from the cache.
private struct IndexedPage: Codable {
    let stamp: String
    let ratio: CGFloat?
}

enum ReaderCache {
    static let root = URL.cachesDirectory.appending(path:"MangaReader/Previews-v1")
    static func file(_ url: URL, _ suffix: String) -> URL {
        let key = SHA256.hash(data:Data(url.resolvingSymlinksInPath().path.utf8)).map { String(format:"%02x",$0) }.joined()
        return root.appendingPathComponent(key + suffix)
    }
    static func stamp(_ url: URL) -> String? {
        var s = stat()
        guard lstat(url.path,&s) == 0 else { return nil }
        return "\(s.st_ino)-\(s.st_size)-\(s.st_mtimespec.tv_sec)-\(s.st_mtimespec.tv_nsec)-\(s.st_ctimespec.tv_sec)-\(s.st_ctimespec.tv_nsec)"
    }
    static func store(_ data: Data, at url: URL) {
        try? fm.createDirectory(at:root,withIntermediateDirectories:true)
        try? data.write(to:url,options:.atomic)
    }

    private struct Summary: Codable {
        let directory: String
        let first: String
        let source: String
        let ratio: CGFloat
        let count: Int
    }

    static func summary(_ folder: URL) -> (first: Page?, count: Int) {
        let file = file(folder,".summary")
        let directory = stamp(folder)
        if let data = try? Data(contentsOf:file),
           let entry = try? PropertyListDecoder().decode(Summary.self,from:data),
           entry.directory == directory, validName(entry.first) {
            let url = folder.appendingPathComponent(entry.first)
            if stamp(url) == entry.source {
                return (Page(id:url,ratio:entry.ratio),entry.count)
            }
        }
        let pages = (try? Page.chapter(folder)) ?? []
        if let directory, let first = pages.first, let source = stamp(first.id),
           let data = try? PropertyListEncoder().encode(Summary(directory:directory,
            first:first.id.lastPathComponent,source:source,ratio:first.ratio,count:pages.count)) {
            store(data,at:file)
        }
        return (pages.first,pages.count)
    }

    private struct Preview: Codable {
        let stamp: String
        let png: Data
    }
    static func thumbnail(_ page: Page) -> CGImage? {
        guard let stamp = stamp(page.id) else { return nil }
        let file = file(page.id,".preview")
        if let data = try? Data(contentsOf:file),
           let old = try? PropertyListDecoder().decode(Preview.self,from:data), old.stamp == stamp,
           let source = CGImageSourceCreateWithData(old.png as CFData,nil),
           let image = CGImageSourceCreateImageAtIndex(source,0,nil) { return image }
        guard let image = page.decode(limit:900) else { return nil }
        let buffer = NSMutableData()
        if let dest = CGImageDestinationCreateWithData(buffer,"public.png" as CFString,1,nil) {
            CGImageDestinationAddImage(dest,image,nil)
            if CGImageDestinationFinalize(dest),
               let bytes = try? PropertyListEncoder().encode(Preview(stamp:stamp,png:buffer as Data)) {
                store(bytes,at:file)
            }
        }
        return image
    }
}

extension Array where Element == CGRect {
    // Contiguous vertical frames. Both edges are half-open.
    func firstPage(at y: CGFloat) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if self[mid].maxY <= y { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
    func visiblePages(in area: CGRect) -> Range<Int> {
        let first = firstPage(at:area.minY)
        var end = first
        while end < count && self[end].minY < area.maxY { end += 1 }
        return first..<end
    }
}

struct Page: Identifiable, Sendable {
    let id: URL
    let ratio: CGFloat
    var crop: CGRect? = nil
    #if os(tvOS)
    var remote: RemoteImage?
    #endif

    static func chapter(_ folder: URL) throws -> [Page] {
        let cache = ReaderCache.file(folder,".index")
        let old = (try? PropertyListDecoder().decode([String:IndexedPage].self,from:Data(contentsOf:cache))) ?? [:]
        var entries = [String:IndexedPage]()
        let files = try fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        var result = [Page]()
        var changed = false
        for url in files {
            try Task.checkCancellation()
            let name = url.lastPathComponent
            guard let stamp = ReaderCache.stamp(url) else { continue }
            let entry: IndexedPage
            if let item = old[name], item.stamp == stamp {
                entry = item
            } else {
                changed = true
                guard let info = try? url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
                      info.isRegularFile == true, info.isSymbolicLink == false else { continue }
                entry = IndexedPage(stamp:stamp,ratio:aspect(url))
            }
            entries[name] = entry
            if let ratio = entry.ratio, ratio > 0, ratio.isFinite { result.append(Page(id:url,ratio:ratio)) }
        }
        if changed || old.count != entries.count, let data = try? PropertyListEncoder().encode(entries) {
            ReaderCache.store(data,at:cache)
        }
        return result.sorted { $0.id.lastPathComponent.localizedStandardCompare($1.id.lastPathComponent) == .orderedAscending }
    }

    private static func aspect(_ url: URL) -> CGFloat? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let meta = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w = meta[kCGImagePropertyPixelWidth] as? CGFloat,
              let h = meta[kCGImagePropertyPixelHeight] as? CGFloat, min(w,h) > 0 else { return nil }
        return (meta[kCGImagePropertyOrientation] as? Int ?? 1) >= 5 ? h/w : w/h
    }

    func pixelLimit(width: CGFloat, height: CGFloat = .infinity, scale: CGFloat) -> Int {
        let w = min(width,height * ratio) * scale
        let longest = max(w,w/ratio)
        // Quantize resize requests and cap the bitmap at roughly 8 MP.
        let budget = sqrt(8_388_608 * max(ratio,1/ratio))
        return Int(max(1,min(8192,budget,ceil(longest/128)*128)))
    }

    // At most one three-page spread across all layouts. A file replacement invalidates it.
    private static let preview: NSCache<NSString,CGImage> = {
        let cache = NSCache<NSString,CGImage>()
        cache.countLimit = 12
        cache.totalCostLimit = Int(min(128 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory / 32))
        return cache
    }()

    private func previewKey(_ limit: Int) -> NSString {
        "\(id.path):\(String(describing:crop)):\(limit):\(ReaderCache.stamp(id) ?? "")" as NSString
    }

    @discardableResult func preload(limit: Int) -> Bool {
        cachedDecode(limit:limit) != nil
    }

    static func clearBitmaps() { preview.removeAllObjects() }

    func cachedDecode(limit: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = previewKey(limit)
        if let image = Self.preview.object(forKey:key) { return image }
        guard let image = renderBitmap(limit:limit), !Task.isCancelled else { return nil }
        let bytes = image.bytesPerRow * image.height
        if bytes <= Self.preview.totalCostLimit / 2 {
            Self.preview.setObject(image,forKey:key,cost:bytes)
        }
        return image
    }

    func decode(limit: Int? = nil) -> CGImage? {
        if let limit, let image = Self.preview.object(forKey:previewKey(limit)) { return image }
        return renderBitmap(limit:limit)
    }

    private func renderBitmap(limit: Int?) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(id as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit.map { CGFloat($0) } ?? min(8192, 2048 * max(1, 1/ratio))
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary) else { return nil }
        guard let crop else { return image }
        let bounds = CGRect(x:0,y:0,width:image.width,height:image.height)
        let rect = crop.applying(CGAffineTransform(scaleX:bounds.width,y:bounds.height)).integral.intersection(bounds)
        return image.cropping(to:rect) ?? image
    }
}

extension Page {
    func height(at width: CGFloat) -> CGFloat {
        max(1, (width / ratio).rounded())
    }
}

import Network
import SwiftUI
import CryptoKit
import Security

private let serviceType = "_mangareader._tcp"
struct PairError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// Persist only our private identity in Keychain. Peers are pinned by public key.
enum Identity {
    typealias Key = Curve25519.KeyAgreement.PrivateKey
    static func load() throws -> Key {
        let query: [String:Any] = [
            kSecClass as String:kSecClassGenericPassword,
            kSecAttrService as String:"local.janandbu.MangaReader.pairing",
            kSecAttrAccount as String:"device-v1"
        ]
        var lookup = query
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary,&result)
        if status == errSecSuccess, let data = result as? Data { return try Key(rawRepresentation:data) }
        guard status == errSecItemNotFound else { throw PairError("无法读取设备钥匙串（\(status)）") }
        let key = Key()
        var create = query
        create[kSecValueData as String] = key.rawRepresentation
        create[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let saved = SecItemAdd(create as CFDictionary,nil)
        guard saved == errSecSuccess else { throw PairError("无法保存设备身份（\(saved)）") }
        return key
    }
    static func tag(_ data: Data) -> String {
        SHA256.hash(data:data).prefix(6).map { String(format:"%02X",$0) }.joined()
    }
}


// Each frame has a 4-byte big-endian length and an authenticated payload.
final class Channel {
    let socket: NWConnection
    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    // Only time out outstanding network I/O. Disk scans, unpacking and user
    // confirmation must never inherit a previous operation's deadline.
    private let lock = NSLock()
    private var deadline: DispatchTime?
    private var expired = false
    private let timer = DispatchSource.makeTimerSource(queue:.global(qos:.utility))
    init(_ socket: NWConnection) {
        self.socket = socket
        timer.setEventHandler { [weak self] in self?.checkDeadline() }
        timer.schedule(deadline:.now()+1,repeating:1)
        timer.resume()
        socket.start(queue: .global(qos: .userInitiated))
    }
    private func checkDeadline() {
        let shouldCancel = lock.withLock {
            guard let deadline, deadline <= .now(), !expired else { return false }
            expired = true
            return true
        }
        if shouldCancel { socket.cancel() }
    }
    private func waitForIO(_ seconds: Double?) {
        lock.withLock { deadline = seconds.map { DispatchTime.now() + $0 } }
    }
    func failure(_ error: Error) -> String {
        if lock.withLock({ expired }) { return "等待网络响应超时，请检查连接后重试" }
        return error.localizedDescription
    }
    func close() { timer.cancel(); socket.cancel() }

    func handshake(_ identity: Identity.Key, client: Bool) async throws -> Data {
        let nonce = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let hello = identity.publicKey.rawRepresentation + nonce
        try await sendBytes(hello,timeout:30)
        let remote = try await exact(64,timeout:30)
        let peer = Data(remote.prefix(32))
        let shared = try identity.sharedSecretFromKeyAgreement(with:.init(rawRepresentation:peer))
        let transcript = client ? hello + remote : remote + hello
        let session = shared.hkdfDerivedSymmetricKey(using:SHA256.self, salt:transcript,
            sharedInfo:Data("MangaReader session v2".utf8),outputByteCount:64)
        let keys = session.withUnsafeBytes { Data($0) }
        sendKey = SymmetricKey(data:client ? keys.prefix(32) : keys.suffix(32))
        receiveKey = SymmetricKey(data:client ? keys.suffix(32) : keys.prefix(32))
        return peer
    }

    func write(_ data: Data) async throws {
        guard let key = sendKey else { throw PairError("未建立连接") }
        guard let payload = try AES.GCM.seal(data, using: key).combined,
              let size = UInt32(exactly: payload.count) else { throw CocoaError(.fileWriteUnknown) }
        var count = size.bigEndian
        let frame = withUnsafeBytes(of: &count) { Data($0) } + payload
        try await sendBytes(frame)
    }

    private func sendBytes(_ frame:Data,timeout: Double = 120) async throws {
        defer { waitForIO(nil) }
        // Keep the wire frame intact while observing TCP backpressure in small steps.
        for start in stride(from:0,to:frame.count,by:256*1024) {
            let chunk = frame[start..<min(frame.count,start+256*1024)]
            waitForIO(timeout)
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                socket.send(content:chunk,completion:.contentProcessed { error in
                    if let error { c.resume(throwing:error) } else { c.resume() }
                })
            }
        }
    }

    private func exact(_ size: Int,timeout: Double) async throws -> Data {
        defer { waitForIO(nil) }
        var bytes = Data()
        while bytes.count < size {
            let remaining = min(256*1024, size-bytes.count)
            waitForIO(timeout)
            let chunk: Data = try await withCheckedThrowingContinuation { c in
                socket.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data,_,_,error in
                    if let data, !data.isEmpty { c.resume(returning: data) }
                    else { c.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
                }
            }
            bytes.append(chunk)
        }
        return bytes
    }

    func read(_ limit: Int = 1024,timeout: Double = 120) async throws -> Data {
        let size = try await exact(4,timeout:timeout).reduce(0) { $0*256 + Int($1) }
        guard (28...limit+28).contains(size) else { throw CocoaError(.fileReadCorruptFile) }
        guard let key = receiveKey else { throw PairError("未建立连接") }
        let box = try AES.GCM.SealedBox(combined: await exact(size,timeout:timeout))
        return try AES.GCM.open(box, using: key)
    }
}

private let syncMarker = ".sync-manifest"
import SQLite3

func digest(_ data: Data) -> String {
    Data(SHA256.hash(data:data)).base64EncodedString()
}

// Stamps are local to each device. Only content hashes cross the network.
struct FileStamp {
    let size: Int
    let token: String
    init(_ url: URL) throws {
        var st = stat()
        guard lstat(url.path,&st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        size = Int(st.st_size)
        token = "\(st.st_ino):\(size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)"
    }
}

// A disposable SQLite cache. On a miss, derive the hash from the original file.
private final class DigestIndex {
    private var db: OpaquePointer?
    private var select: OpaquePointer?
    private var insert: OpaquePointer?
    init() {
        try? fm.createDirectory(at:library,withIntermediateDirectories:true)
        let path = library.appendingPathComponent(".ReaderIndex.sqlite").path
        guard sqlite3_open(path,&db) == SQLITE_OK else { return }
        sqlite3_busy_timeout(db,2000)
        sqlite3_exec(db,"PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, stamp TEXT, digest TEXT); BEGIN;",nil,nil,nil)
        sqlite3_prepare_v2(db,"SELECT digest FROM files WHERE path=? AND stamp=?",-1,&select,nil)
        sqlite3_prepare_v2(db,"INSERT OR REPLACE INTO files VALUES(?,?,?)",-1,&insert,nil)
    }
    deinit {
        sqlite3_finalize(select)
        sqlite3_finalize(insert)
        if let db { sqlite3_exec(db,"COMMIT",nil,nil,nil); sqlite3_close(db) }
    }
    private func bind(_ statement: OpaquePointer,_ fields: [String]) {
        sqlite3_reset(statement)
        for (i,value) in fields.enumerated() {
            sqlite3_bind_text(statement,Int32(i+1),value,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
        }
    }
    func checksum(_ file: URL, stamp: FileStamp, page: Bool) throws -> String {
        guard stamp.size <= maxPage else { throw CocoaError(.fileReadTooLarge) }
        if let select {
            bind(select,[file.path,stamp.token])
            if sqlite3_step(select) == SQLITE_ROW, let text = sqlite3_column_text(select,0) {
                let value = String(cString:text)
                sqlite3_reset(select)
                return value
            }
        }
        let data = try Data(contentsOf:file,options:.mappedIfSafe)
        if page {
            guard let source = CGImageSourceCreateWithData(data as CFData,nil), CGImageSourceGetCount(source) > 0 else { return "" }
        }
        let hash = digest(data)
        guard try FileStamp(file).token == stamp.token else { throw PairError("文件正在修改，请稍后重试") }
        record(file,stamp:stamp,hash:hash)
        return hash
    }

    func record(_ file: URL, stamp: FileStamp, hash: String) {
        if let insert {
            bind(insert,[file.path,stamp.token,hash])
            sqlite3_step(insert)
        }
    }
}

struct OutgoingBook {
    let manifest: Manifest
    let sources: [URL]
    let sizes: [Int]

    static func identifier(_ folder: URL) throws -> UUID {
        let url = folder.appendingPathComponent(".sync-id")
        if fm.fileExists(atPath:url.path) {
            guard let id = UUID(uuidString:try String(contentsOf:url,encoding:.utf8)) else {
                throw PairError("无法读取同步标识 · " + folder.lastPathComponent)
            }
            return id
        }
        let id = UUID()
        try Data(id.uuidString.utf8).write(to:url,options:.withoutOverwriting)
        return id
    }

    init(folder: URL, sync: Bool, remaining: Int, includeReading: Bool, policy: SyncPolicy = SyncPolicy()) throws {
        let cache = DigestIndex()
        let series = isSeries(folder)
        let source = series ? orderedFolders(folder) : []
        let children = policy.chapters(source)
        let identity = sync ? try Self.identifier(folder) : nil
        var ids = [String:UUID]()
        var names = [String](), urls = [URL](), signatures = [String](), lengths = [Int]()
        for dir in [folder] + children {
            let prefix = dir == folder ? "" : dir.lastPathComponent + "/"
            if sync && dir != folder { ids[dir.lastPathComponent] = try Self.identifier(dir) }
            var entries = [URL]()
            if dir != folder || !series {
                entries = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:.skipsHiddenFiles)
                    .filter {
                        let info = try $0.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
                        return info.isRegularFile == true && info.isSymbolicLink != true
                    }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            }
            entries += [coverFile(dir),MangaInfo.file(dir)].filter { fm.fileExists(atPath:$0.path) }
            for file in entries {
                let stamp = try FileStamp(file)
                let signature = try cache.checksum(file,stamp:stamp,page:!file.lastPathComponent.hasPrefix("."))
                guard !signature.isEmpty else { continue }
                names.append(prefix + file.lastPathComponent)
                urls.append(file)
                lengths.append(stamp.size)
                signatures.append(signature)
            }
        }
        var plan = Manifest(name:folder.lastPathComponent,files:names,chapters:series ? children.map(\.lastPathComponent) : nil,
                            identity:identity,stamps:signatures,remaining:remaining,chapterIDs:ids)
        if sync {
            if series && children.count != source.count { plan.sourceOrder = source.map(\.lastPathComponent) }
            plan.supportsPackV1 = true
            if includeReading { plan.reading = plan.records(in:folder); plan.personal = PersonalState.read(folder) }
        }
        manifest = plan
        guard manifest.valid else { throw PairError("漫画目录或文件数量不符合要求") }
        sources = urls
        sizes = lengths
    }
}

// One ordered stream per new book. Each encrypted block contains complete
// length-prefixed files in manifest order. Large pages occupy their own block.
private enum BookPack {
    static let target = 4 * 1024 * 1024
    static let limit = maxPage + 4

    static func block(_ book: OutgoingBook, indices: [Int], start: Int, packed: Bool) throws -> (Data,Int) {
        var data = Data()
        var end = start
        while end < indices.count {
            let index = indices[end]
            if end > start && (!packed || data.count + 4 + book.sizes[index] > target || end-start >= 256) { break }
            let bytes = try Data(contentsOf:book.sources[index])
            guard bytes.count == book.sizes[index], digest(bytes) == book.manifest.stamps[index] else {
                throw PairError("文件已变动，请重新检查")
            }
            if !packed { return (bytes,end+1) }
            var length = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of:&length) { data.append(contentsOf:$0) }
            data.append(bytes)
            end += 1
        }
        return (data,end)
    }

    static func unpack(_ block: Data, remaining: Int, write: (Data,Int) throws -> Void) throws -> Int {
        var rest = block[...]
        var count = 0
        while !rest.isEmpty {
            guard rest.count >= 4, count < min(256,remaining) else { throw CocoaError(.fileReadCorruptFile) }
            let size = rest.prefix(4).reduce(0) { $0*256 + Int($1) }
            rest = rest.dropFirst(4)
            guard size > 0, size <= maxPage, size <= rest.count else { throw CocoaError(.fileReadCorruptFile) }
            try write(Data(rest.prefix(size)),count)
            rest = rest.dropFirst(size)
            count += 1
        }
        guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return count
    }
}

// An optional hint for a previously synced single that is now a chapter.
// It carries no absolute paths and never causes unselected books to move.
private struct ChapterPlacement: Codable {
    let series:UUID
    let title:String
    let chapter:String
    let position:Int

    static func plans(_ entries:[(URL,ChapterPlacement)],selected:[URL]) throws -> [MergePlan] {
        let groups = Dictionary(grouping:entries,by:{ $0.1.series })
        var plans = [MergePlan]()
        for (id,group) in groups {
            let members = group.sorted { $0.1.position < $1.1.position }
            guard let (seed,first) = members.first,validName(first.title),
                  members.allSatisfy({ validName($0.1.chapter) && $0.1.title == first.title && !isSeries($0.0) }) else {
                throw PairError("设备返回的合并信息无效")
            }
            guard !members.contains(where:{ MergePlan.identity($0.0) == id }) else { throw PairError("合并目标标识冲突") }
            let target = selected.first { isSeries($0) && MergePlan.identity($0) == id }
            guard target != nil || members.count >= 2 else { continue }
            if target == nil,let base = members.first?.0.deletingLastPathComponent(),
               folders(base).contains(where:{ MergePlan.identity($0) == id }) { continue }
            var plan = MergePlan(seed:seed,libraryItems:[seed],destination:target)
            plan.seriesID = id
            plan.title = first.title
            plan.sources = members.map { $0.0 }
            plan.names = Dictionary(uniqueKeysWithValues:members.map { ($0.0,$0.1.chapter) })
            plans.append(plan)
        }
        return plans
    }
}

private struct Delta: Codable {
    var placement:ChapterPlacement?
    var adopted:Int?
    var requested = [Int]()
    var added = [String]()
    var renamed = [String:String]()
    var removed = [String]()
    var reorder = false
    var fresh = false
    var packV1: Bool?
    var reading: [String:ReadingProgress]?
    var personal: PersonalState?
    var deviceCount:Int?
    var deviceSize:Int64?
    var reused:Int?
    var changed: Bool { placement != nil || reading != nil || personal != nil || filesChanged || (reused ?? 0)>0 }
    var filesChanged: Bool { adopted != nil || fresh || reorder || !requested.isEmpty || !added.isEmpty || !renamed.isEmpty || !removed.isEmpty }
}

struct SyncSummary: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    let bytes: Int64
    let files: Int
    fileprivate init(_ book: OutgoingBook,_ delta: Delta,_ title: String) {
        self.title = title
        files = delta.requested.count
        bytes = delta.requested.reduce(Int64(0)) { $0 + Int64(book.sizes[$1]) }
        let paths = delta.requested.map { book.manifest.files[$0] }
        var parts = [String]()
        if let placement = delta.placement { parts.append("在 Mac 归入《" + placement.title + "》· " + placement.chapter) }
        if let n = delta.adopted,n > 0 { parts.append("设备上归入 \(n) 个已有单话") }
        if delta.personal != nil { parts.append("收藏、书签与排版") }
        if let n = delta.reused, n > 0 { parts.append("断点续传 · 复用 \(n) 个文件") }
        if let reading = delta.reading { parts.append("阅读记录 × "+String(reading.count)) }
        if delta.fresh { parts.append(delta.packV1 == true ? "新增漫画 · 打包传输" : "新增漫画") }
        if !delta.added.isEmpty {
            let names = delta.added.prefix(3).map { Episode($0)?.title ?? $0 }.joined(separator:"、")
            parts.append(delta.added.count > 3 ? "新增 \(delta.added.count) 话" : "新增 " + names)
        }
        if !delta.renamed.isEmpty { parts.append("章节改名") }
        if delta.reorder { parts.append("章节顺序") }
        let updates = paths + delta.removed
        if updates.contains(where:{ $0.hasSuffix(".cover") }) { parts.append("封面") }
        if updates.contains(where:{ $0.hasSuffix(".manga-info.json") }) { parts.append("漫画信息") }
        let pages = paths.filter { !($0 as NSString).lastPathComponent.hasPrefix(".") }.count
        if pages > 0 { parts.append("\(pages) 页") }
        let removed = delta.removed.filter { !($0 as NSString).lastPathComponent.hasPrefix(".") }.count
        if removed > 0 { parts.append("移除 \(removed) 个已同步文件") }
        detail = delta.changed ? parts.joined(separator:" · ") : "已是最新"
    }
}
// Keep only folder locations between plans. A large library can have many
// megabytes of page hashes, so load the matching manifest again on demand.
private struct SyncLibraryIndex {
    private var locations = [UUID: URL]()

    private var placements = [UUID:ChapterPlacement]()
    func placement(_ id:UUID?) -> ChapterPlacement? { id.flatMap { placements[$0] } }

    init(base:URL = library) throws {
        for folder in folders(base) {
            let merged = fm.fileExists(atPath:MergePlan.log(folder).path)
            guard let id = Self.read(folder)?.identity ?? (merged ? MergePlan.identity(folder) : nil) else { continue }
            guard locations.updateValue(folder, forKey: id) == nil else {
                throw PairError("设备图库中有重复的同步标识 · " + folder.lastPathComponent)
            }
            if merged && isSeries(folder) {
                for (position,child) in orderedFolders(folder).enumerated() {
                    guard let childID = Self.read(child)?.identity else { continue }
                    guard locations.updateValue(child,forKey:childID) == nil else { throw PairError("单话同步标识冲突") }
                    placements[childID] = ChapterPlacement(series:id,title:folder.lastPathComponent,
                                                          chapter:child.lastPathComponent,position:position)
                }
            }
        }
    }

    private static func read(_ folder: URL) -> Manifest? {
        let marker = folder.appendingPathComponent(syncMarker)
        guard let data = try? Data(contentsOf: marker),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.valid else { return nil }
        return manifest
    }

    func lookup(_ id: UUID?) throws -> (root: URL, manifest: Manifest)? {
        guard let id, let folder = locations[id] else { return nil }
        if Self.read(folder) == nil, isSeries(folder), MergePlan.identity(folder) == id {
            // First update after the receiver created this series locally.
            let children = orderedFolders(folder)
            var ids = [String:UUID]()
            for child in children { ids[child.lastPathComponent] = Self.read(child)?.identity }
            let prior = Manifest(name:folder.lastPathComponent,files:[],chapters:children.map(\.lastPathComponent),
                                 identity:id,stamps:[],remaining:0,chapterIDs:ids)
            return (folder,prior)
        }
        guard let saved = Self.read(folder), saved.identity == id else {
            throw PairError("设备图库已变动，请重新同步")
        }
        return (folder, saved)
    }
}

private struct IncomingBook {
    let manifest: Manifest
    let existing: URL?
    let adoption:MergePlan?
    let delta: Delta
    let needsUpgrade: Bool
    let network:[Int]
    var response:Delta {
        var result = delta
        result.reused = delta.requested.count-network.count
        result.requested = network
        return result
    }

    init(_ incoming: Manifest, index: SyncLibraryIndex?) throws {
        guard incoming.chapterIDs != nil else { throw PairError("请更新 Mac 端后再同步") }
        let match = try index?.lookup(incoming.identity)
        let previous = match?.manifest
        let root = match?.root
        if let previous, (previous.chapters == nil) != (incoming.chapters == nil) {
            throw PairError("漫画与系列类型不一致 · " + incoming.name)
        }
        manifest = incoming
        existing = root
        needsUpgrade = previous?.chapterIDs == nil
        let oldChapters = previous?.chapters ?? []
        var change = Delta()
        change.fresh = root == nil
        if change.fresh, incoming.identity != nil, incoming.supportsPackV1 == true {
            change.packV1 = true
        }
        let chapters = incoming.chapters ?? []
        // Match singles by the Mac UUID, never by a title or a file name.
        var originals = [String:URL]()
        if incoming.identity != nil {
            for chapter in chapters {
                guard let cid = incoming.chapterIDs?[chapter],let prior = try index?.lookup(cid),
                      prior.manifest.chapters == nil else { continue }
                if let location = index?.placement(cid) {
                    guard location.series == incoming.identity else { throw PairError("章节已归入其他漫画，请先整理两端的章节") }
                } else {
                    originals[chapter] = prior.root
                }
            }
        }
        if let seed = originals.values.first {
            var merge = MergePlan(seed:seed,libraryItems:[seed],destination:root)
            merge.title = incoming.name
            merge.seriesID = incoming.identity
            merge.adopting = true
            merge.sources = chapters.compactMap { originals[$0] }
            merge.names = Dictionary(uniqueKeysWithValues:originals.map { ($0.value,$0.key) })
            adoption = merge
            change.adopted = originals.count
        } else { adoption = nil }
        change.placement = index?.placement(incoming.identity)
        let chapterNames = Set(chapters)
        let known = previous?.chapterIDs ?? [:]
        let previousNames = Dictionary(uniqueKeysWithValues:known.map { ($0.value,$0.key) })
        let present = Set(root.map { folders($0).map(\.lastPathComponent) } ?? [])
        for chapter in chapters {
            if let key = incoming.chapterIDs?[chapter], let old = previousNames[key], old != chapter, present.contains(old) {
                guard !present.contains(chapter), !chapterNames.contains(old) else { throw PairError("章节名称冲突 · " + chapter) }
                change.renamed[chapter] = old
            } else if !present.contains(chapter) && originals[chapter] == nil { change.added.append(chapter) }
            else if present.contains(chapter) && originals[chapter] != nil { throw PairError("章节名称冲突 · " + chapter) }
        }
        let newNames = Dictionary(uniqueKeysWithValues:change.renamed.map { ($0.value,$0.key) })
        let priorOrder = oldChapters.map { newNames[$0] ?? $0 }
        let installedOrder = try incoming.retainingSkipped(from:previous,present:present).chapters ?? []
        change.reorder = priorOrder != installedOrder && change.added.isEmpty
        func original(_ path: String) -> String {
            let fields = path.components(separatedBy:"/")
            if fields.count == 2, let old = change.renamed[fields[0]] { return old + "/" + fields[1] }
            return path
        }
        let cache = DigestIndex()
        var retained = Set<String>()
        for (i,path) in incoming.files.enumerated() {
            let old = original(path)
            retained.insert(old)
            let fields = old.components(separatedBy:"/")
            let source = fields.count == 2 ? originals[fields[0]]?.appendingPathComponent(fields[1]) : nil
            if let file = source ?? root?.appendingPathComponent(old), let stamp = try? FileStamp(file),
               try cache.checksum(file,stamp:stamp,page:false) == incoming.stamps[i] { continue }
            change.requested.append(i)
        }
        if let previous, let root {
            let foldedPaths = Set(retained.map { $0.lowercased() })
            for old in previous.files where !retained.contains(old) {
                guard !foldedPaths.contains(old.lowercased()) else { throw PairError("文件名大小写冲突 · " + old) }
                let fields = old.components(separatedBy:"/")
                // Keep chapters that have been removed on the Mac.
                if fields.count == 2 && !chapterNames.contains(newNames[fields[0]] ?? fields[0]) { continue }
                if fm.fileExists(atPath:root.appendingPathComponent(old).path) {
                    change.removed.append(fields.count == 2 ? (newNames[fields[0]] ?? fields[0]) + "/" + fields[1] : old)
                }
            }
        }
        if incoming.identity != nil, let remote = incoming.reading {
            var local = root.map { incoming.records(in:$0,renamed:change.renamed) } ?? [:]
            for (name,source) in originals { local[name] = ReadingProgress.load(source) }
            var updates = [String:ReadingProgress]()
            for key in incoming.readingKeys where remote[key] != local[key] {
                updates[key] = (local[key] ?? ReadingProgress()).merged(with:remote[key] ?? ReadingProgress())
            }
            if !updates.isEmpty { change.reading = updates }
        }
        if incoming.identity != nil,change.placement == nil,let settings = incoming.personal {
            let local = root.map(PersonalState.read)
            if local != settings { change.personal = local?.merge(settings) ?? settings }
        }
        network = change.requested.filter { i in
            guard incoming.identity != nil,let data = try? Data(contentsOf:Storage.part(incoming.stamps[i]),options:.mappedIfSafe) else { return true }
            return digest(data) != incoming.stamps[i]
        }
        delta = change
    }

    func install(_ temp: URL,base:URL = library,defaults:UserDefaults = .standard) throws -> URL {
        var metadata = manifest
        if let existing,manifest.sourceOrder != nil,fm.fileExists(atPath:existing.appendingPathComponent(syncMarker).path) {
            let old = try JSONDecoder().decode(Manifest.self,from:Data(contentsOf:existing.appendingPathComponent(syncMarker)))
            guard old.valid,old.identity == manifest.identity else { throw PairError("同步期间图库发生变化") }
            metadata = try manifest.retainingSkipped(from:old,present:Set(folders(existing).map(\.lastPathComponent)))
        }
        metadata.sourceOrder = nil
        metadata.reading = nil
        metadata.personal = nil
        let marker = try JSONEncoder().encode(metadata)
        let result: URL
        let adopted = try adoption?.apply(in:base,defaults:defaults)
        if let existing = adopted ?? existing {
            if !delta.changed && !needsUpgrade { return existing }
            // Only touch changed paths. Backups are same-volume renames, not copies.
            var undo = [() throws -> Void]()
            do {
                func move(_ from: URL, _ to: URL) throws {
                    try fm.moveItem(at:from,to:to)
                    undo.append { try fm.moveItem(at:to,to:from) }
                }
                for (new,old) in delta.renamed {
                    try move(existing.appendingPathComponent(old),existing.appendingPathComponent(new))
                }
                for name in delta.added {
                    try move(temp.appendingPathComponent(name),existing.appendingPathComponent(name))
                }
                let added = Set(delta.added)
                let modified = delta.requested.map { manifest.files[$0] }.filter {
                    let parts = $0.components(separatedBy:"/")
                    return parts.count == 1 || !added.contains(parts[0])
                }
                for path in modified + delta.removed {
                    let target = existing.appendingPathComponent(path)
                    if fm.fileExists(atPath:target.path) {
                        // Never back up a chapter directory as if it were a removable page.
                        _ = try FileStamp(target)
                        try move(target,temp.appendingPathComponent(".backup-" + UUID().uuidString))
                    }
                }
                for path in modified {
                    try move(temp.appendingPathComponent(path),existing.appendingPathComponent(path))
                }
                try marker.write(to:existing.appendingPathComponent(syncMarker),options:.atomic)
            } catch {
                for restore in undo.reversed() { try? restore() }
                if let adopted { try MergePlan.undo(adopted,defaults:defaults) }
                throw error
            }
            result = existing
        } else {
            if manifest.identity != nil { try marker.write(to:temp.appendingPathComponent(syncMarker)) }
            result = try finish(temp,manifest.name,in:base)
        }
        if let order = metadata.chapters {
            defaults.set(order,forKey:result.path)
            if fm.fileExists(atPath:MergePlan.log(result).path) {
                try? JSONEncoder().encode(order).write(to:result.appendingPathComponent(".merge-order"),options:.atomic)
            }
        }
        if manifest.identity != nil && !delta.requested.isEmpty {
            let cache = DigestIndex()
            for i in delta.requested {
                let file = result.appendingPathComponent(manifest.files[i])
                if let stamp = try? FileStamp(file) {
                    cache.record(file,stamp:stamp,hash:manifest.stamps[i])
                }
            }
        }
        return result
    }
}

@MainActor final class Transfer: ObservableObject {
    @Published var paused = false
    @Published var speed = ""
    @Published var plannedCount = 0
    @Published var inventory = ""
    @Published var policy = SyncPolicy()
    @Published var status = ""
    @Published var address = ""
    @Published var code = ""
    @Published var busy = false
    @Published var completed = false
    @Published var preview = [SyncSummary]()
    @Published var progress: Double?
    @Published var received: URL?
    private var channel: Channel?
    private var listener: NWListener?

    @Published var devices = [String]()
    @Published var selectedDevice = ""
    @Published var manual = false
    @Published private(set) var trusted = UserDefaults.standard.dictionary(forKey:"pairedReaders") as? [String:Data] ?? [:]
    private var browser: NWBrowser?
    private var endpoints = [String:NWEndpoint]()
    private var failures = 0
    private var blockedUntil = Date.distantPast
    private var peerName: String { manual ? address.trimmingCharacters(in:.whitespacesAndNewlines) : selectedDevice }
    var paired: Bool { trusted[peerName] != nil }
    private func remember(_ peer: Data, as name: String) {
        trusted[name] = peer
        UserDefaults.standard.set(trusted,forKey:"pairedReaders")
    }
    func forget() {
        #if os(macOS)
        trusted.removeValue(forKey:peerName)
        #else
        trusted.removeAll()
        code = Self.pin()
        #endif
        UserDefaults.standard.set(trusted,forKey:"pairedReaders")
    }
    static func pin() -> String { String(format:"%04d",Int.random(in:0...9999)) }

    #if os(macOS)
    func discover() {
        completed = false
        inventory = ""
        progress = nil
        browser?.cancel()
        manual = false
        code = ""
        devices = []
        endpoints = [:]
        let scan = NWBrowser(for:.bonjour(type:serviceType,domain:nil),using:.tcp)
        browser = scan
        scan.browseResultsChangedHandler = { [weak self, weak scan] results,_ in
            Task { @MainActor in
                guard let self, let scan, self.browser === scan else { return }
                var found = [String:NWEndpoint]()
                for result in results {
                    if case let .service(name,_,_,_) = result.endpoint {
                        found[name] = result.endpoint
                    }
                }
                self.endpoints = found
                self.devices = found.keys.sorted()
                if !self.busy && !self.devices.contains(self.selectedDevice) {
                    self.selectedDevice = self.devices.first { self.trusted[$0] != nil } ?? self.devices.first ?? ""
                }
            }
        }
        scan.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .waiting:
                Task { @MainActor in self?.status = "请检查本地网络权限，或手动输入 IP" }
            default: break
            }
        }
        scan.start(queue:.main)
    }
    #endif

    func stop() {
        paused = false
        speed = ""
        preview = []
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        channel?.close()
        channel = nil
        busy = false
    }

    #if os(macOS)
    func send(_ folder: URL) { sendBatch([folder],sync:false) }
    func sendBatch(_ input: [URL],sync: Bool,includeReading: Bool = true,attempt:Int = 0) {
        let strategy = sync ? policy : SyncPolicy()
        let batch = input.filter { root in
            guard strategy.mode != "全部同步" else { return true }
            return !strategy.chapters(isSeries(root) ? orderedFolders(root) : [root]).isEmpty
        }
        guard !batch.isEmpty else { status = "暂无可同步的漫画"; return }
        guard !busy else { return }
        plannedCount = batch.count
        let name = peerName
        let pin = code.trimmingCharacters(in:.whitespacesAndNewlines)
        let known = trusted[name]
        guard let endpoint = manual ? (IPv4Address(name).map { NWEndpoint.hostPort(host:.ipv4($0),port:49876) }) : endpoints[name] else {
            status = "请选择接收设备 或输入正确的 IP 地址"; return
        }
        guard known != nil || (pin.utf8.count == 4 && pin.utf8.allSatisfy({ (48...57).contains($0) })) else {
            status = "请输入设备上的 4 位数字配对码"; return
        }
        let socket = NWConnection(to:endpoint,using:.tcp)
        let pipe = Channel(socket)
        channel = pipe
        busy = true
        paused = false
        speed = ""
        progress = nil
        status = "正在连接设备…"
        Task {
            defer { pipe.close(); if channel === pipe { preview = []; busy = false; channel = nil } }
            do {
                let peer = try await pipe.handshake(Identity.load(),client:true)
                if let known, peer != known { throw PairError("设备身份已变更，请核实设备后重新配对") }
                if !manual && !name.contains(Identity.tag(peer)) { throw PairError("设备标识不匹配") }
                try await pipe.write(Data((known == nil ? pin : "resume").utf8))
                let reply = try await pipe.read(timeout:30)
                guard reply == Data("paired".utf8) else {
                    if known != nil { trusted.removeValue(forKey:name); UserDefaults.standard.set(trusted,forKey:"pairedReaders") }
                    throw PairError("配对失败，请查看设备上最新的 4 位配对码后重试")
                }
                guard channel === pipe else { return }
                remember(peer,as:name)
                code = ""
                var plans = [(OutgoingBook,Delta)]()
                var summaries = [SyncSummary]()
                for (position,folder) in batch.enumerated() {
                    guard channel === pipe else { throw CancellationError() }
                    status = "正在比对 \(position+1)/\(batch.count) · " + bookTitle(folder)
                    let book = try await Task.detached {
                        try OutgoingBook(folder:folder,sync:sync,remaining:batch.count-position-1,includeReading:includeReading,policy:strategy)
                    }.value
                    try await pipe.write(JSONEncoder().encode(book.manifest))
                    let delta = try JSONDecoder().decode(Delta.self,from:await pipe.read(4_000_000,timeout:300))
                    guard book.manifest.accepts(reading: delta.reading, personal: delta.personal),
                          delta.requested.count <= book.sources.count,
                          Set(delta.requested).count == delta.requested.count,
                          delta.requested.allSatisfy(book.sources.indices.contains) else { throw PairError("设备端需要更新") }
                    if let count = delta.deviceCount,let bytes = delta.deviceSize {
                        inventory = "设备图库 · \(count) 部 · " + Storage.label(bytes)
                    }
                    plans.append((book,delta))
                    summaries.append(SyncSummary(book,delta,bookTitle(folder)))
                }
                guard channel === pipe else { throw CancellationError() }
                let placements = plans.indices.compactMap { i in plans[i].1.placement.map { (batch[i],$0) } }
                let merges = try ChapterPlacement.plans(placements,selected:batch)
                let included = Set(merges.flatMap(\.sources))
                for i in plans.indices where plans[i].1.placement != nil && !included.contains(batch[i]) {
                    plans[i].1.placement = nil
                    summaries[i] = SyncSummary(plans[i].0,plans[i].1,bookTitle(batch[i]))
                }
                if sync && plans.contains(where:{ $0.1.changed }) {
                    status = "确认本次变更"
                    preview = summaries
                    let deadline = Date().addingTimeInterval(270)
                    while !preview.isEmpty {
                        guard channel === pipe else { throw CancellationError() }
                        guard Date() < deadline else { throw PairError("预览已过期，请重新检查") }
                        try await Task.sleep(for:.milliseconds(150))
                    }
                }
                guard channel === pipe else { throw CancellationError() }
                try await pipe.write(Data("commit".utf8))
                let total = summaries.reduce(Int64(0)) { $0 + $1.bytes }
                var began = Date()
                var sent = 0
                var bytes: Int64 = 0
                for (pos,plan) in plans.enumerated() {
                    let (book,delta) = plan
                    let packed = delta.packV1 == true
                    guard !packed || (sync && delta.fresh) else { throw CocoaError(.fileReadCorruptFile) }
                    var cursor = 0
                    while cursor < delta.requested.count {
                        guard channel === pipe else { throw CancellationError() }
                        let pauseStart = Date()
                        while paused {
                            guard channel === pipe else { return }
                            try await Task.sleep(for:.milliseconds(180))
                        }
                        began.addTimeInterval(Date().timeIntervalSince(pauseStart))
                        let start = cursor
                        let (data,end) = try await Task.detached {
                            try BookPack.block(book,indices:delta.requested,start:start,packed:packed)
                        }.value
                        let mode = packed ? "打包发送" : "文件"
                        status = "\(summaries[pos].title) · \(mode) \(end)/\(delta.requested.count)"
                        try await pipe.write(data)
                        bytes += Int64(data.count - (packed ? 4*(end-start) : 0))
                        let rate = Double(bytes)/max(0.01,Date().timeIntervalSince(began))
                        speed = Storage.label(Int64(rate)) + "/秒 · 约剩 \(Int(Double(total-bytes)/max(1,rate))) 秒"
                        sent += end-start
                        cursor = end
                        progress = Double(bytes)/Double(max(1,total))
                    }
                    guard try await pipe.read(timeout:300) == Data("ok".utf8) else { throw CocoaError(.fileReadCorruptFile) }
                    if sync && includeReading {
                        try book.manifest.apply(delta.reading,in:batch[pos])
                        delta.personal?.install(batch[pos])
                    }
                }
                if sync {
                    for merge in merges {
                        do { _ = try merge.apply() }
                        catch { throw PairError("文件已同步，归类失败 · " + error.localizedDescription) }
                    }
                }
                UserDefaults.standard.set(Date(),forKey:"lastSync."+name)
                completed = true
                let updates = plans.filter { $0.1.changed }.count
                status = sync ? (updates == 0 ? "图库已是最新 · 无需传输" : "已更新 \(updates) 部 · 传输 \(sent) 个文件") : "设备已接收 · " + bookTitle(batch[0])
            } catch {
                if channel === pipe, sync, attempt < 2, trusted[name] != nil, !(error is PairError), !(error is CancellationError) {
                    status = "连接中断 · 即将重试 \(attempt+1)/2"
                    try? await Task.sleep(for:.seconds(2+attempt))
                    guard channel === pipe else { return }
                    busy = false
                    sendBatch(batch,sync:true,includeReading:includeReading,attempt:attempt+1)
                    return
                }
                if channel === pipe { status = "发送失败 · " + pipe.failure(error) + "（" + status + "）" }
            }
        }
    }
    #else
    func start() {
        stop()
        code = Self.pin()
        #if targetEnvironment(simulator)
        address = "127.0.0.1"
        #else
        address = localIP()
        #endif
        do {
            let server = try NWListener(using: .tcp, on: 49876)
            let id = Identity.tag(try Identity.load().publicKey.rawRepresentation)
            #if os(iOS)
            let prefix = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
            #else
            let prefix = address == "127.0.0.1" ? "TV Simulator" : "Apple TV"
            #endif
            selectedDevice = prefix + " · " + id
            server.service = NWListener.Service(name:selectedDevice,type:serviceType)
            listener = server
            status = "正在启动…"
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready: self.status = "等待 Mac 发送"
                case .failed(let error): self.status = error.localizedDescription
                default: break
                }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                guard let self, let server, self.listener === server, !self.busy else { connection.cancel(); return }
                self.receive(connection)
                }
            }
            server.start(queue: .main)
        } catch { status = error.localizedDescription }
    }

    func receive(_ connection: NWConnection) {
        busy = true
        let pipe = Channel(connection)
        channel = pipe
        Task {
            defer { pipe.close(); if channel === pipe { preview = []; busy = false; channel = nil } }
            do {
                let peer = try await pipe.handshake(Identity.load(),client:false)
                let proof = try await pipe.read(16,timeout:30)
                guard channel === pipe else { return }
                let tag = Identity.tag(peer)
                let returning = trusted[tag] == peer && proof == Data("resume".utf8)
                if !returning {
                    guard Date() >= blockedUntil else {
                        try await pipe.write(Data("wait".utf8))
                        throw PairError("尝试过多，请等待 30 秒再配对")
                    }
                    guard proof == Data(code.utf8) else {
                        failures += 1
                        if failures >= 3 {
                            failures = 0
                            blockedUntil = Date().addingTimeInterval(30)
                            code = Self.pin()
                        }
                        try await pipe.write(Data("retry".utf8))
                        throw PairError("配对码不匹配，请在 Mac 端重试")
                    }
                    failures = 0
                    remember(peer,as:tag)
                    code = Self.pin()
                }
                try await pipe.write(Data("paired".utf8))
                var plans = [IncomingBook]()
                var batch = SyncBatch()
                var libraryIndex: SyncLibraryIndex?
                repeat {
                    status = "正在比对图库…"
                    let data = try await pipe.read(8_000_000,timeout:300)
                    let manifest = try batch.decode(data)
                    if manifest.identity != nil, libraryIndex == nil {
                        libraryIndex = try await Task.detached { try SyncLibraryIndex() }.value
                    }
                    let plan = try await Task.detached { [libraryIndex] in
                        try IncomingBook(manifest, index: libraryIndex)
                    }.value
                    guard channel === pipe else { throw CancellationError() }
                    plans.append(plan)
                    var response = plan.response
                    if plans.count == 1 {
                        let stats = await Task.detached { (folders(library).count,Storage.bytes(library)) }.value
                        response.deviceCount = stats.0
                        response.deviceSize = stats.1
                    }
                    try await pipe.write(JSONEncoder().encode(response))
                } while !batch.complete
                status = "等待 Mac 确认同步"
                guard try await pipe.read(32,timeout:300) == Data("commit".utf8) else { throw CancellationError() }
                var last: URL?
                for plan in plans {
                    guard channel === pipe else { throw CancellationError() }
                    let installed = try await accept(plan,pipe:pipe)
                    try await Task.detached {
                        #if os(tvOS)
                        try ReadingProgress.bind(plan.manifest,root:installed)
                        #endif
                        try plan.manifest.apply(plan.delta.reading,in:installed)
                    }.value
                    plan.delta.personal?.install(installed)
                    last = installed
                    try await pipe.write(Data("ok".utf8))
                }
                let stamps = plans.flatMap { plan in plan.delta.requested.map { plan.manifest.stamps[$0] } }
                await Task.detached {
                    for hash in Set(stamps) { try? fm.removeItem(at:Storage.part(hash)) }
                }.value
                if channel === pipe, let last {
                    let changes = plans.filter { $0.delta.changed }.count
                    status = plans.first?.manifest.identity == nil ? "已接收 " + bookTitle(last) :
                        (changes == 0 ? "图库已是最新" : "已更新 \(changes) 部漫画")
                    received = last
                }
            } catch {
                if channel === pipe { status = "接收失败 · " + pipe.failure(error) + "（" + status + "）" }
            }
        }
    }

    private func accept(_ plan: IncomingBook, pipe: Channel) async throws -> URL {
        if let existing = plan.existing, !plan.delta.filesChanged && !plan.needsUpgrade { return existing }
        let temp = try stage()
        defer { try? fm.removeItem(at:temp) }
        let manifest = plan.manifest
        if manifest.chapters != nil { try markSeries(temp) }
        for name in plan.delta.added {
            try fm.createDirectory(at:temp.appendingPathComponent(name),withIntermediateDirectories:false)
        }
        let requested = plan.network
        let incoming = Set(requested)
        for i in plan.delta.requested where !incoming.contains(i) {
            let target = temp.appendingPathComponent(manifest.files[i])
            try fm.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
            let data = try Data(contentsOf:Storage.part(manifest.stamps[i]))
            guard digest(data) == manifest.stamps[i] else { throw CocoaError(.fileReadCorruptFile) }
            try data.write(to:target,options:.withoutOverwriting)
        }
        let packed = plan.delta.packV1 == true
        var cursor = 0
        while cursor < requested.count {
            guard channel === pipe else { throw CancellationError() }
            let mode = packed ? "正在解包" : "正在接收"
            status = "\(mode) \(manifest.name) · \(cursor+1)/\(requested.count)"
            let block = try await pipe.read(packed ? BookPack.limit : maxPage,timeout:3600)
            let start = cursor
            cursor += try await Task.detached {
                func store(_ data: Data,_ offset: Int) throws {
                    let index = requested[start+offset]
                    let file = temp.appendingPathComponent(manifest.files[index])
                    guard digest(data) == manifest.stamps[index] else { throw PairError("文件校验失败") }
                    if file.lastPathComponent == ".manga-info.json" {
                        _ = try JSONDecoder().decode(MangaInfo.self,from:data)
                    } else if CGImageSourceCreateWithData(data as CFData,nil) == nil { throw CocoaError(.fileReadCorruptFile) }
                    try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
                    try data.write(to:file,options:.withoutOverwriting)
                    if manifest.identity != nil {
                        try? fm.createDirectory(at:Storage.chunks,withIntermediateDirectories:true)
                        try? data.write(to:Storage.part(manifest.stamps[index]),options:.atomic)
                    }
                }
                if packed { return try BookPack.unpack(block,remaining:requested.count-start,write:store) }
                try store(block,0)
                return 1
            }.value
        }
        guard channel === pipe else { throw CancellationError() }
        let installed = try plan.install(temp)

        return installed
    }

    func localIP() -> String {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return "请检查网络" }
        defer { freeifaddrs(list) }
        for p in sequence(first: list, next: { $0.pointee.ifa_next }) {
            guard String(cString: p.pointee.ifa_name).hasPrefix("en"),
                  let a = p.pointee.ifa_addr, a.pointee.sa_family == AF_INET else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &buffer, socklen_t(buffer.count),nil,0,NI_NUMERICHOST) == 0 {
                return String(cString: buffer)
            }
        }
        return "请连接局域网"
    }
    #endif
}

#if os(macOS)
import CoreServices

// File events warm the local cache. Always reconcile file stamps when connecting,
// so a missed event or a change made while the app was closed is harmless.
final class LibraryWatcher: ObservableObject {
    private(set) var changes = Set<String>()
    @Published private(set) var revision = 0
    private var stream: FSEventStreamRef?
    private var pending: DispatchWorkItem?
    private var paths = Set<String>()
    private let queue = DispatchQueue(label:"MangaReader.index",qos:.utility)

    init() {
        try? fm.createDirectory(at:library,withIntermediateDirectories:true)
        var context = FSEventStreamContext(version:0,info:Unmanaged.passUnretained(self).toOpaque(),retain:nil,release:nil,copyDescription:nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(nil,{ _,info,_,raw,_,_ in
            guard let info else { return }
            let owner = Unmanaged<LibraryWatcher>.fromOpaque(info).takeUnretainedValue()
            let values = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as NSArray
            owner.changed(values.compactMap { $0 as? String })
        },&context,[library.resolvingSymlinksInPath().path] as CFArray,FSEventStreamEventId(kFSEventStreamEventIdSinceNow),0.35,flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream,.main)
            FSEventStreamStart(stream)
        }
    }
    deinit {
        pending?.cancel()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
    private func changed(_ files: [String]) {
        let root = (library.path as NSString).resolvingSymlinksInPath
        for raw in files {
            let path = (raw as NSString).resolvingSymlinksInPath
            guard path.hasPrefix(root + "/") else { continue }
            let parts = path.dropFirst(root.count+1).split(separator:"/")
            guard let first = parts.first, !first.hasPrefix("."), let last = parts.last,
                  !last.hasPrefix(".") || last == ".cover" || last == ".manga-info.json" else { continue }
            paths.insert(path)
        }
        guard !paths.isEmpty else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let files = self.paths
            self.paths.removeAll()
            for path in files {
                let folder = URL(fileURLWithPath:path).deletingLastPathComponent()
                try? fm.removeItem(at:ReaderCache.file(folder,".summary"))
            }
            self.changes = files
            self.revision += 1
            self.queue.async {
                let cache = DigestIndex()
                for path in files {
                    let file = URL(fileURLWithPath:path)
                    if let stamp = try? FileStamp(file) {
                        _ = try? cache.checksum(file,stamp:stamp,page:!file.lastPathComponent.hasPrefix("."))
                    }
                }
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline:.now()+0.35,execute:work)
    }
}
#endif
// Bound synchronous ImageIO work during rapid scrolling. Cancelled queued pages skip decoding.
actor StripDecoder {
    static let lanes = [StripDecoder(), StripDecoder()]
    func load(_ page: Page, _ limit: Int) -> CGImage? { page.cachedDecode(limit:limit) }
}
