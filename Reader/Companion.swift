import SwiftUI
import Network
import CryptoKit

enum PadCommand:String,CaseIterable {
    case previous = "上一页", next = "下一页", play = "自动阅读", menu = "分页器"
    case zoom = "放大还原", panel = "分镜", scene = "收藏名场面", language = "切换版本", back = "返回"
    var icon:String {
        switch self {
        case .previous: return "chevron.backward"
        case .next: return "chevron.forward"
        case .play: return "playpause.fill"
        case .menu: return "rectangle.split.3x1"
        case .zoom: return "plus.magnifyingglass"
        case .panel: return "square.grid.2x2"
        case .scene: return "star.fill"
        case .language: return "character.book.closed"
        case .back: return "arrow.uturn.backward"
        }
    }
}
extension Notification.Name {
    static let mangaPad = Notification.Name("MangaReader.pad")
}

#if os(tvOS)
@MainActor final class PadReceiver:ObservableObject {
    static let shared = PadReceiver()
    @Published var pin = ""
    @Published var status = "仅在阅读时响应指令"
    @Published var connected = false
    private var listener:NWListener?
    private var channel:Channel?
    private var failures = 0
    var enabled:Bool { listener != nil }
    func stop() {
        listener?.cancel()
        listener = nil
        channel?.close()
        channel = nil
        pin = ""
        connected = false
        status = "遥控已关闭"
    }
    func start() {
        stop()
        do {
            let server = try NWListener(using:.tcp,on:49878)
            let tag = Identity.tag(try Identity.load().publicKey.rawRepresentation)
            server.service = NWListener.Service(name:"MangaDex TV · "+tag,type:"_mangapad._tcp")
            listener = server
            pin = String(Int.random(in:100000...999999))
            failures = 0
            status = "在 iPhone 遥控器输入此码"
            server.stateUpdateHandler = { [weak self,weak server] state in
                if case .failed(let error) = state {
                    Task { @MainActor in
                        guard let self,self.listener === server else { return }
                        self.stop()
                        self.status = error.localizedDescription
                    }
                }
            }
            server.newConnectionHandler = { [weak self,weak server] socket in
                Task { @MainActor in
                    guard let self,let server,self.listener === server,self.channel == nil else { socket.cancel();return }
                    await self.listen(socket)
                }
            }
            server.start(queue:.main)
        } catch { status = error.localizedDescription }
    }
    private func listen(_ socket:NWConnection) async {
        let pipe = Channel(socket)
        channel = pipe
        defer {
            pipe.close()
            if channel === pipe {
                channel = nil
                if connected { stop() }
            }
        }
        do {
            _ = try await pipe.handshake(Identity.load(),client:false)
            let proof = try await pipe.read(16,timeout:15)
            guard channel === pipe else { return }
            guard !pin.isEmpty,proof == Data(pin.utf8) else {
                failures += 1
                if failures >= 3 { stop();status = "配对失败三次，请重新开启" }
                return
            }
            connected = true
            pin = ""
            status = "已连接 · 打开漫画即可遥控"
            try await pipe.write(Data("ready".utf8))
            while channel === pipe {
                let data = try await pipe.read(96,timeout:1800)
                guard channel === pipe,let command = PadCommand(rawValue:String(decoding:data,as:UTF8.self)) else { return }
                NotificationCenter.default.post(name:.mangaPad,object:command.rawValue)
                try await pipe.write(data)
            }
        } catch { if channel === pipe { status = "连接中断" } }
    }
}
struct PairPad:View {
    @ObservedObject var receiver = PadReceiver.shared
    var body:some View {
        VStack(alignment:.leading,spacing:22) {
            Label("iPhone 遥控器",systemImage:"iphone").font(.title.bold())
            Text("在同一局域网内打开手机图库的遥控器，选择这台 Apple TV。").foregroundStyle(.secondary)
            if !receiver.pin.isEmpty {
                Text(receiver.pin).font(.system(size:78,weight:.bold,design:.monospaced)).tracking(14).foregroundStyle(.orange)
            }
            Text(receiver.status)
            Button(receiver.enabled ? "关闭遥控" : "开启配对") {
                if receiver.enabled { receiver.stop() } else { receiver.start() }
            }
        }.padding(40).frame(maxWidth:.infinity,alignment:.leading).background(.white.opacity(0.08),in:RoundedRectangle(cornerRadius:28))
    }
}
#else
@MainActor final class PadClient:ObservableObject {
    @Published var targets = [String]()
    @Published var target = ""
    @Published var pin = ""
    @Published var message = "请先在电视的「更多」中开启配对"
    @Published var connected = false
    @Published var busy = false
    private var endpoints = [String:NWEndpoint]()
    private var browser:NWBrowser?
    private var pipe:Channel?
    func scan() {
        browser?.cancel()
        let scan = NWBrowser(for:.bonjour(type:"_mangapad._tcp",domain:nil),using:.tcp)
        browser = scan
        scan.browseResultsChangedHandler = { [weak self] results,_ in
            Task { @MainActor in
                guard let self else { return }
                self.endpoints.removeAll()
                for result in results {
                    if case let .service(name,_,_,_) = result.endpoint { self.endpoints[name] = result.endpoint }
                }
                self.targets = self.endpoints.keys.sorted()
                if self.target.isEmpty { self.target = self.targets.first ?? "" }
            }
        }
        scan.start(queue:.main)
    }
    func disconnect() {
        pipe?.close()
        pipe = nil
        busy = false
        connected = false
        pin = ""
        message = "连接已关闭"
    }
    func stop() { disconnect(); browser?.cancel() }
    func connect() {
        guard let endpoint = endpoints[target] ?? IPv4Address(target).map({NWEndpoint.hostPort(host:.ipv4($0),port:49878)}),
              pin.count == 6,!busy else { message = "选择电视或输入 IP 和六位码"; return }
        busy = true
        let channel = Channel(NWConnection(to:endpoint,using:.tcp))
        pipe = channel
        Task {
            defer { if pipe === channel { busy = false } }
            do {
                let peer = try await channel.handshake(Identity.load(),client:true)
                if case .service = endpoint,!target.hasSuffix(Identity.tag(peer)) { throw PairError("身份不匹配") }
                try await channel.write(Data(pin.utf8))
                guard try await channel.read(timeout:12) == Data("ready".utf8),pipe === channel else { throw PairError("配对失败") }
                connected = true
                pin = ""
                message = "已连接 · 在电视上打开漫画"
            } catch { if pipe === channel { disconnect();message = "无法连接，请核对电视和配对码" } }
        }
    }
    func send(_ command:PadCommand) {
        guard !busy,connected,let channel = pipe else { return }
        busy = true
        Task {
            defer { if pipe === channel { busy = false } }
            do {
                let data = Data(command.rawValue.utf8)
                try await channel.write(data)
                guard try await channel.read(timeout:5) == data else { throw PairError("未收到回应") }
                if pipe === channel { message = "电视已接收 · "+command.rawValue }
            } catch { if pipe === channel { disconnect() } }
        }
    }
}

struct PadView:View {
    @StateObject private var client = PadClient()
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        ScrollView {
            VStack(spacing:22) {
                HStack {
                    Label("阅读遥控器",systemImage:"appletv").font(.title2.bold())
                    Spacer()
                    Button("完成") { dismiss() }
                }
                Text(client.message).foregroundStyle(.secondary)
                if !client.connected {
                    Picker("附近的电视",selection:$client.target) {
                        Text("手动输入").tag("")
                        ForEach(client.targets,id:\.self){Text($0).tag($0)}
                    }
                    TextField("电视 IPv4 地址",text:$client.target).textFieldStyle(.roundedBorder)
                    SecureField("六位配对码",text:$client.pin).textFieldStyle(.roundedBorder)
                    Button("连接电视",action:client.connect).disabled(client.busy || client.pin.count != 6).buttonStyle(.borderedProminent)
                } else {
                    LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:12),count:3),spacing:14) {
                        ForEach(PadCommand.allCases,id:\.self) { command in
                            Button { client.send(command) } label: {
                                VStack(spacing:12) {
                                    Image(systemName:command.icon).font(.title2)
                                    Text(command.rawValue).font(.caption).lineLimit(1).minimumScaleFactor(0.7)
                                }.frame(maxWidth:.infinity,minHeight:82)
                            }.buttonStyle(.bordered).disabled(client.busy)
                        }
                    }
                    Button("断开连接",role:.destructive,action:client.disconnect)
                }
            }.padding(24)
        }.tint(.orange).onAppear { client.scan() }.onDisappear { client.stop() }
        #if os(macOS)
        .frame(width:460,height:510)
        #endif
    }
}
#endif

#if os(macOS)
enum MountedShelf {
    static let key = "mountedShelf.path"
    static var root:URL? {
        guard let path = UserDefaults.standard.string(forKey:key),!path.isEmpty else { return nil }
        return URL(fileURLWithPath:path,isDirectory:true).resolvingSymlinksInPath()
    }
    static func identity(_ url:URL) -> UUID {
        let bytes = Array(SHA256.hash(data:Data(("external:"+url.resolvingSymlinksInPath().path).utf8)).prefix(16))
        return UUID(uuid:bytes.withUnsafeBytes{$0.loadUnaligned(as:uuid_t.self)})
    }
    static func contains(_ url:URL) -> Bool {
        guard let root else { return false }
        return url.resolvingSymlinksInPath().path.hasPrefix(root.path+"/")
    }
    static func catalog() throws -> ([ShelfTitle],[UUID:URL]) {
        guard let root else { return ([],[:]) }
        var titles = [ShelfTitle](),paths = [UUID:URL]()
        for book in folders(root) where contains(book) {
            let dirs = folders(book)
            let chapters = try (dirs.isEmpty ? [book] : dirs).compactMap { folder -> ShelfChapter? in
                guard contains(folder),!(try Page.chapter(folder)).isEmpty else { return nil }
                let id = identity(folder)
                paths[id] = folder
                return ShelfChapter(id:id,name:folder.lastPathComponent)
            }
            if !chapters.isEmpty { titles.append(ShelfTitle(id:identity(book),name:"NAS · "+book.lastPathComponent,chapters:chapters)) }
        }
        return (titles,paths)
    }
    static func progress(_ key:UUID,_ record:ReadingProgress?) throws -> Data {
        let name = "nas.read."+key.uuidString
        let old = UserDefaults.standard.data(forKey:name).flatMap{try? JSONDecoder().decode(ReadingProgress.self,from:$0)} ?? ReadingProgress()
        let data = try JSONEncoder().encode(old.merged(with:record ?? ReadingProgress()))
        if record != nil { UserDefaults.standard.set(data,forKey:name) }
        return data
    }
}
#endif
