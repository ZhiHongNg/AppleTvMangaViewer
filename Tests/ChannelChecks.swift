// Compile alongside Pages.swift in the same file to exercise its private Channel.
private extension Channel {
    // Deliver one valid frame slowly enough to exceed the whole-frame timeout.
    func writeSlowly(_ data: Data) async throws {
        let payload = try AES.GCM.seal(data,using:sendKey!).combined!
        let header = withUnsafeBytes(of:UInt32(payload.count).bigEndian) { Data($0) }
        try await sendBytes(header)
        for start in stride(from:0,to:payload.count,by:1024) {
            try await Task.sleep(for:.milliseconds(350))
            try await sendBytes(Data(payload[start..<min(start+1024,payload.count)]))
        }
    }
}

@main
struct ChannelChecks {
    static func main() async throws {
        try checkMergeSync()
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let books = ["A","B","C"].map { root.appendingPathComponent($0) }
        for folder in books {
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            try ReadingProgress.mark(folder,completed:true)
        }
        for include in [true,false] {
            let choice = SyncSelection(excluded:[books[1]],includeReading:include)
            let selected = choice.selected(from:books)
            var batch = SyncBatch()
            for (i,folder) in selected.enumerated() {
                let book = try OutgoingBook(folder:folder,sync:true,remaining:selected.count-i-1,
                                            includeReading:choice.includeReading)
                let item = try batch.decode(JSONEncoder().encode(book.manifest))
                precondition(item.name == ["A","C"][i] && batch.complete == (i == 1))
                precondition(include ? item.reading?[""]?.completed == true : item.reading == nil)
                let plan = try IncomingBook(item,index:nil)
                precondition((plan.delta.reading != nil) == include)
            }
        }
        precondition(!fm.fileExists(atPath:books[1].appendingPathComponent(".sync-id").path))
        print("Selective sync and optional progress passed")
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using:parameters,on:.any)
        defer { listener.cancel() }
        let (connections,accept) = AsyncStream.makeStream(of:NWConnection.self)
        listener.newConnectionHandler = { accept.yield($0) }
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { result in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    result.resume(returning:listener.port!)
                case .failed(let error): result.resume(throwing:error)
                default: break
                }
            }
            listener.start(queue:DispatchQueue(label:"channel.test"))
        }
        let sender = Channel(NWConnection(host:"127.0.0.1",port:port,using:.tcp))
        var iterator = connections.makeAsyncIterator()
        let receiver = Channel(await iterator.next()!)
        accept.finish()
        defer { sender.close(); receiver.close() }
        async let a = sender.handshake(Identity.Key(),client:true)
        async let b = receiver.handshake(Identity.Key(),client:false)
        _ = try await (a,b)
        let data = Data(repeating:17,count:4*1024*1024+19)
        async let sent: Void = sender.write(data)
        let received = try await receiver.read(data.count,timeout:1)
        try await sent
        precondition(received == data)
        let slow = Data(repeating:42,count:8192)
        async let sending: Void = sender.writeSlowly(slow)
        let result = try await receiver.read(slow.count,timeout:1)
        try await sending
        precondition(result == slow)
        print("Slow continuous transfer passed")
        // Local work after a successful read must not expire the connection.
        try await Task.sleep(for:.seconds(2))
        try await receiver.write(Data("ok".utf8))
        let reply = try await sender.read()
        precondition(reply == Data("ok".utf8))
        do {
            _ = try await receiver.read(timeout:0.5)
            fatalError("stalled peer was not disconnected")
        } catch {
            precondition(receiver.failure(error).contains("超时"))
        }
        print("Large frame, idle between operations and stalled peer passed")
    }
}

private func checkMergeSync() throws {
    let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true).resolvingSymlinksInPath()
    let suite = UUID().uuidString
    let d = UserDefaults(suiteName:suite)!
    defer { try? fm.removeItem(at:work); d.removePersistentDomain(forName:suite) }
    let roots = ["Mac","Phone","TV"].map { work.appendingPathComponent($0,isDirectory:true) }
    let ids = [UUID(),UUID()]
    for (device,base) in roots.enumerated() {
        for (i,id) in ids.enumerated() {
            let folder = base.appendingPathComponent("笑魇 第0\(i+1)话",isDirectory:true)
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            let bytes = Data([UInt8(i)])
            try bytes.write(to:folder.appendingPathComponent("1.png"))
            let m = Manifest(name:folder.lastPathComponent,files:["1.png"],chapters:nil,identity:id,
                             stamps:[digest(bytes)],remaining:0,chapterIDs:[:])
            if device == 0 {
                try Data(id.uuidString.utf8).write(to:folder.appendingPathComponent(".sync-id"))
            } else {
                try JSONEncoder().encode(m).write(to:folder.appendingPathComponent(syncMarker))
            }
        }
    }
    let phone = folders(roots[1])
    let phoneSeries = try MergePlan(seed:phone[0],libraryItems:phone).apply(in:roots[1],defaults:d)
    let index = try SyncLibraryIndex(base:roots[1])
    let mac = folders(roots[0])
    let entries = try mac.map { folder -> (URL,ChapterPlacement) in
        let id = MergePlan.identity(folder)!
        let m = try index.lookup(id)!.manifest
        let plan = try IncomingBook(m,index:index)
        precondition(!plan.delta.fresh && plan.network.isEmpty)
        return (folder,plan.response.placement!)
    }
    let partial = try ChapterPlacement.plans([entries[0]],selected:[mac[0]])
    precondition(partial.isEmpty)
    let reverse = try ChapterPlacement.plans(entries,selected:mac)
    let macSeries = try reverse[0].apply(in:roots[0],defaults:d)
    let seriesID = MergePlan.identity(macSeries)!
    precondition(MergePlan.identity(phoneSeries) == seriesID)
    let manifest = Manifest(name:"笑魇",files:["1/1.png","2/1.png"],chapters:["1","2"],identity:seriesID,
                            stamps:[digest(Data([0])),digest(Data([1]))],remaining:0,chapterIDs:["1":ids[0],"2":ids[1]])
    let tv = roots[2]
    let forward = try IncomingBook(manifest,index:SyncLibraryIndex(base:tv))
    precondition(forward.network.isEmpty && forward.delta.adopted == 2 && folders(tv).count == 2)
    let temp = work.appendingPathComponent("temp")
    try fm.createDirectory(at:temp,withIntermediateDirectories:false)
    let result = try forward.install(temp,base:tv,defaults:d)
    precondition(folders(tv).count == 1 && folders(result).count == 2)
    let again = try IncomingBook(manifest,index:SyncLibraryIndex(base:tv))
    precondition(!again.delta.changed && again.network.isEmpty)
    print("Phone → Mac → TV grouping, partial selection and repeat sync passed")
}
