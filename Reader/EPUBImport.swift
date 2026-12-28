#if os(macOS)
    import Foundation

    private struct EPUBError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    // Read only referenced ZIP entries. Never extract archive paths to disk.
    struct ComicEPUB {
        let url: URL
        func read(_ path: String, limit: Int = 4_194_304) throws -> Data {
            guard !path.isEmpty, path.utf8.count <= 4096, !path.hasPrefix("-"), !path.utf8.contains(0) else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            var escaped = ""
            for scalar in path.unicodeScalars {
                if "\\*?[".unicodeScalars.contains(scalar) { escaped.append("\\") }
                escaped.unicodeScalars.append(scalar)
            }
            task.arguments = ["-p", url.path, escaped]
            task.standardInput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            let output = Pipe()
            task.standardOutput = output
            let finished = DispatchSemaphore(value: 0)
            task.terminationHandler = { _ in finished.signal() }
            try task.run()
            defer { try? output.fileHandleForReading.close() }
            var data = Data()
            while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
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
            var budget = 4_194_304
            return try document(path, budget: &budget)
        }

        private func document(_ path: String, budget: inout Int) throws -> XMLDocument {
            let data = try read(path, limit: min(budget, 4_194_304))
            budget -= data.count
            guard let text = String(data: data, encoding: .utf8), !text.contains("<!ENTITY"), !data.contains(0) else {
                throw EPUBError("不支持此 EPUB 的 XML 编码或实体声明")
            }
            return try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        }

        func resolve(_ href: String, from path: String) throws -> String {
            let base = URL(fileURLWithPath: "/" + path)
            guard let ref = URL(string: href, relativeTo: base), ref.isFileURL, ref.host == nil else {
                throw EPUBError("不支持外部图片链接")
            }
            return String(ref.standardizedFileURL.path.dropFirst())
        }

        func unpack(to out: URL) throws {
            let container = try document("META-INF/container.xml")
            guard
                let opf = try container.nodes(forXPath: "//*[local-name()='rootfile']/@full-path").first?
                    .stringValue
            else {
                throw EPUBError("缺少 EPUB 目录")
            }
            let package = try document(opf)
            var items = [String: (path: String, type: String)]()
            var cover: String?
            let coverID = try package.nodes(forXPath: "//*[local-name()='meta' and @name='cover']/@content")
                .first?.stringValue
            for case let item as XMLElement in try package.nodes(
                forXPath: "//*[local-name()='manifest']/*[local-name()='item']")
            {
                guard let id = item.attribute(forName: "id")?.stringValue,
                    let href = item.attribute(forName: "href")?.stringValue,
                    let type = item.attribute(forName: "media-type")?.stringValue,
                    type.hasPrefix("image/") || type.contains("html")
                else { continue }
                let path = try resolve(href, from: opf)
                items[id] = (path, type)
                if id == coverID
                    || item.attribute(forName: "properties")?.stringValue?.contains("cover-image") == true
                {
                    cover = path
                }
            }
            var paths = [String]()
            var xmlBudget = 32 * 1024 * 1024
            let maxPages = 5000
            let spine = try package.nodes(forXPath: "//*[local-name()='spine']/*[local-name()='itemref']")
            guard spine.count <= maxPages else { throw CocoaError(.fileReadTooLarge) }
            for case let entry as XMLElement in spine {
                if entry.attribute(forName: "linear")?.stringValue == "no" { continue }
                guard let id = entry.attribute(forName: "idref")?.stringValue, let item = items[id] else {
                    throw EPUBError("章节引用不完整")
                }
                guard paths.count < maxPages else { throw CocoaError(.fileReadTooLarge) }
                if item.type.hasPrefix("image/") && item.type != "image/svg+xml" {
                    paths.append(item.path)
                    continue
                }
                let html = try document(item.path, budget: &xmlBudget)
                let refs = try html.nodes(
                    forXPath:
                        "//*[local-name()='img']/@src | //*[local-name()='image']/@*[local-name()='href']")
                guard refs.count <= maxPages - paths.count else { throw CocoaError(.fileReadTooLarge) }
                for ref in refs {
                    if let href = ref.stringValue { paths.append(try resolve(href, from: item.path)) }
                }
            }
            guard !paths.isEmpty else { throw EPUBError("没有可读取的漫画页或页数超过限制") }
            var total = 0
            for (i, path) in paths.enumerated() {
                let bytes = try read(path, limit: maxPage)
                total += bytes.count
                guard total <= 2_147_483_648 else { throw CocoaError(.fileReadTooLarge) }
                let ext = (path as NSString).pathExtension.lowercased()
                let suffix =
                    ["jpg", "jpeg", "png", "webp", "avif", "gif", "heic"].contains(ext) ? ext : "img"
                try bytes.write(to: out.appendingPathComponent(String(format: "%05d.", i + 1) + suffix))
            }
            let pages = try Page.chapter(out)
            guard pages.count == paths.count else { throw EPUBError("部分漫画图片无法解码") }
            if let cover, let bytes = try? read(cover, limit: maxPage) { try? saveCover(bytes, for: out) }
        }
    }

    func importEPUBs(_ source: URL, into root: URL) throws -> URL? {
        let single = source.pathExtension.lowercased() == "epub" && !source.hasDirectoryPath
        let files =
            try single
            ? [source]
            : fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                .filter { $0.pathExtension.lowercased() == "epub" && !$0.hasDirectoryPath }
                .sorted { Episode.ordered($0.deletingPathExtension(), $1.deletingPathExtension()) }
        guard !files.isEmpty else { return nil }
        let staging = try stage()
        defer { try? fm.removeItem(at: staging) }
        if !single { try markSeries(staging) }
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            guard validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
            let out = single ? staging : staging.appendingPathComponent(name)
            if !single { try fm.createDirectory(at: out, withIntermediateDirectories: false) }
            do { try ComicEPUB(url: file).unpack(to: out) } catch {
                throw EPUBError(file.lastPathComponent + " · " + error.localizedDescription)
            }
            if !single && file == files.first && fm.fileExists(atPath: coverFile(out).path) {
                try fm.copyItem(at: coverFile(out), to: coverFile(staging))
            }
        }
        return try finish(
            staging, single ? source.deletingPathExtension().lastPathComponent : source.lastPathComponent,
            in: single ? root : library)
    }
#endif

#if os(iOS) || CHECKS
import Foundation
import zlib

// Read only indexed entries. Archive names are never used as extraction paths.
struct ComicArchive {
    private struct Entry {
        let offset, size, packed, method: Int
        let checksum: UInt32
    }
    private let bytes: Data
    private var entries = [String:Entry]()
    var paths: [String] { Array(entries.keys) }

    init(_ file: URL) throws {
        let data = try Data(contentsOf:file,options:.alwaysMapped)
        bytes = data
        let corrupt = CocoaError(.fileReadCorruptFile)
        guard data.count >= 22,
              let end = stride(from:data.count-22,through:max(0,data.count-65557),by:-1).first(where:{
                  data[$0] == 80 && data.word($0,4) == 0x06054b50 && $0+22+data.word($0+20) == data.count
              }), data.word(end+4,4) == 0, data.word(end+8) == data.word(end+10) else { throw corrupt }
        var cursor = data.word(end+16,4)
        guard cursor+data.word(end+12,4) == end else { throw corrupt }
        for _ in 0..<data.word(end+10) {
            guard cursor+46 <= end, data.word(cursor,4) == 0x02014b50 else { throw corrupt }
            let start = cursor+46, stop = start+data.word(cursor+28)
            let next = stop+data.word(cursor+30)+data.word(cursor+32)
            guard next <= end, stop-start <= 4096 else { throw corrupt }
            defer { cursor = next }
            let name = String(decoding:data[start..<stop],as:UTF8.self)
            if name.hasSuffix("/") { continue }
            let local = data.word(cursor+42,4)
            guard entries[name] == nil, local+30 <= data.count, data.word(local,4) == 0x04034b50,
                  data.word(cursor+8) & 1 == 0 else { throw corrupt }
            let offset = local+30+data.word(local+26)+data.word(local+28)
            let packed = data.word(cursor+20,4)
            guard offset+packed <= data.word(end+16,4) else { throw corrupt }
            entries[name] = Entry(offset:offset,size:data.word(cursor+24,4),packed:packed,
                                  method:data.word(cursor+10),checksum:UInt32(data.word(cursor+16,4)))
        }
        guard cursor == end else { throw corrupt }
    }

    func read(_ name:String, limit:Int = maxPage) throws -> Data {
        let corrupt = CocoaError(.fileReadCorruptFile)
        guard let e = entries[name], e.size > 0, e.packed > 0 else { throw corrupt }
        guard e.size <= limit, e.packed <= limit+65536 else { throw CocoaError(.fileReadTooLarge) }
        var result: Data
        if e.method == 0 && e.size == e.packed {
            result = bytes.subdata(in:e.offset..<e.offset+e.size)
        } else if e.method == 8 {
            var stream = z_stream()
            guard inflateInit2_(&stream,-MAX_WBITS,ZLIB_VERSION,Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw corrupt }
            defer { inflateEnd(&stream) }
            result = Data(count:e.size)
            try bytes.withUnsafeBytes { (src:UnsafeRawBufferPointer) in
                try result.withUnsafeMutableBytes { (dst:UnsafeMutableRawBufferPointer) in
                    stream.next_in = UnsafeMutablePointer(mutating:src.bindMemory(to:Bytef.self).baseAddress! + e.offset)
                    stream.avail_in = uInt(e.packed)
                    stream.next_out = dst.bindMemory(to:Bytef.self).baseAddress!
                    stream.avail_out = uInt(e.size)
                    guard inflate(&stream,Z_FINISH) == Z_STREAM_END, stream.total_out == e.size,
                          stream.avail_in == 0 else { throw corrupt }
                }
            }
        } else { throw corrupt }
        let crc = result.withUnsafeBytes { crc32(0,$0.bindMemory(to:Bytef.self).baseAddress,uInt(e.size)) }
        guard crc == e.checksum else { throw corrupt }
        return result
    }
}

private extension Data {
    func word(_ index:Int,_ length:Int = 2) -> Int {
        var value = 0
        for i in 0..<length { value |= Int(self[index+i]) << (8*i) }
        return value
    }
}

private final class ComicXML: NSObject, XMLParserDelegate {
    var items = [(String,[String:String])]()
    func parser(_ parser:XMLParser,didStartElement name:String,namespaceURI:String?,
                qualifiedName:String?,attributes attrs:[String:String]) {
        guard items.count < 30000 else { parser.abortParsing(); return }
        items.append((name,attrs))
    }
    static func parse(_ archive:ComicArchive,_ path:String) throws -> [(String,[String:String])] {
        let data = try archive.read(path,limit:4_194_304)
        guard let text = String(data:data,encoding:.utf8), !text.contains("<!ENTITY"), !text.utf8.contains(0)
        else { throw CocoaError(.fileReadCorruptFile) }
        let reader = ComicXML(), parser = XMLParser(data:data)
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { throw CocoaError(.fileReadCorruptFile) }
        return reader.items
    }
}

extension ComicArchive {
    func epubPages() throws -> [String] {
        let bad = CocoaError(.fileReadCorruptFile)
        func resolve(_ ref:String,_ base:String) throws -> String {
            guard let url = URL(string:ref,relativeTo:URL(fileURLWithPath:"/"+base,isDirectory:false)),
                  url.isFileURL, url.host == nil else { throw bad }
            return String(url.standardizedFileURL.path.dropFirst())
        }
        guard let opf = try ComicXML.parse(self,"META-INF/container.xml").first(where:{$0.0=="rootfile"})?.1["full-path"] else { throw bad }
        let package = try ComicXML.parse(self,opf)
        var refs = [String:String](), pages = [String]()
        for (tag,a) in package where tag == "item" {
            if let id = a["id"], let href = a["href"] { refs[id] = href }
        }
        var budget = 32*1024*1024
        for (tag,a) in package where tag == "itemref" && a["linear"] != "no" {
            guard let id = a["idref"], let href = refs[id] else { throw bad }
            let path = try resolve(href,opf)
            if ImportDraft.images.contains((path as NSString).pathExtension.lowercased()) { pages.append(path) }
            else {
                guard let entry = entries[path], entry.size <= budget else { throw bad }
                budget -= entry.size
                for (element,attrs) in try ComicXML.parse(self,path) where element == "img" || element == "image" {
                    if let src = attrs["src"] ?? attrs["xlink:href"] ?? attrs["href"] {
                        pages.append(try resolve(src,path))
                    }
                    guard pages.count <= 5000 else { throw CocoaError(.fileReadTooLarge) }
                }
            }
            guard pages.count <= 5000 else { throw CocoaError(.fileReadTooLarge) }
        }
        return pages
    }
}
#endif
