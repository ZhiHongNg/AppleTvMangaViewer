import Foundation

func checkBatch() throws {
    func encoded(_ remaining: Int, id: UUID = UUID()) throws -> Data {
        try JSONEncoder().encode(Manifest(name: "漫画", files: [], chapters: nil,
            identity: id, stamps: [], remaining: remaining, chapterIDs: [:]))
    }
    var batch = SyncBatch()
    let first = UUID()
    _ = try batch.decode(encoded(1, id: first))
    precondition(!batch.complete)
    for data in try [encoded(Int.max), encoded(-1), encoded(2), encoded(0, id: first)] {
        precondition((try? batch.decode(data)) == nil)
    }
    _ = try batch.decode(encoded(0))
    precondition(batch.complete)
}

func checkPaths() {
    for name in ["", ".", "..", ".hidden", "a/b", "a/\u{301}b", "a\0b", String(repeating: "字", count: 86)] {
        precondition(!validName(name))
    }
    func valid(_ paths: [String]) -> Bool {
        Manifest(name: "漫画", files: paths, chapters: ["第一话"], identity: nil,
            stamps: paths.map { _ in "hash" }, remaining: 0).valid
    }
    precondition(valid([".cover", "第一话/1.jpg", "第一话/.manga-info.json"]))
    precondition(!valid(["第一话/1.jpg", "第一话/1.JPG"]))
    precondition(!valid(["第二话/1.jpg"]))
    precondition(!valid(["第一话/../1.jpg"]))
    precondition(!valid(["第一话/.reading.json"]))
}

func checkLibrary() throws {
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    for name in ["10", "2", "3"] {
        try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
    }
    defaults.set(["3", "3", "missing"], forKey: root.path)
    precondition(orderedFolders(root, defaults: defaults).map(\.lastPathComponent) == ["3", "2", "10"])

    let books = orderedFolders(root, defaults:defaults)
    var selection = SyncSelection()
    precondition(selection.includeReading && selection.selected(from:books) == books)
    selection.excluded.insert(books[1])
    let subset = selection.selected(from:books)
    precondition(subset == [books[0],books[2]])
    selection.excluded.formUnion(books)
    precondition(selection.selected(from:books).isEmpty)
    selection.excluded.subtract(subset)
    precondition(selection.selected(from:books) == subset)

    let now = Date()
    try ReadingProgress(page: 7, fraction: 0.4, readAt: now).save(root)
    try ReadingProgress(page: 1, readAt: now.addingTimeInterval(-10), completed: true, markedAt: now).save(root)
    let saved = ReadingProgress.load(root)
    precondition(saved?.page == 7 && saved?.fraction == 0.4 && saved?.completed == true)

    let large = root.appendingPathComponent("large")
    try Data().write(to: large)
    let handle = try FileHandle(forWritingTo: large)
    try handle.truncate(atOffset: UInt64(maxPage + 1))
    try handle.close()
    do {
        try importCover(large, for: root)
        preconditionFailure("Oversized cover accepted")
    } catch CocoaError.fileReadTooLarge {}
    precondition(!fm.fileExists(atPath: coverFile(root).path))
}

try checkBatch()
checkPaths()
try checkLibrary()
print("Sync, library, progress and cover checks passed")

import ImageIO

func checkPageCache() throws {
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    let file = folder.appendingPathComponent("1.png")
    let index = ReaderCache.file(folder,".index")
    let summary = ReaderCache.file(folder,".summary")
    let preview = ReaderCache.file(file.resolvingSymlinksInPath(),".preview")
    defer {
        for item in [folder,index,summary,preview] { try? fm.removeItem(at:item) }
    }
    func paint(_ width: Int) {
        let context = CGContext(data:nil,width:width,height:100,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        let destination = CGImageDestinationCreateWithURL(file as CFURL,"public.png" as CFString,1,nil)!
        CGImageDestinationAddImage(destination,context.makeImage()!,nil)
        precondition(CGImageDestinationFinalize(destination))
    }
    paint(50)
    let first = ReaderCache.summary(folder)
    precondition(first.count == 1 && first.first?.ratio == 0.5)
    let page = first.first!
    precondition(page.pixelLimit(width:1024,height:1024,scale:2) == 2048)
    precondition(page.pixelLimit(width:4096,scale:2) <= 4096)
    precondition(ReaderCache.thumbnail(page)?.width == 50)
    let stamp = ReaderCache.stamp(preview)
    precondition(stamp != nil && ReaderCache.thumbnail(page)?.width == 50 && stamp == ReaderCache.stamp(preview))
    precondition(page.cachedDecode(limit:200)?.width == 50)
    paint(150)
    precondition(page.cachedDecode(limit:200)?.width == 150)
    precondition(ReaderCache.summary(folder).first?.ratio == 1.5)
    precondition(ReaderCache.thumbnail(page)?.width == 150)
    for item in [preview,index,summary] { try Data("bad".utf8).write(to:item) }
    precondition(ReaderCache.summary(folder).first?.ratio == 1.5)
    precondition(ReaderCache.thumbnail(page)?.width == 150)
    try fm.copyItem(at:file,to:folder.appendingPathComponent("2.png"))
    try fm.createSymbolicLink(at:folder.appendingPathComponent("3.png"),withDestinationURL:file)
    precondition(ReaderCache.summary(folder).count == 2)
    try fm.removeItem(at:file)
    precondition(ReaderCache.summary(folder).first?.id.lastPathComponent == "2.png")
}

func checkVisibleFrames() {
    let frames = (0..<1000).map { CGRect(x:0,y:$0*100,width:100,height:100) }
    for y in stride(from:-300,through:100300,by:25) {
        let area = CGRect(x:0,y:y,width:100,height:300)
        let expected = frames.indices.filter { frames[$0].maxY > area.minY && frames[$0].minY < area.maxY }
        precondition(Array(frames.visiblePages(in:area)) == expected)
        precondition(frames.firstPage(at:area.minY) == (frames.firstIndex { $0.maxY > area.minY } ?? frames.count))
    }
    precondition([CGRect]().visiblePages(in:CGRect(x:0,y:0,width:10,height:10)).isEmpty)
}

func checkProgressQueue() throws {
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? fm.removeItem(at:folder) }
    let start = Date()
    for page in 0..<100 {
        ReadingProgress(page:page,fraction:0.3,readAt:start.addingTimeInterval(Double(page))).enqueue(folder) {
            preconditionFailure($0)
        }
    }
    try ReadingProgress(page:100,fraction:0.75,readAt:start.addingTimeInterval(100)).save(folder)
    try ReadingProgress.mark(folder,completed:true)
    let result = ReadingProgress.load(folder)
    precondition(result?.page == 100 && result?.fraction == 0.75 && result?.completed == true)
}

try checkPageCache()
checkVisibleFrames()
try checkProgressQueue()
print("Index, thumbnail, decode budget, visible bounds and queued progress checks passed")

func checkLastOffset() throws {
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? fm.removeItem(at:folder) }
    let session = ReadingSession()
    for page in [11,3,8] {
        session.progress = ReadingProgress(page:page,fraction:0.25,readAt:Date())
        session.schedule(folder) { preconditionFailure($0) }
    }
    RunLoop.main.run(until:Date().addingTimeInterval(0.35))
    let saved = ReadingProgress.load(folder)
    precondition(saved?.page == 8 && saved?.fraction == 0.25)
}
try checkLastOffset()
print("Last scroll offset persisted after rapid jumps")

func checkReadingTrail() throws {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName:suite)!
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(suite)
    defer {
        try? fm.removeItem(at:base)
        defaults.removePersistentDomain(forName:suite)
    }
    let root = base.appendingPathComponent("连载",isDirectory:true)
    let single = base.appendingPathComponent("单卷",isDirectory:true)
    let chapters = ["chapter-001","chapter-002","chapter-010"].map { root.appendingPathComponent($0,isDirectory:true) }
    let context = CGContext(data:nil,width:16,height:32,bitsPerComponent:8,bytesPerRow:0,
        space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    for chapter in chapters + [single] {
        try fm.createDirectory(at:chapter,withIntermediateDirectories:true)
        for number in 1...2 {
            let url = chapter.appendingPathComponent("\(number).png")
            let dest = CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil)!
            CGImageDestinationAddImage(dest,context.makeImage()!,nil)
            precondition(CGImageDestinationFinalize(dest))
        }
    }
    defer {
        for chapter in chapters + [single] {
            for ext in [".summary",".index"] { try? fm.removeItem(at:ReaderCache.file(chapter,ext)) }
        }
    }
    try markSeries(root)
    let date = Date()
    let roots = [root,single]
    func shelf() -> [ResumeItem] { ResumeItem.shelf(roots,defaults:defaults) }
    precondition(shelf().isEmpty)
    try ReadingProgress(page:0,readAt:date.addingTimeInterval(-30)).save(single)
    try ReadingProgress(page:0,readAt:date.addingTimeInterval(-15)).save(chapters[0])
    try ReadingProgress(page:1,fraction:0.25,readAt:date).save(chapters[1])
    let items = shelf()
    precondition(items.map(\.id) == roots && items.first?.chapter.lastPathComponent == chapters[1].lastPathComponent)
    precondition(items[0].detail.contains("2 / 2") && items[0].progress == 1)
    items[0].hide(in:defaults)
    precondition(shelf().map(\.id) == [single])
    precondition(ReadingProgress.load(chapters[1])?.fraction == 0.25)
    try ReadingProgress(page:1,readAt:date.addingTimeInterval(10)).save(chapters[1])
    precondition(shelf().first?.chapter.lastPathComponent == chapters[1].lastPathComponent)
    try ReadingProgress.mark(chapters[1],completed:true)
    precondition(shelf().first?.chapter.lastPathComponent == chapters[2].lastPathComponent)
    let trail = ReadingTrail(chapters)
    precondition(trail.neighbor(chapters[0],-1) == nil && trail.neighbor(chapters[2],1) == nil)
    precondition(trail.neighbor(chapters[1],-1) == chapters[0] && trail.neighbor(chapters[1],1) == chapters[2])
    precondition(trail.firstUnread == chapters[0])
    try trail.markEarlier(than:chapters[2])
    precondition(ReadingTrail(chapters).completed == 2 && ReadingTrail(chapters).firstUnread == chapters[2])
    try ReadingProgress.mark(chapters[2],completed:true)
    precondition(shelf().map(\.id) == [single])
    let new = root.appendingPathComponent("chapter-011",isDirectory:true)
    try fm.copyItem(at:chapters[2],to:new)
    defer {
        for ext in [".summary",".index"] { try? fm.removeItem(at:ReaderCache.file(new,ext)) }
    }
    try ReadingProgress.mark(new,completed:false)
    precondition(shelf().first?.chapter.lastPathComponent == new.lastPathComponent)
    defaults.set(["chapter-010","chapter-002","chapter-001"],forKey:root.path)
    try ReadingProgress.mark(chapters[0],completed:false)
    precondition(shelf().first?.chapter.lastPathComponent == chapters[0].lastPathComponent)
    // Simulate an incoming sync without contacting the user's paired device.
    let keys = chapters.map(\.lastPathComponent)
    let manifest = Manifest(name:"连载",files:[],chapters:keys,identity:UUID(),stamps:[],remaining:0)
    let synced = ReadingProgress(page:1,fraction:0.65,readAt:date.addingTimeInterval(90),
                                 completed:false,markedAt:Date().addingTimeInterval(5))
    try manifest.apply([keys[2]:synced],in:root)
    precondition(shelf().first?.chapter.lastPathComponent == keys[2])
    precondition(manifest.records(in:root)[keys[2]] == synced)
    let first = try Page.chapter(single)[0]
    first.preload(limit:32)
    let cached = first.decode(limit:32)!
    precondition(cached.height == 32 && first.cachedDecode(limit:32) === cached)
    precondition(first.cachedDecode(limit:16) !== cached)
    Page.clearBitmaps()
    precondition(first.cachedDecode(limit:32) !== cached)
}
try checkReadingTrail()
print("Resume ranking, removal, chapter order, completion, new releases and preload passed")

func checkLayouts() throws {
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:dir,withIntermediateDirectories:true)
    defer { try? fm.removeItem(at:dir) }
    func page(_ ratio: CGFloat) -> Page { Page(id:dir,ratio:ratio) }
    let mixed = [0.7,0.6,0.65,1.4,0.7,0.7,0.7].map { page(CGFloat($0)) }
    let smart = ReadingLayout()
    let plan = PagePlan(mixed,smart)
    precondition(plan.groups.map(\.label) == ["1","2–3","4","5–6","7"])
    precondition(PagePlan(mixed,ReadingLayout(shiftPairing:true)).groups.map(\.label) == ["1","2","3","4","5–6","7"])
    precondition(PagePlan(mixed,ReadingLayout(separateCover:false,isolateWide:false)).groups.map(\.label) == ["1–2","3–4","5–6","7"])
    precondition(PagePlan([page(0.7),page(0.25),page(0.3)],smart).strip)
    precondition(!PagePlan([page(0.7),page(0.25)],smart).strip)
    precondition(!PagePlan([page(0.2)],ReadingLayout(mode:1)).strip)
    precondition(PagePlan([],smart).group(0).end == 0)
    var cases = 0
    for mask in 0..<256 {
        let pages = (0..<8).map { page(mask & (1 << $0) == 0 ? 0.7 : 1.4) }
        for mode in 0...4 {
            for flags in 0..<8 {
                let layout = ReadingLayout(mode:mode,separateCover:flags & 1 != 0,
                                           isolateWide:flags & 2 != 0,shiftPairing:flags & 4 != 0)
                let map = PagePlan(pages,layout)
                precondition(map.groups.flatMap { Array($0.start..<$0.end) } == Array(pages.indices))
                for i in pages.indices {
                    let group = map.group(i)
                    precondition((group.start..<group.end).contains(i))
                    if (i == 0 && layout.separateCover) || (layout.isolateWide && pages[i].ratio > 1) {
                        precondition(group.end == group.start+1)
                    }
                    if group.end < pages.count {
                        let next = map.group(i,offset:1)
                        precondition(next.start == group.end && map.group(next.start,offset:-1) == group)
                    }
                }
                cases += 1
            }
        }
    }
    print("Layout partition and reverse navigation passed:",cases)

    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName:suite)!
    defer { defaults.removePersistentDomain(forName:suite) }
    try markSeries(dir)
    let a = ReadingLayout.key(for:dir.appendingPathComponent("1",isDirectory:true),defaults:defaults)
    let b = ReadingLayout.key(for:dir.appendingPathComponent("2",isDirectory:true),defaults:defaults)
    precondition(a == b)
    defaults.set(3,forKey:"readerPageLayout")
    precondition(ReadingLayout.load(a,defaults:defaults).mode == 3)
    let stripDefault = ReadingLayout(mode:0)
    precondition(ReadingLayout.load(a,defaults:defaults,fallback:stripDefault) == stripDefault)
    precondition(ReadingLayout.load(a,defaults:defaults,fallback:smart) == smart)
    let custom = ReadingLayout(mode:2,rtl:false,trim:2,gap:16,background:2,width:80)
    custom.save(a,defaults:defaults)
    smart.save(ReadingLayout.defaultKey,defaults:defaults)
    precondition(ReadingLayout.load(b,defaults:defaults) == custom)
    precondition(ReadingLayout.load(b,defaults:defaults,fallback:stripDefault) == custom)
    precondition(ReadingLayout.load("other",defaults:defaults,fallback:stripDefault) == smart)
    precondition(ReadingLayout.load("other",defaults:defaults) == smart)
    defaults.removeObject(forKey:a)
    precondition(ReadingLayout.load(a,defaults:defaults) == smart)
    precondition(custom.available(1000,strip:false) == 800)
    custom.save(a,defaults:defaults)
    try Data(UUID().uuidString.utf8).write(to:dir.appendingPathComponent(".sync-id"))
    let stable = ReadingLayout.key(for:dir.appendingPathComponent("2",isDirectory:true),defaults:defaults)
    precondition(stable != a && ReadingLayout.load(stable,defaults:defaults) == custom)
    var manual = smart
    manual.selectMode(3)
    precondition(PagePlan(mixed,manual).group(0).label == "1–3")
    manual.selectMode(2)
    precondition(PagePlan(mixed,manual).group(0).label == "1–2")
    manual.selectMode(4)
    precondition(PagePlan(mixed,manual).groups == plan.groups)

    let url = dir.appendingPathComponent("margin.png")
    let ctx = CGContext(data:nil,width:400,height:600,bitsPerComponent:8,bytesPerRow:0,
        space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)!
    ctx.setFillColor(gray:1,alpha:1)
    ctx.fill(CGRect(x:0,y:0,width:400,height:600))
    precondition(Page.contentBounds(ctx.makeImage()!,strength:3) == CGRect(x:0,y:0,width:1,height:1))
    ctx.setFillColor(gray:0,alpha:1)
    ctx.fill(CGRect(x:40,y:48,width:300,height:450))
    func writeImage() {
        let dest = CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil)!
        CGImageDestinationAddImage(dest,ctx.makeImage()!,nil)
        precondition(CGImageDestinationFinalize(dest))
    }
    writeImage()
    defer { for i in 1...3 { try? fm.removeItem(at:ReaderCache.file(url,".trim-\(i)")) } }
    let original = try Data(contentsOf:url)
    let source = Page(id:url,ratio:2.0/3)
    let crops = (1...3).map { source.trimmed($0) }
    precondition(source.trimmed(0).crop == nil && crops[0].crop!.width > crops[1].crop!.width && crops[1].crop!.width > crops[2].crop!.width)
    for item in crops {
        precondition(item.crop!.contains(CGRect(x:0.1,y:0.17,width:0.75,height:0.75)))
        let image = item.decode(limit:600)!
        precondition(image.width >= 300 && image.width < 400 && image.height >= 450 && image.height < 600)
    }
    let file = ReaderCache.file(url,".trim-2")
    let stamp = ReaderCache.stamp(file)
    precondition(source.trimmed(2).crop == crops[1].crop && stamp != nil && stamp == ReaderCache.stamp(file))
    precondition((try? Data(contentsOf:url)) == original)
    ctx.fill(CGRect(x:0,y:0,width:400,height:600))
    writeImage()
    precondition(source.trimmed(2).crop == CGRect(x:0,y:0,width:1,height:1))
    print("Preferences, crop safety, source integrity, cache reuse and invalidation passed")
}
try checkLayouts()

func checkMagnifier() {
    let viewport = CGSize(width:1720,height:960)
    for ratio: CGFloat in [0.25,0.72,1,1.9,4] {
        for level in Magnifier.levels {
            let size = Magnifier.size(ratio:ratio,viewport:viewport,zoom:level)
            precondition(abs(size.width/size.height-ratio) < 0.00001)
            for sign: CGFloat in [-1,1] {
                let limit = Magnifier.offset(.zero,delta:CGSize(width:sign*1e6,height:sign*1e6),
                                             ratio:ratio,viewport:viewport,zoom:level)
                precondition(abs(limit.width*size.width-sign*max(0,size.width-viewport.width)/2) < 0.00001)
                precondition(abs(limit.height*size.height-sign*max(0,size.height-viewport.height)/2) < 0.00001)
                let reset = Magnifier.offset(limit,delta:.zero,ratio:ratio,viewport:viewport,zoom:1)
                precondition(abs(reset.width)+abs(reset.height) < 0.00001)
            }
        }
    }
    print("Magnifier: 40 aspect, level and pan boundary combinations passed")
}
checkMagnifier()

func checkGallery() throws {
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at:root) }
    let folder = root.appendingPathComponent("作品-" + UUID().uuidString)
    let chapter = folder.appendingPathComponent("chapter-001")
    try fm.createDirectory(at:chapter,withIntermediateDirectories:true)
    try markSeries(folder)
    let info = MangaInfo(title:"漫画 42",author:"Aster",translation:"星",group:"月亮组",genre:"冒险")
    try info.save(folder)
    let first = GalleryEntry(folder)
    defer { UserDefaults.standard.removeObject(forKey:first.seenKey) }
    precondition(first.fresh.isEmpty && first.status == "未读" && first.genre == "冒险")
    try ReadingProgress(page:8,readAt:Date()).save(chapter)
    precondition(GalleryEntry(folder).status == "阅读中")
    try ReadingProgress.mark(chapter,completed:true)
    precondition(GalleryEntry(folder).status == "已读")
    try fm.createDirectory(at:folder.appendingPathComponent("chapter-002"),withIntermediateDirectories:false)
    let updated = GalleryEntry(folder)
    precondition(updated.fresh == ["chapter-002"] && updated.status == "阅读中")
    updated.acknowledge()
    precondition(GalleryEntry(folder).fresh.isEmpty)
    let mark = PageMark(folder:chapter,page:8,fraction:0.42)
    let data = mark.toggle(in:Data())
    precondition(mark.exists(in:data) && PageMark.list(data)[0].fraction == 0.42)
    precondition(!mark.exists(in:mark.toggle(in:data)))
    var entries = [updated]
    for i in 1...499 {
        let url = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:url,withIntermediateDirectories:false)
        try MangaInfo(title:"Test \(i)").save(url)
        let entry = GalleryEntry(url)
        entries.append(entry)
        UserDefaults.standard.removeObject(forKey:entry.seenKey)
    }
    let start = Date()
    for q in ["42 漫画","星","aster","月亮组","星 Aster"] {
        let found = GalleryEntry.results(entries,query:q,status:"全部",genre:"全部分类",sort:"名称")
        precondition(found.count == 1 && found.first?.id == folder)
    }
    print("500 gallery entries, 5 searches in \(Date().timeIntervalSince(start))s")
    precondition(GalleryEntry.results(entries,query:"",status:"未读",genre:"全部分类",sort:"最近添加").count == 499)
    precondition(GalleryEntry.results(entries,query:"",status:"全部",genre:"全部分类",sort:"最近阅读").first?.id == folder)
    precondition(GalleryEntry.results(entries,query:"",status:"全部",genre:"冒险",sort:"名称").count == 1)
    print("Gallery filters, reading states, updates and bookmark round trip passed")
}
try checkGallery()

func checkStudioAndPolicies() throws {
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at:base) }
    let input = base.appendingPathComponent("分卷测试")
    let chapters = ["chapter-001","chapter-003","第4卷","番外"].map { input.appendingPathComponent($0,isDirectory:true) }
    let context = CGContext(data:nil,width:80,height:100,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    for folder in chapters {
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let file = folder.appendingPathComponent("001.png")
        let writer = CGImageDestinationCreateWithURL(file as CFURL,"public.png" as CFString,1,nil)!
        CGImageDestinationAddImage(writer,context.makeImage()!,nil)
        precondition(CGImageDestinationFinalize(writer))
    }
    try Data("invalid".utf8).write(to:chapters[0].appendingPathComponent("002.png"))
    let draft = try ImportDraft.prepare(input,at:base,seriesAllowed:true)
    precondition(draft.pages == 4 && draft.chapters.count == 4 && isSeries(draft.folder))
    precondition(draft.issues.contains{$0.contains("疑缺第 2 话")} && draft.issues.contains{$0.contains("损坏图片")})
    precondition(fm.fileExists(atPath:coverFile(draft.folder).path))
    let second = try ImportDraft.prepare(input,at:base,seriesAllowed:true)
    precondition(draft.fingerprint == second.fingerprint)
    let before = Storage.bytes(input)
    let clones = try Storage.deduplicate(input)
    precondition(before == Storage.bytes(input))
    try ReadingProgress.mark(chapters[0],completed:true)
    try ReadingProgress(page:1,readAt:Date()).save(chapters[2])
    precondition(SyncPolicy().chapters(chapters) == chapters)
    precondition(SyncPolicy(mode:"仅未读章节").chapters(chapters) == Array(chapters.dropFirst()))
    precondition(SyncPolicy(mode:"最近章节",count:2).chapters(chapters) == Array(chapters.suffix(2)))
    precondition(SyncPolicy(mode:"阅读窗口",count:1).chapters(chapters) == Array(chapters[1...3]))
    precondition(SyncPolicy(mode:"手动选择",manual:[chapters[1]]).chapters(chapters) == [chapters[1]])
    let past = Date(timeIntervalSince1970:100), now = Date()
    let mark = PageMark(folder:chapters[0],page:1,fraction:0.42)
    let a = PersonalState(favorite:true,marks:[mark],modified:now,layout:nil,layoutDate:past)
    let b = PersonalState(favorite:false,marks:[],modified:past,layout:ReadingLayout(mode:2),layoutDate:now)
    let result = a.merge(b)
    precondition(result == b.merge(a) && result.favorite && result.marks == [mark] && result.layout?.mode == 2)
    print("Import preview, gap, damage, duplicate, cover, \(clones) clones, five policies and personal data merge passed")
}
try checkStudioAndPolicies()

func checkPartialOrder() throws {
    let id = UUID(), first = UUID(), second = UUID()
    let all = Manifest(name:"Series",files:["A/1.jpg","B/1.jpg"],chapters:["A","B"],identity:id,stamps:["first","second"],remaining:0,chapterIDs:["A":first,"B":second])
    var update = Manifest(name:"Series",files:["B/1.jpg"],chapters:["B"],identity:id,stamps:["changed"],remaining:0,chapterIDs:["B":second])
    update.sourceOrder = ["A","B","C"]
    let merged = try update.retainingSkipped(from:all,present:["A","B"])
    precondition(merged.valid && merged.chapters == ["A","B"] && merged.chapterIDs == all.chapterIDs)
    precondition(merged.stamps == ["changed","first"])
    update.sourceOrder = ["../A","B"]
    precondition(!update.valid)
    print("Selective refresh preserves skipped chapters, identities, stamps and order")
}
try checkPartialOrder()

import CoreGraphics
func checkReaderExtras() {
    var year = ReadingYear()
    year.visit("a/1",title:"A",book:"a",indices:0..<2,elapsed:5)
    year.visit("a/1",title:"A",book:"a",indices:1..<3,elapsed:4)
    year.visit("a/2",title:"A",book:"a",indices:0..<1)
    precondition(year.months.reduce(0,+) == 4 && year.pages.count == 4)
    precondition(year.titles.count == 1 && year.chapters.count == 2 && year.days.count == 1 && year.seconds == 9)
    precondition(Profiles.key("reading.id",profile:"") == "reading.id")
    precondition(Profiles.key("reading.id",profile:"a") != Profiles.key("reading.id",profile:"b"))
    let image = CGContext(data:nil,width:400,height:300,bitsPerComponent:8,bytesPerRow:400,
                          space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)!
    image.setFillColor(gray:0.5,alpha:1)
    image.fill(CGRect(x:0,y:0,width:400,height:300))
    precondition(PanelFinder.regions(image.makeImage()!,rtl:true).count == 1)
    image.setFillColor(gray:1,alpha:1)
    image.fill(CGRect(x:195,y:0,width:10,height:300))
    let left = PanelFinder.regions(image.makeImage()!,rtl:false)
    let right = PanelFinder.regions(image.makeImage()!,rtl:true)
    precondition(left.count == 2 && left.first!.minX == 0 && right == Array(left.reversed()))
    precondition(Set(PadCommand.allCases.map(\.rawValue)).count == 9)
    print("Annual counts, profile namespaces, panel order, fallback and remote commands passed")
}
checkReaderExtras()

func checkMerges() throws {
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    let suite = UUID().uuidString
    let d = UserDefaults(suiteName:suite)!
    defer { try? fm.removeItem(at:base); d.removePersistentDomain(forName:suite) }
    let names = ["笑魇 第01话","笑魇_02","笑魇-003","笑魇 Ch.04","笑魇 05.5","笑魇 番外篇","别的漫画 第01话"]
    let all = names.map { base.appendingPathComponent($0,isDirectory:true) }
    for folder in all { try fm.createDirectory(at:folder,withIntermediateDirectories:true) }
    let a = all[0], b = all[1]
    let key = UUID()
    try Data(key.uuidString.utf8).write(to:a.appendingPathComponent(".sync-id"))
    try ReadingProgress(page:8,readAt:Date(),completed:true,markedAt:Date()).save(a)
    try Data([7]).write(to:coverFile(b))
    d.set(try JSONEncoder().encode([PageMark(folder:a,page:8,fraction:0.4)]),forKey:"tv.pageMarks")
    d.set(try JSONEncoder().encode([b.lastPathComponent]),forKey:"tv.favorites")
    let groups = MergePlan.suggestions(all)
    precondition(groups.count == 1 && groups[0].sources == Array(all.prefix(6)))
    var plan = MergePlan(seed:b,libraryItems:[b,a,all.last!])
    precondition(plan.title == "笑魇" && plan.sources == [a,b])
    plan.names[b] = "第01话"
    precondition((try? plan.apply(in:base,defaults:d)) == nil && folders(base).count == all.count)
    plan.names[b] = "2"
    plan.cover = b
    let series = try plan.apply(in:base,defaults:d)
    let parts = orderedFolders(series,defaults:d)
    precondition(parts.map(\.lastPathComponent) == ["1","2"])
    precondition(ReadingProgress.load(parts[0])?.page == 8 && MergePlan.identity(parts[0]) == key)
    precondition((try? Data(contentsOf:coverFile(series))) == Data([7]))
    precondition(PageMark.list(d.data(forKey:"tv.pageMarks")!).first?.matches(parts[0]) == true)
    let add = MergePlan(seed:all[2],libraryItems:folders(base))
    precondition(add.target?.resolvingSymlinksInPath().path == series.resolvingSymlinksInPath().path && add.sources == [all[2]])
    _ = try add.apply(in:base,defaults:d)
    precondition(folders(series).count == 3)
    try MergePlan.undo(series,defaults:d)
    precondition(folders(series).count == 2)
    try fm.createDirectory(at:a,withIntermediateDirectories:false)
    precondition((try? MergePlan.undo(series,defaults:d)) == nil && folders(series).count == 2)
    try fm.removeItem(at:a)
    try MergePlan.undo(series,defaults:d)
    precondition(folders(base).count == all.count && ReadingProgress.load(a)?.completed == true)
    precondition(PageMark.list(d.data(forKey:"tv.pageMarks")!).first?.matches(a) == true)
}
try checkMerges()
print("Merge suggestions, duplicate protection, append, undo, cover, progress and bookmarks passed")

func checkTVScrollStep() {
    let steps = TVScrollStep.allCases
    precondition(steps.map(\.rawValue) == [10,25,50,75,83,100])
    for height: CGFloat in [720,1080,2160] {
        precondition(TVScrollStep.standard.distance(height:height) * 6 == height * 5)
        for step in steps {
            let travel = step.distance(height:height)
            precondition(travel > 0 && travel <= height)
            precondition(Int((travel / height * 100).rounded()) == step.rawValue)
            precondition(TVScrollStep(rawValue:step.rawValue) == step)
        }
    }
    print("TV remote scroll distance passed for 6 settings and 3 viewport heights")
}
checkTVScrollStep()

func checkVolumeDrop() throws {
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName:suite)!
    defer { try? fm.removeItem(at:base); defaults.removePersistentDomain(forName:suite) }
    let title = "[Kmoe][20世紀少年]卷"
    let volumes = ["01","02","03"].map { base.appendingPathComponent(title+$0,isDirectory:true) }
    for item in volumes { try fm.createDirectory(at:item,withIntermediateDirectories:true) }
    precondition(ChapterName.sharedTitle(title+"01.epub",title+"02.epub") == title)
    precondition(ChapterName.sharedTitle("笑魇 第01话","笑魇 第02话") == "笑魇")
    precondition(ChapterName.sharedTitle("Foo 009","Foo 010") == "Foo")
    precondition(MergePlan.dropped([volumes[0]],onto:volumes[0]) == nil)
    for index in 0...1 {
        let pair = MergePlan.dropped([volumes[index]],onto:volumes[1-index])!
        precondition(pair.title == title && pair.sources == Array(volumes.prefix(2)) && pair.target == nil)
    }
    let pair = MergePlan.dropped([volumes[1]],onto:volumes[0])!
    let root = try pair.apply(in:base,defaults:defaults)
    precondition(orderedFolders(root,defaults:defaults).map(\.lastPathComponent) == ["01","02"])
    precondition(folders(base).count == 2)
    let extra = MergePlan.dropped([volumes[2]],onto:root)!
    precondition(extra.target == root && extra.sources == [volumes[2]])
    _ = try extra.apply(in:base,defaults:defaults)
    precondition(folders(root).count == 3)
}
try checkVolumeDrop()
print("Two-way volume drop, shared EPUB title, explicit pair and append passed")

func checkScrollOptions() {
    var options = TVScrollOptions()
    precondition(options.drag(100) == -165 && options.release(10,height:1080) == 0)
    for gain in TVScrollOptions.sensitivities {
        options.sensitivity = gain
        precondition(abs(options.drag(-100) - CGFloat(gain)*1.65) < 0.001)
        for limit in TVScrollOptions.limits {
            options.inertia = limit
            let speed = options.release(-10000,height:1080)
            precondition(speed == -options.release(10000,height:1080))
            if limit < 0 { precondition(speed == 140 * CGFloat(gain)) }
            else { precondition(speed / TVScrollOptions.touchFriction == 1080 * CGFloat(limit) / 100) }
        }
    }
    for rate in TVScrollOptions.holdRates {
        options.holdRate = rate
        for animation in TVScrollOptions.Animation.allCases {
            options.animation = animation
            precondition(options.heldDistance(height:1000,seconds:0.5) == CGFloat(rate)*5)
        }
    }
    print("TV touch sensitivity, inertia caps, independent hold speeds and animations passed")
}
checkScrollOptions()

func checkStripLanding() {
    func stop(_ delta:CGFloat,_ seams:[CGFloat],extend:Bool = true) -> CGFloat {
        StripLanding.target(from:1000,delta:delta,height:1000,limit:2500,seams:seams,allowExtension:extend)
    }
    precondition(stop(500,[2430,2520]) == 1520)
    precondition(stop(-500,[490,1110]) == 490)
    precondition(stop(500,[2400,2600]) == 1500)
    precondition(stop(100,[2050,2130]) == 1100)
    precondition(stop(500,[2520],extend:false) == 1500)
    precondition(stop(1000,[3040]) == 2000 && stop(-1600,[]) == 0)
    precondition(StripLanding.guide(from:100,to:660,height:1000) == 440)
    precondition(StripLanding.guide(from:660,to:100,height:1000) == 560)
    precondition(StripLanding.guide(from:0,to:1000,height:1000) == nil)
    let ctx = CGContext(data:nil,width:160,height:320,bitsPerComponent:8,bytesPerRow:640,
        space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red:0.7,green:0.25,blue:0.1,alpha:1)
    ctx.fill(CGRect(x:0,y:0,width:160,height:320))
    precondition(StripLanding.gaps(ctx.makeImage()!).isEmpty)
    ctx.setFillColor(gray:1,alpha:1)
    ctx.fill(CGRect(x:0,y:232,width:160,height:16))
    let image = ctx.makeImage()!
    precondition(StripLanding.gaps(image) == [0.25])
    let rgb = TVPicture.edgeColor(image)
    precondition(rgb[0]>rgb[1] && rgb[1]>rgb[2] && rgb[0]<=0.3)
    precondition(TVPicture().apply(image) === image)
    let adjusted = TVPicture(contrast:110,saturation:0,black:2,sharpness:15).apply(image)
    let gray = TVPicture.edgeColor(adjusted)
    precondition(abs(gray[0]-gray[2]) < 0.01 && TVPicture.edgeColor(image) == rgb)
    precondition(ReadingLayout.widths.contains(66) && ReadingLayout.widths.contains(95))
    print("Strip alignment, guide coordinates, gutter detection, adaptive background and display-only filters passed")
}
checkStripLanding()

func checkReadingButtons() {
    var mapping = ReadingButtons()
    precondition(mapping.isDefault && mapping.pagerKey == .single)
    for key in ReadingButtons.Key.allCases {
        precondition(key.choices.contains(key.standard))
        for action in key.choices {
            mapping[key] = action
            precondition(mapping[key] == action)
            precondition(mapping[mapping.pagerKey] == .pager)
            precondition(ReadingButtons(mapping.encoded) == mapping)
        }
    }
    var other = ReadingButtons(Data([0xff]))
    other[.play] = .rapid
    precondition(other.isDefault)
    other[.single] = .bookmark
    precondition(other.pagerKey == .double && other[.single] == .bookmark)
    other[.double] = .next
    precondition(other.pagerKey == .single)
    print("TV button defaults, serialization, invalid values and pager access passed")
}
checkReadingButtons()

func checkChapterRules() throws {
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:base,withIntermediateDirectories:true)
    let pages = (0..<8).map { Page(id:base.appendingPathComponent("\($0).jpg"),ratio:0.6) }
    defer {
        for page in pages { try? fm.removeItem(at:ReaderCache.file(page.id,".repeat")) }
        try? fm.removeItem(at:base)
    }
    for i in pages.indices { try Data([UInt8(i == 5 ? 2 : i)]).write(to:pages[i].id) }
    let signature = ChapterRules.signature(pages[2])!
    var rules = ChapterRules(leading:1,trailing:2,repeated:[signature])
    let result = try rules.select(pages)
    precondition(result.order == [1,3,4] && result.number(1) == 3)
    precondition(result.position(2) == 1 && result.position(7) == 2)
    let manual = try rules.select(pages,keeping:5)
    precondition(manual.order == [1,3,4,5])
    let short = try rules.select(Array(pages.prefix(3)))
    precondition(short.order == [0,1,2])
    try Data([2,3]).write(to:pages[5].id)
    let updated = try rules.select(pages)
    precondition(updated.order == [1,3,4,5])
    rules.repeated.removeAll()
    let restored = try rules.select(pages)
    precondition(restored.order == [1,2,3,4,5])
    precondition(!ChapterSelection.shouldPreload(end:34,count:43))
    precondition(ChapterSelection.shouldPreload(end:35,count:43))
    precondition(!ChapterSelection.shouldPreload(end:0,count:0))
    precondition(ReadingProgress.load(base) == nil)
    print("Chapter limits, exact duplicate skip, file replacement, source positions, explicit jumps and 80% boundary passed")
}
try checkChapterRules()

func checkSyncedSettings() throws {
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bookmark = PageMark(folder: root, page: 8, fraction: 0.5)
    let overflow = PageMark(folder: root, page: .max, fraction: 0)
    let invalidOffset = PageMark(folder: root, page: 2, fraction: 1.1)
    let data = try JSONEncoder().encode([bookmark, overflow, invalidOffset])
    precondition(PageMark.list(data) == [bookmark])

    func settings(_ marks: [PageMark], width: Double) -> PersonalState {
        PersonalState(favorite: false, marks: marks, modified: .distantPast,
                      layout: ReadingLayout(macStripWidth: width), layoutDate: .distantPast)
    }
    var manifest = Manifest(name: "Book", files: [], chapters: nil, identity: UUID(),
                            stamps: [], remaining: 0, chapterIDs: [:])
    let valid = settings([bookmark], width: 880)
    manifest.personal = valid
    precondition(manifest.valid && valid.merge(valid).marks == [bookmark])
    precondition(!manifest.accepts(reading: ["../other": ReadingProgress()], personal: nil))
    for invalid in [settings([overflow], width: 880), settings([invalidOffset], width: 880),
                    settings([], width: 0), settings([], width: .greatestFiniteMagnitude)] {
        manifest.personal = invalid
        precondition(!manifest.valid)
        precondition(!manifest.accepts(reading: nil, personal: invalid))
    }
    print("Bookmark, layout and sync reply validation passed")
}
try checkSyncedSettings()
