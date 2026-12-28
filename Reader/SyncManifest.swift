import Foundation

func validName(_ name: String) -> Bool {
    // Check filesystem bytes, including separators followed by combining marks.
    let bytes = name.utf8
    return (1...255).contains(bytes.count) && bytes.first != 0x2E
        && !bytes.contains(0x2F) && !bytes.contains(0)
}

#if os(macOS)
    struct SyncSelection {
        var excluded = Set<URL>()
        var includeReading = true

        // Preserve library order and filter before computing the wire batch size.
        func selected(from books: [URL]) -> [URL] {
            books.filter { !excluded.contains($0) }
        }
    }
#endif

struct Manifest: Codable {
    let name: String
    let files: [String]
    let chapters: [String]?
    let identity: UUID?
    let stamps: [String]
    let remaining: Int
    var supportsPackV1: Bool?
    var chapterIDs: [String: UUID]? = nil

    var sourceOrder: [String]?
    var personal: PersonalState?
    var reading: [String: ReadingProgress]?

    // Only resolve chapter names from the validated manifest, never from a peer's delta.
    var readingKeys: [String] { chapters ?? [""] }
    func records(in root: URL, renamed: [String: String] = [:]) -> [String: ReadingProgress] {
        var records = [String: ReadingProgress]()
        for key in readingKeys {
            records[key] = ReadingProgress.load(
                key.isEmpty ? root : root.appendingPathComponent(renamed[key] ?? key))
        }
        return records
    }

    func apply(_ records: [String: ReadingProgress]?, in root: URL) throws {
        guard let records else { return }
        for key in readingKeys {
            try records[key]?.save(key.isEmpty ? root : root.appendingPathComponent(key))
        }
    }

    // A partial update must not forget unselected local chapters or move them to the end.
    func retainingSkipped(from old: Manifest?, present: Set<String>) throws -> Manifest {
        guard let old, let sourceOrder, let selected = chapters else { return self }
        let incomingIDs = Set((chapterIDs ?? [:]).values)
        var ids = chapterIDs ?? [:]
        var preserved = Set<String>()
        for (name, key) in old.chapterIDs ?? [:]
        where present.contains(name) && !incomingIDs.contains(key) && ids[name] == nil {
            ids[name] = key
            preserved.insert(name)
        }
        let sourceNames = Set(sourceOrder)
        let order =
            sourceOrder.filter { ids[$0] != nil }
            + (old.chapters ?? []).filter {
                preserved.contains($0) && !sourceNames.contains($0)
            }
        var paths = files
        var signatures = stamps
        for (i, path) in old.files.enumerated() {
            let components = path.components(separatedBy: "/")
            if components.count == 2 && preserved.contains(components[0]) {
                paths.append(path)
                signatures.append(old.stamps[i])
            }
        }
        guard order.count == selected.count + preserved.count else { throw CocoaError(.fileReadCorruptFile) }
        let result = Manifest(
            name: name, files: paths, chapters: order, identity: identity, stamps: signatures,
            remaining: remaining, chapterIDs: ids)
        guard result.valid else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    // Both the initial manifest and the reply may carry per-book data.
    func accepts(reading: [String: ReadingProgress]?, personal: PersonalState?) -> Bool {
        guard reading != nil || personal != nil else { return true }
        guard identity != nil, personal?.isValid != false else { return false }
        guard let reading else { return true }
        return Set(reading.keys).isSubset(of: Set(readingKeys))
    }

    var valid: Bool {
        let names = chapters ?? []
        guard validName(name), (0...5000).contains(remaining),
            names.count <= 15000, names.allSatisfy(validName),
            files.count <= 15000, files.count == stamps.count
        else { return false }

        // Distinct wire paths can refer to the same file on case-insensitive volumes.
        let groups = Set(names)
        if let order = sourceOrder {
            guard chapters != nil, order.count <= 15000, order.allSatisfy(validName),
                Set(order.map { $0.lowercased() }).count == order.count, groups.isSubset(of: Set(order))
            else { return false }
        }
        guard Set(names.map { $0.lowercased() }).count == names.count,
            Set(files.map { $0.lowercased() }).count == files.count
        else { return false }
        if let ids = chapterIDs {
            let keys = Set(ids.keys)
            guard keys.isSubset(of: groups), Set(ids.values).count == ids.count,
                identity == nil || keys == groups
            else { return false }
        }
        guard accepts(reading: reading, personal: personal) else { return false }
        return files.allSatisfy { path in
            let parts = path.components(separatedBy: "/")
            guard let leaf = parts.last, parts.count <= 2 else { return false }
            if parts.count == 2 && !groups.contains(parts[0]) { return false }
            if leaf == ".cover" || leaf == ".manga-info.json" { return true }
            return validName(leaf) && parts.count == (chapters == nil ? 1 : 2)
        }
    }
}

// Validate the whole batch before any plan can modify the library.
struct SyncBatch {
    private var remaining: Int?
    private var identities = Set<UUID>()
    private var bytesLeft = 64 * 1024 * 1024

    var complete: Bool { remaining == 0 }

    mutating func decode(_ data: Data) throws -> Manifest {
        guard data.count <= bytesLeft else { throw CocoaError(.fileReadTooLarge) }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.valid else { throw CocoaError(.fileReadCorruptFile) }
        if let remaining, manifest.remaining != remaining - 1 { throw CocoaError(.fileReadCorruptFile) }
        if let id = manifest.identity, !identities.insert(id).inserted {
            throw CocoaError(.fileReadCorruptFile)
        }
        remaining = manifest.remaining
        bytesLeft -= data.count
        return manifest
    }
}
