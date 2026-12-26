import Foundation
import ImageIO

struct Page: Identifiable, Sendable {
    let id: URL
    let ratio: CGFloat

    static func chapter(_ folder: URL) throws -> [Page] {
        let files = try FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
        return files.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }.compactMap { url in
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = meta[kCGImagePropertyPixelWidth] as? CGFloat,
                  let h = meta[kCGImagePropertyPixelHeight] as? CGFloat, min(w,h) > 0 else { return nil }
            let rotated = (meta[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
            return Page(id: url, ratio: rotated ? h/w : w/h)
        }
    }

    func decode(limit: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(id as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit.map { CGFloat($0) } ?? min(8192, 2048 * max(1, 1/ratio))
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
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
private struct PairError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// Persist only our private identity in Keychain. Peers are pinned by public key.
private enum Identity {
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
private final class Channel {
    let socket: NWConnection
    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    let timer = DispatchSource.makeTimerSource(queue: .main)
    init(_ socket: NWConnection) {
        self.socket = socket

        timer.setEventHandler { socket.cancel() }
        timer.schedule(deadline: .now()+30)
        timer.resume()
        socket.start(queue: .global(qos: .userInitiated))
    }
    func close() { timer.cancel(); socket.cancel() }

    func handshake(_ identity: Identity.Key, client: Bool) async throws -> Data {
        let nonce = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let hello = identity.publicKey.rawRepresentation + nonce
        try await sendBytes(hello)
        let remote = try await exact(64)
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
        timer.schedule(deadline: .now()+45)
        guard let key = sendKey else { throw PairError("未建立连接") }
        let payload = try AES.GCM.seal(data, using: key).combined!
        var count = UInt32(payload.count).bigEndian
        let frame = withUnsafeBytes(of: &count) { Data($0) } + payload
        try await sendBytes(frame)
    }

    private func sendBytes(_ frame:Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            socket.send(content: frame, completion: .contentProcessed { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            })
        }
    }

    func exact(_ size: Int) async throws -> Data {
        var bytes = Data()
        while bytes.count < size {
            let remaining = min(256*1024, size-bytes.count)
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

    func read(_ limit: Int = 1024) async throws -> Data {
        timer.schedule(deadline: .now()+45)
        let size = try await exact(4).reduce(0) { $0*256 + Int($1) }
        guard (28...limit+28).contains(size) else { throw CocoaError(.fileReadCorruptFile) }
        guard let key = receiveKey else { throw PairError("未建立连接") }
        let box = try AES.GCM.SealedBox(combined: await exact(size))
        return try AES.GCM.open(box, using: key)
    }
}

private struct Manifest: Codable {
    let name: String
    let files: [String]
    let chapters: [String]?
    let identity: UUID?
    let stamps: [String]
    let remaining: Int

    var valid: Bool {
        let groups = Set(chapters ?? [])
        guard validName(name), (0...5000).contains(remaining),
              files.count == stamps.count, files.count <= 15000,
              (chapters == nil || groups.count == chapters?.count),
              groups.allSatisfy(validName), files.count == Set(files).count else { return false }
        return files.allSatisfy { path in
            let parts = path.components(separatedBy:"/")
            guard let leaf = parts.last, parts.count <= 2 else { return false }
            if parts.count == 2 && !groups.contains(parts[0]) { return false }
            if leaf == ".cover" || leaf == ".manga-info.json" { return true }
            return validName(leaf) && parts.count == (chapters == nil ? 1 : 2)
        }
    }
}

private let syncMarker = ".sync-manifest"
private struct OutgoingBook {
    let manifest: Manifest
    let sources: [URL]

    init(folder: URL, sync: Bool, remaining: Int) throws {
        let series = isSeries(folder)
        let children = series ? folders(folder) : []
        var names = [String]()
        var urls = [URL]()
        var signatures = [String]()
        for dir in [folder] + children {
            let prefix = dir == folder ? "" : dir.lastPathComponent + "/"
            let pages = dir == folder && series ? [] : try Page.chapter(dir)
            var entries = pages.map { ($0.id.lastPathComponent,$0.id) }
            entries += [(".cover",coverFile(dir)),(".manga-info.json",MangaInfo.file(dir))].filter { fm.fileExists(atPath:$0.1.path) }
            for (leaf,url) in entries {
                let meta = try url.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey])
                guard let size = meta.fileSize, size <= maxPage else { throw CocoaError(.fileReadTooLarge) }
                names.append(prefix+leaf)
                urls.append(url)
                signatures.append("\(size):\(meta.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
        }
        var id: UUID?
        if sync {
            let marker = folder.appendingPathComponent(".sync-id")
            if let saved = try? String(contentsOf:marker,encoding:.utf8), let uuid = UUID(uuidString:saved) {
                id = uuid
            } else {
                let uuid = UUID()
                try uuid.uuidString.write(to:marker,atomically:true,encoding:.utf8)
                id = uuid
            }
        }
        manifest = Manifest(name:folder.lastPathComponent,files:names,chapters:series ? children.map(\.lastPathComponent) : nil,
                            identity:id,stamps:signatures,remaining:remaining)
        guard manifest.valid else { throw CocoaError(.fileReadCorruptFile) }
        sources = urls
    }
}
private let maxPage = 32*1024*1024
func validName(_ s: String) -> Bool {
    !s.isEmpty && !s.hasPrefix(".") && !s.contains("/") && !s.contains("\0") && s.utf8.count <= 255
}

@MainActor final class Transfer: ObservableObject {
    @Published var status = ""
    @Published var address = ""
    @Published var code = ""
    @Published var busy = false
    @Published var completed = false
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
    func sendBatch(_ batch: [URL],sync: Bool) {
        guard !batch.isEmpty else { status = "暂无可同步的漫画"; return }
        guard !busy else { return }
        let name = peerName
        let pin = code.trimmingCharacters(in:.whitespacesAndNewlines)
        let known = trusted[name]
        guard let endpoint = manual ? (IPv4Address(name).map { NWEndpoint.hostPort(host:.ipv4($0),port:49876) }) : endpoints[name] else {
            status = "请选择 Apple TV 或输入正确的 IP 地址"; return
        }
        guard known != nil || (pin.utf8.count == 4 && pin.utf8.allSatisfy({ (48...57).contains($0) })) else {
            status = "请输入电视上的 4 位数字配对码"; return
        }
        let socket = NWConnection(to:endpoint,using:.tcp)
        let pipe = Channel(socket)
        channel = pipe
        busy = true
        progress = nil
        status = "正在连接电视…"
        Task {
            defer { pipe.close(); if channel === pipe { busy = false; channel = nil } }
            do {
                let peer = try await pipe.handshake(Identity.load(),client:true)
                if let known, peer != known { throw PairError("设备身份已变更，请核实电视后重新配对") }
                if !manual && !name.contains(Identity.tag(peer)) { throw PairError("设备标识不匹配") }
                try await pipe.write(Data((known == nil ? pin : "resume").utf8))
                let reply = try await pipe.read()
                guard reply == Data("paired".utf8) else {
                    if known != nil { trusted.removeValue(forKey:name); UserDefaults.standard.set(trusted,forKey:"pairedReaders") }
                    throw PairError("配对失败，请查看电视上最新的 4 位配对码后重试")
                }
                guard channel === pipe else { return }
                remember(peer,as:name)
                code = ""
                var sent = 0
                for (position,folder) in batch.enumerated() {
                    guard channel === pipe else { return }
                    let progress = "\(position+1)/\(batch.count) · " + bookTitle(folder)
                    self.progress = Double(position) / Double(batch.count)
                    status = "正在比对 " + progress
                    let book = try await Task.detached {
                        try OutgoingBook(folder:folder,sync:sync,remaining:batch.count-position-1)
                    }.value
                    try await pipe.write(JSONEncoder().encode(book.manifest))
                    let requested = try JSONDecoder().decode([Int].self,from:await pipe.read(150000))
                    guard requested.count <= book.sources.count, requested.allSatisfy(book.sources.indices.contains) else { throw CocoaError(.fileReadCorruptFile) }
                    for (i,index) in requested.enumerated() {
                        guard channel === pipe else { return }
                        status = "\(progress) · 文件 \(i+1)/\(requested.count)"
                        let data = try await Task.detached { try Data(contentsOf:book.sources[index]) }.value
                        guard data.count <= maxPage else { throw CocoaError(.fileReadTooLarge) }
                        try await pipe.write(data)
                        sent += 1
                        self.progress = (Double(position) + Double(i+1)/Double(requested.count)) / Double(batch.count)
                    }
                    guard try await pipe.read() == Data("ok".utf8) else { throw CocoaError(.fileReadCorruptFile) }
                }
                completed = true
                status = sync ? "\(batch.count) 部 · 传输 \(sent) 个文件" : "电视已接收 · " + bookTitle(batch[0])
            } catch {
                if channel === pipe { status = "发送失败 · " + error.localizedDescription }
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
            let prefix = address == "127.0.0.1" ? "TV Simulator" : "Apple TV"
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
            defer { pipe.close(); if channel === pipe { busy = false; channel = nil } }
            do {
                let peer = try await pipe.handshake(Identity.load(),client:false)
                let proof = try await pipe.read(16)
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
                var count = 0
                while channel === pipe {
                    let manifest = try JSONDecoder().decode(Manifest.self,from:await pipe.read(8_000_000))
                    guard manifest.valid else { throw CocoaError(.fileReadCorruptFile) }
                    let destination = try await accept(manifest,pipe:pipe)
                    count += 1
                    try await pipe.write(Data("ok".utf8))
                    if manifest.remaining == 0 {
                        status = manifest.identity == nil ? "已接收 " + bookTitle(destination) : "已同步 \(count) 部漫画"
                        if channel === pipe { received = destination }
                        break
                    }
                }
            } catch {
                if channel === pipe { status = "接收失败 · " + error.localizedDescription }
            }
        }
    }

    private func accept(_ manifest: Manifest, pipe: Channel) async throws -> URL {
        let temp = try stage()
        defer { try? fm.removeItem(at:temp) }
        if let chapters = manifest.chapters {
            try markSeries(temp)
            for name in chapters {
                try fm.createDirectory(at:temp.appendingPathComponent(name),withIntermediateDirectories:false)
            }
        }
        var existing: URL?
        var old = [String:String]()
        if let id = manifest.identity {
            for folder in folders(library) {
                guard let bytes = try? Data(contentsOf:folder.appendingPathComponent(syncMarker)),
                      let saved = try? JSONDecoder().decode(Manifest.self,from:bytes),
                      saved.valid, saved.identity == id else { continue }
                existing = folder
                old = Dictionary(uniqueKeysWithValues:zip(saved.files,saved.stamps))
                break
            }
        }
        status = "正在比对 " + manifest.name
        let previous = existing
        let stamps = old
        let requested = try await Task.detached {
            var missing = [Int]()
            for (i,path) in manifest.files.enumerated() {
                if let previous, stamps[path] == manifest.stamps[i],
                   fm.fileExists(atPath:previous.appendingPathComponent(path).path) {
                    try fm.copyItem(at:previous.appendingPathComponent(path),to:temp.appendingPathComponent(path))
                } else { missing.append(i) }
            }
            return missing
        }.value
        try await pipe.write(JSONEncoder().encode(requested))
        for (i,index) in requested.enumerated() {
            guard channel === pipe else { throw CancellationError() }
            status = "正在接收 \(manifest.name) · \(i+1)/\(requested.count)"
            let data = try await pipe.read(maxPage)
            let file = temp.appendingPathComponent(manifest.files[index])
            try await Task.detached { try data.write(to:file,options:.withoutOverwriting) }.value
        }
        let pages = try await Task.detached { try contents(temp) }.value
        let expected = manifest.files.filter { !$0.hasSuffix("/.cover") && !$0.hasSuffix("/.manga-info.json") && !$0.hasPrefix(".") }
        guard channel === pipe, pages.count == expected.count else { throw CocoaError(.fileReadCorruptFile) }
        if manifest.identity != nil {
            try JSONEncoder().encode(manifest).write(to:temp.appendingPathComponent(syncMarker))
        }
        if let existing {
            _ = try fm.replaceItemAt(existing,withItemAt:temp,options:.usingNewMetadataOnly)
            return existing
        }
        return try finish(temp,manifest.name)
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
