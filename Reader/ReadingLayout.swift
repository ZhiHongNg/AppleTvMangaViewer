import Foundation
import CoreGraphics

#if os(tvOS) || CHECKS
import CoreImage

// Process a display copy only. Neither the source nor the shared decode cache is modified.
struct TVPicture: Equatable, Sendable {
    var contrast = 100
    var saturation = 100
    var black = 0
    var sharpness = 0
    private static let context = CIContext(options:[.cacheIntermediates:false])
    func apply(_ image: CGImage) -> CGImage {
        guard self != Self() else { return image }
        var result = CIImage(cgImage:image)
        if black > 0 {
            let cut = CGFloat(black)/100
            let scale = 1/(1-cut)
            result = result.applyingFilter("CIColorMatrix",parameters:[
                "inputRVector":CIVector(x:scale,y:0,z:0,w:0),
                "inputGVector":CIVector(x:0,y:scale,z:0,w:0),
                "inputBVector":CIVector(x:0,y:0,z:scale,w:0),
                "inputBiasVector":CIVector(x:1-scale,y:1-scale,z:1-scale,w:0)])
        }
        if contrast != 100 || saturation != 100 {
            result = result.applyingFilter("CIColorControls",parameters:[
                "inputContrast":Double(contrast)/100,"inputSaturation":Double(saturation)/100])
        }
        if sharpness > 0 {
            result = result.applyingFilter("CISharpenLuminance",parameters:["inputSharpness":Double(sharpness)/100])
        }
        return Self.context.createCGImage(result,from:result.extent) ?? image
    }

    static func edgeColor(_ image: CGImage) -> [Double] {
        let n = 24
        var bytes = [UInt8](repeating:0,count:n*n*4)
        bytes.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(data:buffer.baseAddress,width:n,height:n,bitsPerComponent:8,bytesPerRow:4*n,
                                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.draw(image,in:CGRect(x:0,y:0,width:n,height:n))
        }
        var sums = [0,0,0]
        for i in 0..<n*n where i%n == 0 || i%n == n-1 {
            for c in 0..<3 { sums[c] += Int(bytes[i*4+c]) }
        }
        return sums.map { Double($0)/(Double(n*2)*255)*0.30 }
    }
}

enum StripLanding {
    // Normalize to page height so the same gaps work at any zoom or display scale.
    static func gaps(_ image: CGImage) -> [CGFloat] {
        let w = 160, h = min(1600,max(64,w*image.height/max(1,image.width)))
        var pixels = [UInt8](repeating:0,count:w*h)
        pixels.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(data:buffer.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)
            ctx?.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        }
        var results = [CGFloat]()
        var start: Int?
        for y in 0..<h {
            var light = 0, dark = 0
            for x in 4..<(w-4) {
                let value = pixels[y*w+x]
                if value >= 240 { light += 1 }
                if value <= 14 { dark += 1 }
            }
            if max(light,dark) >= w-11 {
                if start == nil { start = y }
            } else if let first = start {
                if first > 0, y-first >= 2 { results.append(CGFloat(first+y)/(2*CGFloat(h))) }
                start = nil
            }
        }
        return results
    }

    static func target(from origin: CGFloat, delta: CGFloat, height: CGFloat, limit: CGFloat,
                       seams: [CGFloat], allowExtension: Bool) -> CGFloat {
        let proposed = origin + delta
        let end = max(0,limit)
        guard proposed > 0, proposed < end, abs(delta) > 1 else { return min(end,max(0,proposed)) }
        let edge = delta > 0 ? height : 0
        let tolerance = min(height*0.09,abs(delta)*0.25)
        var best = proposed, difference = tolerance
        for seam in seams {
            let candidate = seam-edge
            let error = abs(candidate-proposed)
            let travel = abs(candidate-origin)
            if error <= difference, candidate >= 0, candidate <= end,
               travel <= height, allowExtension || travel <= abs(delta) {
                best = candidate
                difference = error
            }
        }
        return best
    }

    static func guide(from start: CGFloat, to end: CGFloat, height: CGFloat) -> CGFloat? {
        let distance = end-start
        guard abs(distance) > 4, abs(distance) < height-4 else { return nil }
        return distance > 0 ? height-distance : -distance
    }
}

// Only physical presses in the normal reader consult these bindings.
struct ReadingButtons: Equatable {
    enum Key: String, CaseIterable {
        case single, double, hold, play, up, down, left, right, holdLeft, holdRight
        var label: String {
            switch self {
            case .single: return "单击确认"
            case .double: return "双击确认"
            case .hold: return "长按确认"
            case .play: return "播放 / 暂停"
            case .up: return "上键"
            case .down: return "下键"
            case .left: return "左键"
            case .right: return "右键"
            case .holdLeft: return "长按左键"
            case .holdRight: return "长按右键"
            }
        }
        var standard: Action {
            switch self {
            case .single: return .pager
            case .double: return .zoom
            case .hold: return .settings
            case .play: return .play
            case .up,.down: return .vertical
            case .left,.right: return .turn
            case .holdLeft,.holdRight: return .rapid
            }
        }
        var choices: [Action] {
            let common: [Action] = [.pager,.zoom,.settings,.directory,.play,.bookmark,.scene,.mode,.panel,
                                    .previous,.next,.previousChapter,.nextChapter,.narrow,.widen,.off]
            switch self {
            case .up,.down: return [.vertical]+common
            case .left,.right: return [.turn]+common
            case .holdLeft,.holdRight: return [.rapid]+common
            default: return common
            }
        }
    }
    enum Action: String {
        case pager, zoom, settings, directory, play, bookmark, scene, mode, panel
        case previous, next, previousChapter, nextChapter, narrow, widen, off, vertical, turn, rapid
        var label: String {
            switch self {
            case .pager: return "分页器"
            case .zoom: return "放大"
            case .settings: return "阅读设置"
            case .directory: return "章节目录"
            case .play: return "自动阅读"
            case .bookmark: return "添加或移除书签"
            case .scene: return "收藏或移除名场面"
            case .mode: return "切换阅读模式"
            case .panel: return "智能分镜"
            case .previous: return "上一页"
            case .next: return "下一页"
            case .previousChapter: return "上一话"
            case .nextChapter: return "下一话"
            case .narrow: return "减小图像宽度"
            case .widen: return "增大图像宽度"
            case .off: return "不执行操作"
            case .vertical: return "按阅读模式"
            case .turn: return "按阅读方向翻页"
            case .rapid: return "连续翻页"
            }
        }
    }
    private var values = [String:String]()
    init(_ data: Data = Data()) {
        guard let stored = try? JSONDecoder().decode([String:String].self,from:data) else { return }
        for key in Key.allCases {
            if let raw = stored[key.rawValue], let action = Action(rawValue:raw),
               key.choices.contains(action), action != key.standard { values[key.rawValue] = raw }
        }
        keepPager()
    }
    var encoded: Data { (try? JSONEncoder().encode(values)) ?? Data() }
    subscript(_ key: Key) -> Action {
        get { values[key.rawValue].flatMap(Action.init(rawValue:)) ?? key.standard }
        set {
            guard key.choices.contains(newValue) else { return }
            values[key.rawValue] = newValue == key.standard ? nil : newValue.rawValue
            keepPager(except:key)
        }
    }
    // A confirmation gesture must always be able to reach settings through the pager.
    private mutating func keepPager(except key: Key? = nil) {
        guard ![Key.single,.double,.hold].contains(where:{ self[$0] == .pager }) else { return }
        if key == .single { values[Key.double.rawValue] = Action.pager.rawValue }
        else { values[Key.single.rawValue] = nil }
    }
    var pagerKey: Key { [Key.single,.double,.hold].first { self[$0] == .pager } ?? .single }
    var isDefault: Bool { values.isEmpty }
}

struct TVScrollOptions {
    static let sensitivities = [50,75,100,125,150,175,200]
    static let limits = [0,10,25,28,50,-1]
    static let holdRates = [25,50,75,100,150,200,300]
    enum Animation: Int, CaseIterable {
        case slow, normal, fast, instant
        var label: String { ["慢速","标准","快速","即时"][rawValue] }
        var friction: CGFloat? {
            switch self {
            case .slow: return 4
            case .normal: return 6
            case .fast: return 12
            case .instant: return nil
            }
        }
    }

    var sensitivity = 100
    var inertia = 28
    var animation = Animation.normal
    var holdRate = 100
    var snap = false
    var guide = false
    var picture = TVPicture()
    static let touchFriction: CGFloat = 10

    func drag(_ translation: CGFloat) -> CGFloat {
        -translation * 1.65 * CGFloat(sensitivity) / 100
    }
    func release(_ velocity: CGFloat, height: CGFloat) -> CGFloat {
        let speed = -velocity * 1.4 * CGFloat(sensitivity) / 100
        guard abs(speed) > 65, inertia != 0 else { return 0 }
        guard inertia > 0 else { return speed }
        let cap = height * CGFloat(inertia) / 100 * Self.touchFriction
        return min(cap,max(-cap,speed))
    }
    func heldDistance(height: CGFloat, seconds: CGFloat) -> CGFloat {
        height * CGFloat(holdRate) / 100 * seconds
    }
}

enum TVScrollStep: Int, CaseIterable {
    case fine = 10, quarter = 25, half = 50, threeQuarters = 75, standard = 83, full = 100

    var label: String { self == .standard ? "约 83%（默认）" : "\(rawValue)%" }

    func distance(height: CGFloat) -> CGFloat {
        // The original remote speed was 5 screen heights/sec with damping 6.
        self == .standard ? height * 5 / 6 : height * CGFloat(rawValue) / 100
    }
}
#endif

struct ReadingLayout: Codable, Hashable, Sendable {
    // 0...3 retain the original menu and shortcut values. 4 enables automatic grouping.
    var mode = 4
    var rtl = true
    var separateCover = true
    var isolateWide = true
    var shiftPairing = false
    var trim = 0
    var gap = 0
    var background = 0
    var width = 0
    var macStripWidth: Double?

    static let modes = ["连续滚动","单页","双页","三页","智能双页"]
    static let widths = [0] + (Array(stride(from:10,through:100,by:5)) + [66]).sorted()
    static let gaps = [0,4,8,16,24]
    static let trims = ["关闭","轻度","标准","强力"]
    static let backgrounds = ["黑色","深灰","暖灰"]
    static var defaultKey:String { Profiles.key("readingLayout.v1.default") }

    static func key(for folder: URL, defaults: UserDefaults = .standard) -> String {
        let parent = folder.deletingLastPathComponent()
        let root = isSeries(parent) ? parent : folder
        let prefix = Profiles.key("readingLayout.v1.book.")
        let local = prefix + "local." + root.lastPathComponent
        let identity: UUID?
        if let raw = try? String(contentsOf:root.appendingPathComponent(".sync-id"),encoding:.utf8) {
            identity = UUID(uuidString:raw)
        } else if let data = try? Data(contentsOf:root.appendingPathComponent(".sync-manifest")) {
            struct Header: Decodable { let identity: UUID? }
            identity = try? JSONDecoder().decode(Header.self,from:data).identity
        } else { identity = nil }
        guard let identity else { return local }
        let stable = prefix + identity.uuidString
        if defaults.data(forKey:stable) == nil, let prior = defaults.data(forKey:local) {
            defaults.set(prior,forKey:stable)
            defaults.set(defaults.object(forKey:"modified."+local),forKey:"modified."+stable)
            defaults.removeObject(forKey:local)
        }
        return stable
    }

    static let stripWidthRange: ClosedRange<Double> = 360...2200

    var isValid: Bool {
        Self.modes.indices.contains(mode) && Self.widths.contains(width)
            && Self.trims.indices.contains(trim) && Self.backgrounds.indices.contains(background)
            && Self.gaps.contains(gap) && (macStripWidth.map(Self.stripWidthRange.contains) ?? true)
    }

    static func load(_ key: String, defaults: UserDefaults = .standard, fallback: Self? = nil) -> Self {
        for candidate in [key,defaultKey] {
            if let data = defaults.data(forKey:candidate),
               let value = try? JSONDecoder().decode(Self.self,from:data),
               value.isValid { return value }
        }
        if let fallback { return fallback }
        if let old = defaults.object(forKey:"readerPageLayout") as? Int, (0...3).contains(old) {
            return Self(mode:old,separateCover:false,isolateWide:false)
        }
        return Self()
    }

    func save(_ key: String, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data,forKey:key); defaults.set(Date(),forKey:"modified."+key) }
    }

    mutating func selectMode(_ newMode: Int) {
        guard mode != newMode else { return }
        mode = newMode
        // Fixed layouts start on page one. Both exceptions can still be enabled manually.
        if newMode >= 2 {
            separateCover = newMode == 4
            isolateWide = newMode == 4
            shiftPairing = false
        }
    }

    func resolvedMode(_ pages: [Page]) -> Int {
        guard mode == 4 else { return mode }
        let sample = pages.prefix(24)
        let tall = sample.filter { $0.ratio <= 0.4 }.count
        return tall > 0 && tall * 2 > sample.count ? 0 : 2
    }

    func available(_ width: CGFloat, strip: Bool) -> CGFloat {
        if self.width > 0 { return width * CGFloat(self.width) / 100 }
        guard strip else { return width }
        #if os(macOS)
        return min(macStripWidth ?? 880,width)
        #elseif os(iOS)
        return width
        #else
        return width * 0.66
        #endif
    }
}

struct Spread: Equatable {
    let start: Int
    let end: Int
    var label: String { end > start+1 ? "\(start+1)–\(end)" : "\(start+1)" }
}

// Precompute page-to-spread lookup so forward/back and thumbnails use exactly the same boundaries.
struct PagePlan {
    let groups: [Spread]
    private let positions: [Int]
    let strip: Bool

    init(_ pages: [Page], _ layout: ReadingLayout) {
        let mode = layout.resolvedMode(pages)
        strip = mode == 0
        let size = max(mode,1)
        var groups = [Spread](), positions = [Int]()
        var shift = layout.shiftPairing && size > 1
        var i = 0
        while i < pages.count {
            let start = i
            let solo = (i == 0 && layout.separateCover) || (layout.isolateWide && pages[i].ratio > 1)
            i += 1
            if !solo {
                if shift { shift = false }
                else {
                    while i < pages.count && i-start < size && !(layout.isolateWide && pages[i].ratio > 1) {
                        i += 1
                    }
                }
            }
            positions.append(contentsOf:repeatElement(groups.count,count:i-start))
            groups.append(Spread(start:start,end:i))
        }
        self.groups = groups
        self.positions = positions
    }

    func group(_ index: Int, offset: Int = 0) -> Spread {
        guard !groups.isEmpty else { return Spread(start:0,end:0) }
        let current = positions[min(max(0,index),positions.count-1)]
        return groups[min(max(0,current+offset),groups.count-1)]
    }
}

extension Page {
    // Cache normalized bounds, never edited image data. Ignore isolated near-white scan noise.
    private struct Bounds: Codable {
        let stamp: String
        let rect: CGRect
    }

    static func contentBounds(_ image: CGImage, strength: Int) -> CGRect {
        let full = CGRect(x:0,y:0,width:1,height:1)
        let w = image.width, h = image.height
        guard (1...3).contains(strength), min(w,h) >= 32 else { return full }
        var pixels = [UInt8](repeating:255,count:w*h)
        pixels.withUnsafeMutableBytes { bytes in
            guard let ctx = CGContext(data:bytes.baseAddress,width:w,height:h,bitsPerComponent:8,
                bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else { return }
            ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        }
        let threshold: UInt8 = [255,250,244,234][strength]
        var left = w, right = -1, top = h, bottom = -1
        for y in 0..<h {
            for x in 0..<w where pixels[y*w+x] < threshold {
                left = min(left,x); right = max(right,x)
                top = min(top,y); bottom = max(bottom,y)
            }
        }
        guard right > left, bottom > top else { return full }
        let safety = [0,0.035,0.018,0.008][strength]
        let cap = [0,0.08,0.15,0.22][strength]
        func inset(_ margin: Int, _ dimension: Int) -> Double {
            min(cap,max(0,Double(margin-1)/Double(dimension)-safety))
        }
        let x = inset(left,w), y = inset(top,h)
        return CGRect(x:x,y:y,width:1-x-inset(w-right-1,w),height:1-y-inset(h-bottom-1,h))
    }

    func trimmed(_ strength: Int) -> Page {
        guard strength > 0, let stamp = ReaderCache.stamp(id) else { return self }
        let file = ReaderCache.file(id,".trim-\(strength)")
        let rect: CGRect
        if let data = try? Data(contentsOf:file),
           let old = try? JSONDecoder().decode(Bounds.self,from:data), old.stamp == stamp,
           old.rect.width > 0, old.rect.height > 0, CGRect(x:0,y:0,width:1,height:1).contains(old.rect) {
            rect = old.rect
        } else {
            guard !Task.isCancelled, let sample = decode(limit:512) else { return self }
            rect = Self.contentBounds(sample,strength:strength)
            if let bytes = try? JSONEncoder().encode(Bounds(stamp:stamp,rect:rect)) {
                ReaderCache.store(bytes,at:file)
            }
        }
        return Page(id:id,ratio:ratio * rect.width / rect.height,crop:rect)
    }
}

// Normalized offsets keep the visible area inside the decoded page at every zoom.
enum Magnifier {
    static let levels: [CGFloat] = [1.5,2,3,4]
    static func size(ratio: CGFloat, viewport: CGSize, zoom: CGFloat) -> CGSize {
        let height = min(viewport.height,viewport.width/ratio)*zoom
        return CGSize(width:height*ratio,height:height)
    }
    static func offset(_ origin: CGSize, delta: CGSize, ratio: CGFloat, viewport: CGSize, zoom: CGFloat) -> CGSize {
        let image = size(ratio:ratio,viewport:viewport,zoom:zoom)
        func bound(_ value: CGFloat, _ movement: CGFloat, _ extent: CGFloat, _ window: CGFloat) -> CGFloat {
            guard extent > window else { return 0 }
            let limit = (extent-window)/(2*extent)
            return min(limit,max(-limit,value+movement/extent))
        }
        return CGSize(width:bound(origin.width,delta.width,image.width,viewport.width),
                      height:bound(origin.height,delta.height,image.height,viewport.height))
    }
}
