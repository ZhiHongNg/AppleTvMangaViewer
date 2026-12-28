import SwiftUI
import Vision

enum Profiles {
    static var active:String {
        #if os(tvOS)
        UserDefaults.standard.string(forKey:"reader.profile") ?? ""
        #else
        ""
        #endif
    }
    static var primary:Bool { active.isEmpty }
    static func key(_ name:String,profile:String = active) -> String { profile.isEmpty ? name : "profile."+profile+"."+name }
}

struct ReadingYear:Codable {
    var days = Set<Int>()
    var pages = Set<String>()
    var chapters = Set<String>()
    var titles = [String:String]()
    var seconds = 0
    var months = Array(repeating:0,count:12)
    mutating func visit(_ chapter:String,title:String,book:String,indices:some Sequence<Int>,date:Date = Date(),elapsed:Int = 0) {
        let calendar = Calendar.current
        days.insert(calendar.ordinality(of:.day,in:.year,for:date) ?? 1)
        chapters.insert(chapter)
        titles[book] = title
        seconds += elapsed
        for index in indices where pages.insert(chapter+"/\(index)").inserted {
            months[calendar.component(.month,from:date)-1] += 1
        }
    }
    static func file(_ year:Int) -> URL {
        URL.cachesDirectory.appendingPathComponent(Profiles.key("reading-year-\(year).json"))
    }
    static func load(_ year:Int) -> Self {
        (try? JSONDecoder().decode(Self.self,from:Data(contentsOf:file(year)))) ?? Self()
    }
}

@MainActor final class ReadingMeter {
    private var year = Calendar.current.component(.year,from:Date())
    private lazy var record = ReadingYear.load(year)
    private var output:URL
    private var last:Date?
    private var fraction:TimeInterval = 0
    init() {
        output = ReadingYear.file(year)
    }
    func visit(_ folder:URL,_ indices:[Int],running:Bool) {
        let now = Date(),current = Calendar.current.component(.year,from:Date())
        if year != current {
            year = current
            record = ReadingYear.load(year)
            output = ReadingYear.file(year)
        }
        let parent = folder.deletingLastPathComponent()
        let root = isSeries(parent) ? parent : folder
        let key = root.lastPathComponent
        fraction += last.map{min(15,max(0,now.timeIntervalSince($0)))} ?? 0
        let seconds = Int(fraction)
        fraction -= Double(seconds)
        last = running ? now : nil
        record.visit(key+"/"+folder.lastPathComponent,title:record.titles[key] ?? bookTitle(root),book:key,indices:indices,date:now,elapsed:seconds)
        if let data = try? JSONEncoder().encode(record) { try? data.write(to:output,options:.atomic) }
    }
}

// Find long light or dark separators and recursively subdivide only regions containing ink.
enum PanelFinder {
    static func regions(_ image:CGImage,rtl:Bool) -> [CGRect] {
        let w = 420,h = max(100,min(1000,w*image.height/max(1,image.width)))
        var pixels = [UInt8](repeating:255,count:w*h)
        pixels.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(data:buffer.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)
            ctx?.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        }
        func split(_ x:Range<Int>,_ y:Range<Int>,_ depth:Int) -> [CGRect] {
            func gutter(_ axis:Range<Int>,_ cross:Range<Int>,_ rows:Bool) -> Int? {
                let minimum = max(rows ? h/9 : w/5,axis.count/5)
                guard depth<4,axis.count>minimum*2 else { return nil }
                var start:Int?,best:Int?,score = 0
                for i in axis {
                    var white = 0,black = 0
                    for j in cross {
                        let p = pixels[rows ? i*w+j : j*w+i]
                        if p>240 { white += 1 }
                        if p<18 { black += 1 }
                    }
                    if max(white,black)*100 >= cross.count*97 {
                        if start == nil { start = i }
                    } else if let a = start {
                        let width = i-a
                        if a-axis.lowerBound>=minimum,axis.upperBound-i>=minimum,width>=3,width>score {
                            best = (a+i)/2
                            score = width
                        }
                        start = nil
                    }
                }
                return best
            }
            if let row = gutter(y,x,true) {
                return split(x,y.lowerBound..<row,depth+1)+split(x,row..<y.upperBound,depth+1)
            }
            if let column = gutter(x,y,false) {
                let left = split(x.lowerBound..<column,y,depth+1),right = split(column..<x.upperBound,y,depth+1)
                return rtl ? right+left : left+right
            }
            return [CGRect(x:CGFloat(x.lowerBound)/CGFloat(w),y:CGFloat(y.lowerBound)/CGFloat(h),
                           width:CGFloat(x.count)/CGFloat(w),height:CGFloat(y.count)/CGFloat(h))]
        }
        return split(0..<w,0..<h,0)
    }
}

enum SpeechIndex {
    static func recognize(_ page:Page) throws -> String {
        guard let cg = page.decode(limit:2000) else { throw CocoaError(.fileReadCorruptFile) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        let available = try request.supportedRecognitionLanguages()
        request.recognitionLanguages = ["zh-Hans","zh-Hant","ja-JP","en-US"].filter(available.contains)
        try VNImageRequestHandler(cgImage:cg).perform([request])
        return (request.results ?? []).compactMap{$0.topCandidates(1).first?.string}.joined(separator:" ")
    }
    static func text(_ page:Page) throws -> String {
        let file = ReaderCache.file(page.id,".ocr")
        guard let stamp = ReaderCache.stamp(page.id) else { throw CocoaError(.fileReadNoSuchFile) }
        if let saved = try? String(contentsOf:file,encoding:.utf8),saved.hasPrefix(stamp+"\n") {
            return String(saved.dropFirst(stamp.count+1))
        }
        let text = try recognize(page)
        ReaderCache.store(Data((stamp+"\n"+text).utf8),at:file)
        return text
    }
}

#if os(tvOS)
struct SavedScene: Codable,Identifiable {
    let mark:PageMark
    let rect:CGRect
    let title:String
    let label:String
    var id:String { mark.id+"#"+String(describing:rect) }
    static func list(_ data:Data) -> [Self] { (try? JSONDecoder().decode([Self].self,from:data)) ?? [] }
    func toggle(_ data:Data) -> Data {
        var list = Self.list(data)
        if list.contains(where:{$0.id == id}) { list.removeAll{$0.id == id} }
        else { list.insert(self,at:0) }
        return (try? JSONEncoder().encode(list)) ?? data
    }
}

struct ExtrasHub:View {
    let items:[GalleryEntry]
    let open:(URL,PageMark?)->Void
    @AppStorage("reader.profile") private var profile = ""
    @AppStorage("reader.names") private var names = Data()
    @AppStorage(Profiles.key("scenes")) private var scenes = Data()
    @State private var section = "年度报告"
    @State private var name = ""
    @State private var year = Calendar.current.component(.year,from:Date())
    private var users:[String:String] { (try? JSONDecoder().decode([String:String].self,from:names)) ?? [:] }
    private var profiles:some View {
        VStack(alignment:.leading,spacing:22) {
            Text("阅读档案").font(.title.bold())
            Text("各档案独立保存进度、收藏、书签、排版和统计。仅主档案与 Mac 同步。").font(.callout).foregroundStyle(.secondary)
            HStack(spacing:30) {
                TextField("新档案名称",text:$name)
                Button("创建并切换") {
                    var entries = users
                    let id = UUID().uuidString
                    entries[id] = name.trimmingCharacters(in:.whitespacesAndNewlines)
                    if let bytes = try? JSONEncoder().encode(entries) { names = bytes;profile = id }
                }.disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || name.count>32)
            }
            ForEach([""]+users.keys.sorted(),id:\.self) { id in
                Button { profile = id } label: {
                    Label(users[id] ?? "主档案",systemImage:profile == id ? "checkmark.circle.fill" : "person.circle")
                }
            }
        }
    }
    private var stats:some View {
        let record = ReadingYear.load(year)
        let peak = max(1,record.months.max() ?? 1)
        return VStack(alignment:.leading,spacing:26) {
            HStack {
                Text("\(String(year)) 阅读报告").font(.title.bold())
                Spacer()
                Button("上一年") { year -= 1 }
                Button("下一年") { year += 1 }.disabled(year>=Calendar.current.component(.year,from:Date()))
            }
            HStack(spacing:24) {
                metric("阅读天数","\(record.days.count)")
                metric("作品","\(record.titles.count)")
                metric("章节","\(record.chapters.count)")
                metric("不同页面","\(record.pages.count)")
                metric("前台时长","\(record.seconds/60)分\(record.seconds%60)秒")
            }
            Text("每月首次浏览的页面").font(.headline)
            HStack(alignment:.bottom,spacing:20) {
                ForEach(0..<12,id:\.self) { i in
                    let count = record.months[i]
                    VStack {
                        Text("\(count)").font(.caption)
                        RoundedRectangle(cornerRadius:7).fill(count>0 ? Color.orange : .white.opacity(0.2))
                            .frame(height:max(4,155*CGFloat(count)/CGFloat(peak)))
                        Text("\(i+1)月").font(.caption)
                    }.frame(maxWidth:.infinity)
                }
            }
            Text("从启用本版本起按档案记录。重复浏览同一页只计一次。").font(.caption).foregroundStyle(.secondary)
        }
    }
    private func metric(_ title:String,_ value:String) -> some View {
        VStack(alignment:.leading,spacing:14) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.bold()).minimumScaleFactor(0.65).lineLimit(1)
        }.padding(26).frame(maxWidth:.infinity,alignment:.leading).background(.white.opacity(0.1),in:RoundedRectangle(cornerRadius:18))
    }
    @ViewBuilder private var highlights:some View {
        let list = SavedScene.list(scenes)
        Text("名场面 · \(list.count)").font(.title2.bold())
        if list.isEmpty { Text("阅读时打开分页器，选择「更多」收藏当前页或分镜。") }
        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:36),count:4),spacing:34) {
            ForEach(list) { scene in
                let folder = items.first{$0.key == scene.mark.root}?.trail.chapters.first(where:scene.mark.matches)
                Button {
                    if let folder { open(folder,scene.mark) }
                } label: {
                    VStack(alignment:.leading) {
                        ScenePreview(folder:folder,scene:scene).frame(height:310)
                        Text(scene.title).lineLimit(1)
                        Text(scene.label).font(.caption).foregroundStyle(.secondary)
                    }.padding(16).background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:16))
                }.buttonStyle(LibraryButtonStyle(compact:false)).contextMenu {
                    Button("移除名场面") { scenes = scene.toggle(scenes) }
                }
            }
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:34) {
            HStack(spacing:32) {
                ForEach(["年度报告","阅读档案","名场面","文字搜索","手机遥控"],id:\.self) { tab in
                    Button { section = tab } label: { Text((section == tab ? "✓  " : "")+tab) }
                }
                Spacer()
                Label(users[profile] ?? "主档案",systemImage:"person.circle").lineLimit(1).font(.callout)
            }.font(.callout).focusSection()
            switch section {
            case "阅读档案": profiles
            case "手机遥控": PairPad()
            case "名场面": highlights
            case "文字搜索": TextLookup(items:items,open:open)
            default: stats
            }
        }
    }
}

private struct ScenePreview:View {
    let folder:URL?
    let scene:SavedScene
    @State private var image:CGImage?
    var body:some View {
        Group {
            if let image { Image(decorative:image,scale:1).resizable().scaledToFit() }
            else { Text("未找到本机原图") }
        }.task {
            guard let folder else { return }
            let target = scene
            image = await Task.detached {
                guard let pages = try? Page.chapter(folder),pages.indices.contains(target.mark.page) else { return nil as CGImage? }
                var page = pages[target.mark.page]
                page.crop = target.rect
                return page.decode(limit:1000)
            }.value
        }
    }
}
#endif

#if !CHECKS
struct TextLookup:View {
    let items:[GalleryEntry]
    let open:(URL,PageMark?)->Void
    @State private var query = ""
    @State private var scope:URL?
    @State private var running = false
    @State private var completed = 0
    @State private var failures = 0
    @State private var matches = [Hit]()
    private struct Hit:Identifiable {
        let folder:URL
        let mark:PageMark
        let title:String
        let text:String
        var id:String { mark.id }
    }
    private func search() async {
        guard running else { return }
        matches.removeAll()
        completed = 0
        failures = 0
        let needle = query.trimmingCharacters(in:.whitespacesAndNewlines)
        let selected = scope
        for book in items where selected == nil || selected == book.id {
            for folder in book.trail.chapters {
                if Task.isCancelled { return }
                let pages = await Task.detached { (try? Page.chapter(folder)) ?? [] }.value
                for (index,page) in pages.enumerated() {
                    if Task.isCancelled { return }
                    let recognized = await Task.detached(priority:.utility) { try? SpeechIndex.text(page) }.value
                    if Task.isCancelled { return }
                    completed += 1
                    guard let recognized else { failures += 1;continue }
                    if recognized.localizedStandardContains(needle) {
                        let title = book.info.title+" · "+(book.labels[folder] ?? "")+" · 第\(index+1)页"
                        matches.append(Hit(folder:folder,mark:PageMark(folder:folder,page:index,fraction:0),title:title,text:recognized))
                    }
                }
            }
        }
        running = false
    }
    var body:some View {
        VStack(alignment:.leading,spacing:20) {
            Text("漫画文字搜索").font(.title2.bold())
            HStack(spacing:24) {
                TextField("输入对白或画面文字",text:$query).disabled(running)
                Menu(items.first{$0.id == scope}?.info.title ?? "全部本机作品") {
                    Button("全部本机作品") { scope = nil }
                    ForEach(items) { item in Button(item.info.title) { scope = item.id } }
                }.disabled(running)
                Button(running ? "停止" : "搜索") { running.toggle() }.disabled(!running && query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
            Text("已扫描 \(completed) 页 · 命中 \(matches.count) 页 · 失败 \(failures) 页").foregroundStyle(.orange)
            Text("首次扫描在本机逐页识别，后续复用缓存。竖排或手写对白可能漏识别。").font(.caption).foregroundStyle(.secondary)
            LazyVStack(alignment:.leading,spacing:18) {
                ForEach(matches) { hit in
                    Button { open(hit.folder,hit.mark) } label: {
                        VStack(alignment:.leading,spacing:8) {
                            Text(hit.title).bold().lineLimit(1)
                            Text(hit.text).lineLimit(2).font(.caption)
                        }.frame(maxWidth:.infinity,alignment:.leading).padding()
                    }
                }
            }
        }.task(id:running) { await search() }
    }
}
#endif

#if os(tvOS)
struct DetailReader:View {
    let folder:URL
    let pages:[Page]
    let numbers:[Int]
    @Binding var index:Int
    private var sourceIndex:Int { numbers.indices.contains(index) ? numbers[index] : index }
    let rtl:Bool
    let paired:URL?
    let panels:Bool
    let close:()->Void
    @AppStorage(Profiles.key("scenes")) private var scenes = Data()
    @State private var rects = [CGRect]()
    @State private var position = 0
    @State private var alternate = [Page]()
    @State private var second = true
    @State private var offset = 0
    @State private var reverse = false
    @State private var ready = false
    private var rect:CGRect { rects.indices.contains(position) ? rects[position] : CGRect(x:0,y:0,width:1,height:1) }
    private var scene:SavedScene {
        SavedScene(mark:PageMark(folder:folder,page:sourceIndex,fraction:0),rect:rect,title:bookTitle(isSeries(folder.deletingLastPathComponent()) ? folder.deletingLastPathComponent() : folder),label:bookTitle(folder)+" · 第\(sourceIndex+1)页 · 第\(position+1)格")
    }
    private func move(_ delta:Int) {
        if panels && rects.indices.contains(position+delta) { position += delta }
        else if pages.indices.contains(index+delta) { reverse = delta<0;ready = false;index += delta }
    }
    private var displayed:Page? {
        if !panels && second { return alternate.indices.contains(sourceIndex+offset) ? alternate[sourceIndex+offset] : nil }
        guard pages.indices.contains(index) else { return nil }
        let image = pages[index]
        if panels {
            return Page(id:image.id,ratio:image.ratio*rect.width/rect.height,crop:rect,remote:image.remote)
        }
        return image
    }
    var body:some View {
        VStack(spacing:20) {
            if !ready { ProgressView().frame(maxWidth:.infinity,maxHeight:.infinity) }
            else if let page = displayed { Picture(page:page,width:1700).id("\(page.id)-\(position)").frame(maxWidth:.infinity,maxHeight:.infinity) }
            else { Text("对应页不存在，请调整页差或切回原版").frame(maxWidth:.infinity,maxHeight:.infinity) }
            HStack(spacing:30) {
                Text("第\(sourceIndex+1)页").monospacedDigit()
                if panels {
                    Text(rects.count>1 ? "分镜 \(position+1) / \(rects.count)" : "整页").foregroundStyle(.orange)
                    if folder.path.hasPrefix(library.path+"/") {
                        Button(SavedScene.list(scenes).contains(where:{$0.id == scene.id}) ? "取消收藏" : "收藏此格") { scenes = scene.toggle(scenes) }
                    }
                } else {
                    Text(second ? "版本 B · 第\(sourceIndex+offset+1)页" : "原版 A").foregroundStyle(.orange)
                    Button("切换版本") { second.toggle() }
                    Button("页差 −") { offset -= 1;second = true }
                    Button("页差 +") { offset += 1;second = true }
                }
                Button("上一个") { move(-1) }
                Button("下一个") { move(1) }
                Button("返回",action:close)
            }.font(.callout).disabled(!ready)
        }.padding(24).background(.black)
        .task(id:index) {
            guard pages.indices.contains(index) else { return }
            let page = pages[index]
            if panels {
                try? await page.fetch()
                let direction = rtl
                let result = await Task.detached { page.decode(limit:1100).map{PanelFinder.regions($0,rtl:direction)} ?? [] }.value
                guard !Task.isCancelled else { return }
                rects = result
                position = reverse ? max(0,result.count-1) : 0
            } else if let paired,alternate.isEmpty {
                alternate = await Task.detached { (try? Page.chapter(paired)) ?? [] }.value
            }
            ready = true
        }
        .onReceive(NotificationCenter.default.publisher(for:.mangaPad)) { notification in
            guard ready,let text = notification.object as? String,let command = PadCommand(rawValue:text) else { return }
            switch command {
            case .previous: move(-1)
            case .next: move(1)
            case .language: if !panels { second.toggle() }
            case .scene: if panels && folder.path.hasPrefix(library.path+"/") { scenes = scene.toggle(scenes) }
            case .back,.panel: close()
            default:break
            }
        }
    }
}
#endif

#if os(macOS) && !CHECKS
struct MacLookup:View {
    let roots:[URL]
    let open:(URL,PageMark?)->Void
    @State private var entries = [GalleryEntry]()
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        VStack {
            HStack { Spacer();Button("关闭") { dismiss() } }
            ScrollView { TextLookup(items:entries,open:open) }
        }.padding(26).frame(width:800,height:560).background(Color(white:0.12))
        .task { let inputs = roots; entries = await Task.detached { inputs.map(GalleryEntry.init) }.value }
    }
}
#endif
