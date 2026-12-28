#if os(tvOS)
import SwiftUI
import UIKit



enum RemoteAction {
    case select, double, hold, play, cancelMotion
    case shortcut(ReadingButtons.Action)
    case move(UIPress.PressType, repeating: Bool)
    case drag(CGSize)
}

// Only the focused reading surface listens for presses. Menus use normal system focus.
final class ReadingPad: UIView {
    var send: (RemoteAction) -> Void = { _ in }
    var enabled = true {
        didSet {
            guard enabled != oldValue else { return }
            if !enabled { cancelInput() }
            setNeedsFocusUpdate()
            if enabled { requestReadingFocus() }
        }
    }
    // Only the continuous reader distinguishes a short vertical press from a hold.
    var verticalHold: ((CGFloat) -> Void)?
    var buttons = ReadingButtons()
    var magnified = false

    private func press(_ key:ReadingButtons.Key, fallback:RemoteAction) {
        let action = buttons[key]
        if magnified || action == key.standard { send(fallback) }
        else if action != .off { send(.shortcut(action)) }
    }
    private func arrow(_ type:UIPress.PressType) {
        let key: ReadingButtons.Key
        switch type {
        case .upArrow: key = .up
        case .downArrow: key = .down
        case .leftArrow: key = .left
        default: key = .right
        }
        press(key,fallback:.move(type,repeating:false))
    }
    private func delayed(_ type:UIPress.PressType) -> Bool {
        guard !magnified, type == .leftArrow || type == .rightArrow else { return false }
        let left = type == .leftArrow
        return buttons[left ? .holdLeft : .holdRight] != .rapid || buttons[left ? .left : .right] != .turn
    }
    private var down: UIPress.PressType?
    private var hold: Task<Void,Never>?
    private var single: Task<Void,Never>?
    private var longPress = false
    private var second = false
    override var canBecomeFocused: Bool { enabled }
    override var canBecomeFirstResponder: Bool { enabled }

    func installPan() {
        let pan = UIPanGestureRecognizer(target:self,action:#selector(pan(_:)))
        pan.allowedTouchTypes = [NSNumber(value:UITouch.TouchType.indirect.rawValue)]
        addGestureRecognizer(pan)
    }

    @objc private func pan(_ gesture: UIPanGestureRecognizer) {
        guard enabled, down == nil else { return }
        let delta = gesture.translation(in:self)
        if magnified {
            gesture.setTranslation(.zero,in:self)
            send(.drag(CGSize(width:delta.x*2,height:delta.y*2)))
        } else if gesture.state == .ended && max(abs(delta.x),abs(delta.y)) >= 14 {
            let horizontal = abs(delta.x) > abs(delta.y)
            let direction: UIPress.PressType = horizontal ? (delta.x < 0 ? .leftArrow : .rightArrow)
                : (delta.y < 0 ? .upArrow : .downArrow)
            send(.move(direction,repeating:false))
        }
    }

    func cancelInput() {
        if down == .upArrow || down == .downArrow { verticalHold?(0) }
        hold?.cancel()
        single?.cancel()
        hold = nil
        single = nil
        down = nil
        second = false
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancelInput() }
        else { requestReadingFocus() }
    }

    // Switching from the mounted strip to the magnifier can leave focus on the old view.
    private func requestReadingFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, self.enabled, !self.isFocused,
                  let system = UIFocusSystem.focusSystem(for:self) else { return }
            system.requestFocusUpdate(to:self)
            system.updateFocusIfNeeded()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard enabled, let type = presses.first?.type, begin(type) else {
            super.pressesBegan(presses,with:event)
            return
        }
    }

    func begin(_ type: UIPress.PressType) -> Bool {
        guard [.select,.upArrow,.downArrow,.leftArrow,.rightArrow,.playPause].contains(type) else { return false }
        guard down == nil else { return true }
        down = type
        second = type == .select && single != nil
        single?.cancel()
        single = nil
        longPress = false
        if type == .playPause { press(.play,fallback:.play); return true }
        if let verticalHold, type == .upArrow || type == .downArrow {
            verticalHold(0)
            hold = Task { [weak self] in
                do { try await Task.sleep(for:.milliseconds(320)) } catch { return }
                guard let self, self.down == type, self.enabled else { return }
                self.longPress = true
                verticalHold(type == .upArrow ? -1 : 1)
            }
            return true
        }
        if type != .select && !delayed(type) { arrow(type) }
        hold = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(480)) } catch { return }
            guard self?.down == type else { return }
            if type == .select {
                self?.longPress = true
                self?.press(.hold,fallback:.hold)
            } else if type == .leftArrow || type == .rightArrow || self?.magnified == true {
                if self?.delayed(type) == true {
                    self?.longPress = true
                    guard let binding = self?.buttons[type == .leftArrow ? .holdLeft : .holdRight] else { return }
                    if binding != .rapid {
                        if binding != .off { self?.send(.shortcut(binding)) }
                        return
                    }
                }
                while self?.down == type && !Task.isCancelled {
                    self?.send(.move(type,repeating:true))
                    do { try await Task.sleep(for:.milliseconds(170)) } catch { return }
                }
            }
        }
        return true
    }

    func finish(_ type: UIPress.PressType) {
        guard type == down else { return }
        down = nil
        hold?.cancel()
        if let verticalHold, type == .upArrow || type == .downArrow {
            if longPress { verticalHold(0) }
            else { arrow(type) }
            return
        }
        if delayed(type) {
            if !longPress { arrow(type) }
            return
        }
        guard type == .select, !longPress else { return }
        if second { press(.double,fallback:.double); return }
        single = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(260)) } catch { return }
            self?.single = nil
            self?.press(.single,fallback:.select)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let type = presses.first?.type, type == down else {
            super.pressesEnded(presses,with:event)
            return
        }
        finish(type)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        cancelInput()
        super.pressesCancelled(presses,with:event)
    }
}

struct RemoteSurface: UIViewRepresentable {
    let magnified: Bool
    var buttons = ReadingButtons()
    let send: (RemoteAction) -> Void
    func makeUIView(context:Context) -> ReadingPad {
        let pad = ReadingPad()
        pad.installPan()
        return pad
    }
    func updateUIView(_ pad:ReadingPad,context:Context) {
        pad.send = send
        pad.magnified = magnified
        pad.buttons = buttons
    }
    static func dismantleUIView(_ pad:ReadingPad,coordinator:()) { pad.cancelInput() }
}

@MainActor final class TVPlayback: ObservableObject {
    @Published var running = false
    var minutes = 0
    @Published var deadline: Date?
    @Published var expired = false

    func stop() { if running { running = false } }
    func reset() {
        running = false
        minutes = 0
        deadline = nil
        expired = false
    }
    func expire() {
        reset()
        expired = true
    }
}

struct MagnifiedPage: View {
    let page: Page
    let position: Int
    let zoom: CGFloat
    let offset: CGSize
    let tone: Color
    let hideNumber: Bool
    @State private var showHints = true
    @State private var bitmap: CGImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        GeometryReader { box in
            let size = Magnifier.size(ratio:page.ratio,viewport:box.size,zoom:zoom)
            ZStack {
                Color.black
                if let bitmap {
                    Image(decorative:bitmap,scale:1).resizable().scaledToFit()
                        .frame(width:size.width,height:size.height)
                        .colorMultiply(tone)
                        .offset(x:offset.width*size.width,y:offset.height*size.height)
                } else { ProgressView() }
            }.frame(width:box.size.width,height:box.size.height).clipped()
            .overlay(alignment:.bottom) {
                HStack(spacing:24) {
                    if !hideNumber { Text("第\(position+1)页") }
                    Text("\(Double(zoom).formatted())×").bold().foregroundStyle(.orange)
                    Text("滑动平移    确认切换倍率    返回还原")
                }.font(.caption).padding(.horizontal,26).padding(.vertical,14)
                    .background(.black.opacity(0.78),in:Capsule()).padding(.bottom,20)
                    .opacity(showHints ? 1 : 0)
                    .task(id:zoom) {
                        showHints = true
                        do { try await Task.sleep(for:.seconds(3)) } catch { return }
                        withAnimation { showHints = false }
                    }
            }
            .task(id:page.id) {
                let target = Magnifier.size(ratio:page.ratio,viewport:box.size,zoom:4)
                let cap = sqrt(16_777_216 * max(page.ratio,1/page.ratio))
                let limit = Int(min(8192,cap,max(target.width,target.height)*scale))
                let job = Task.detached { try? await page.fetch(); return page.decode(limit:limit) }
                let result = await withTaskCancellationHandler(operation:{ await job.value },onCancel:{ job.cancel() })
                if !Task.isCancelled { bitmap = result }
            }
        }
    }
}
#endif

#if os(tvOS) || os(iOS)
import SwiftUI
import UIKit

struct TVReader: UIViewControllerRepresentable {
    let pages: [Page]
    let layout: ReadingLayout
    @Binding var index: Int
    let paused: Bool
    let fraction: CGFloat
    let changed: (Int,CGFloat,Bool) -> Void
    let end: () -> Void
    let toggle: () -> Void
    #if os(tvOS)
    var buttons = ReadingButtons()
    var step: TVScrollStep = .standard
    var options = TVScrollOptions()
    var rate: CGFloat = 0
    var remote: (RemoteAction) -> Void = { _ in }
    #endif
    func makeUIViewController(context: Context) -> StripController {
        let controller = StripController()
        controller.pages = pages
        controller.layout = layout
        controller.page = index
        controller.toggle = toggle
        controller.changed = changed
        controller.initialFraction = fraction
        controller.end = end
        return controller
    }
    func updateUIViewController(_ controller: StripController, context: Context) {
        #if os(tvOS)
        // A strip can remain mounted across scene activation and settings changes.
        controller.toggle = toggle
        controller.changed = changed
        controller.end = end
        (controller.view as? ReadingPad)?.buttons = buttons
        controller.scrollStep = step
        controller.options = options
        controller.remote = remote
        controller.autoRate = paused ? 0 : rate
        #endif
        controller.pause(paused)
        if controller.page != index { controller.jump(index) }
    }
}

final class StripController: UIViewController {
    var pages = [Page]()
    var layout = ReadingLayout()
    var page = 0
    var toggle: (() -> Void)?
    var changed: ((Int,CGFloat,Bool) -> Void)?
    var initialFraction: CGFloat = 0
    var end: (() -> Void)?
    private var bottom: Bool { offset >= (frames.last?.maxY ?? 0) - view.bounds.height - 0.5 }
    #if os(tvOS)
    var remote: (RemoteAction) -> Void = { _ in }
    var options = TVScrollOptions()
    private var gaps = [Int:[CGFloat]]()
    private var landing: CGFloat?
    private var origin: CGFloat?
    private let guideLine = UIView()
    private var heldDirection: CGFloat = 0
    var scrollStep = TVScrollStep.standard
    private func scrollByKey(_ direction: CGFloat) {
        let distance = direction * scrollStep.distance(height:view.bounds.height)
        moveStrip(from:offset,delta:distance,friction:options.animation.friction,allowExtension:true)
    }

    private func moveStrip(from start: CGFloat, delta: CGFloat, friction: CGFloat?, allowExtension: Bool) {
        let height = view.bounds.height
        var target = offset + delta
        if options.snap {
            var seams = [CGFloat]()
            for i in visible.keys.sorted() {
                let frame = frames[i]
                seams.append(frame.minY)
                seams.append(frame.maxY)
                for gap in gaps[i] ?? [] { seams.append(frame.minY + gap*frame.height) }
            }
            target = StripLanding.target(from:offset,delta:delta,height:height,
                limit:(frames.last?.maxY ?? 0)-height,seams:seams,allowExtension:allowExtension)
        }
        if let friction, abs(target-offset) > 1 {
            coast((target-offset)*friction,damping:friction)
            origin = start
            landing = target
        } else {
            stop()
            render(target)
            showGuide(from:start)
        }
    }

    private func showGuide(from start: CGFloat) {
        guard options.guide, let y = StripLanding.guide(from:start,to:offset,height:view.bounds.height),
              let frame = frames.first else { return }
        guideLine.layer.removeAllAnimations()
        guideLine.isUserInteractionEnabled = false
        guideLine.backgroundColor = .systemOrange
        guideLine.layer.shadowColor = UIColor.black.cgColor
        guideLine.layer.shadowOpacity = 0.8
        guideLine.layer.shadowOffset = .zero
        guideLine.layer.shadowRadius = 3
        guideLine.frame = CGRect(x:frame.minX,y:y-1,width:frame.width,height:3)
        view.addSubview(guideLine)
        guideLine.alpha = 0.85
        UIView.animate(withDuration:0.45,delay:0.95,options:[.allowUserInteraction]) { self.guideLine.alpha = 0 }
    }
    var autoRate: CGFloat = 0 {
        didSet {
            if autoRate != oldValue {
                stop()
                if autoRate > 0 { coast(0) }
            }
        }
    }
    override func loadView() {
        let pad = ReadingPad()
        pad.clipsToBounds = true
        pad.verticalHold = { [weak self] direction in
            guard let self, !self.paused else { return }
            if self.autoRate > 0 { self.interruptAuto() }
            self.stop()
            if direction != 0 {
                self.heldDirection = direction
                self.startLink()
            }
        }
        pad.send = { [weak self] action in self?.handle(action) }
        view = pad
    }
    private func interruptAuto() {
        autoRate = 0
        remote(.cancelMotion)
    }
    private func handle(_ action: RemoteAction) {
        guard !paused else { return }
        switch action {
        case .select: selectPage()
        case .move(.upArrow,_):
            interruptAuto()
            scrollByKey(-1)
        case .move(.downArrow,let repeating):
            interruptAuto()
            if bottom { stop(); if !repeating { end?() } }
            else { scrollByKey(1) }
        default: stop(); remote(action)
        }
    }
    #else
    private let scrollView = UIScrollView()
    private var beganAtBottom = false
    override func loadView() {
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = true
        scrollView.delegate = self
        view = scrollView
    }
    #endif
    var paused = false
    func pause(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        #if os(tvOS)
        (view as? ReadingPad)?.enabled = !value
        if value { stop(); view.resignFirstResponder() } else { view.becomeFirstResponder() }
        #else
        scrollView.isScrollEnabled = !value
        if value { stop(); resignFirstResponder() } else { becomeFirstResponder() }
        #endif
    }
    func jump(_ i: Int) {
        page = i
        initialFraction = 0
        if frames.indices.contains(i) { position(at:frames[i].minY) }
    }
    private var frames = [CGRect]()
    private var visible = [Int: UIImageView]()
    private var pool = [UIImageView]()
    private var jobs = [Int:Task<Void,Never>]()
    private var failed = Set<Int>()
    private var layoutSize = CGSize.zero
    private var offset: CGFloat = 0
    #if os(tvOS)
    private var speed: CGFloat = 0
    private var damping: CGFloat = 6
    private var link: CADisplayLink?
    #endif
    override var canBecomeFirstResponder: Bool { !paused }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        #if os(iOS)
        view.addGestureRecognizer(UITapGestureRecognizer(target:self,action:#selector(selectPage)))
        #else
        let pan = UIPanGestureRecognizer(target:self, action:#selector(scroll(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        view.addGestureRecognizer(pan)
        #endif
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        #if os(tvOS)
        if !paused { view.becomeFirstResponder() }
        #else
        becomeFirstResponder()
        #endif
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !pages.isEmpty, view.bounds.size != layoutSize, view.bounds.width > 0 else { return }
        layoutSize = view.bounds.size
        let first = frames.isEmpty
        let fraction = first ? initialFraction : (offset - frames[page].minY) / frames[page].height
        for i in visible.keys { recycle(i) }
        let width = layout.available(view.bounds.width,strip:true)
        var y: CGFloat = 0
        frames = pages.map { page in
            let frame = CGRect(x: (view.bounds.width-width)/2, y: y, width: width, height: page.height(at: width))
            y = frame.maxY + CGFloat(layout.gap)
            return frame
        }
        #if os(iOS)
        scrollView.delegate = nil
        scrollView.contentSize = CGSize(width:layoutSize.width,height:frames.last?.maxY ?? 0)
        scrollView.delegate = self
        #endif
        position(at:frames[page].minY + fraction * frames[page].height)
    }

    // Only restores, layout changes and explicit page jumps set the native offset.
    private func position(at target:CGFloat) {
        #if os(iOS)
        let y = min(max(0,target),max(0,scrollView.contentSize.height - scrollView.bounds.height))
        scrollView.delegate = nil
        scrollView.setContentOffset(CGPoint(x:0,y:y),animated:false)
        scrollView.delegate = self
        render(scrollView.contentOffset.y)
        #else
        render(target)
        #endif
    }

    private func render(_ target: CGFloat) {
        let height = view.bounds.height
        offset = max(0, min(target, (frames.last?.maxY ?? 0) - height))
        let i = frames.firstPage(at:offset)
        if i < frames.count {
            page = i
            changed?(i,max(0,offset-frames[i].minY)/frames[i].height,bottom)
        }
        let area = CGRect(x: 0, y: offset-height, width: view.bounds.width, height: height*3)
        let range = frames.visiblePages(in:area)
        for i in visible.keys where !range.contains(i) { recycle(i) }
        for i in range {
            #if os(iOS)
            // UIScrollView moves its bounds, so recycled views use content coordinates.
            let frame = frames[i]
            #else
            let frame = frames[i].offsetBy(dx:0,dy:-offset)
            #endif
            if let image = visible[i] { image.frame = frame; continue }
            let image = pool.popLast() ?? UIImageView()
            image.frame = frame
            visible[i] = image
            view.addSubview(image)
            let item = pages[i]
            #if os(tvOS)
            let preferences = options
            #endif
            let limit = item.pixelLimit(width:frame.width,scale:traitCollection.displayScale)
            jobs[i] = Task { [weak self, weak image] in
                guard !Task.isCancelled else { return }
                #if os(tvOS)
                let job = Task.detached { () -> (CGImage?,[CGFloat]) in
                    try? await item.fetch()
                    guard !Task.isCancelled, let decoded = await StripDecoder.lanes[i % 2].load(item,limit) else { return (nil,[]) }
                    let seams = preferences.snap ? StripLanding.gaps(decoded) : []
                    return (preferences.picture.apply(decoded),seams)
                }
                let (result,seams) = await withTaskCancellationHandler(operation:{ await job.value },onCancel:{ job.cancel() })
                #else
                let job = Task.detached { try? await item.fetch(); return Task.isCancelled ? nil : await StripDecoder.lanes[i % 2].load(item,limit) }
                let result = await withTaskCancellationHandler(operation:{ await job.value },onCancel:{ job.cancel() })
                #endif
                guard !Task.isCancelled, let self, let image, visible[i] === image else { return }
                #if os(tvOS)
                gaps[i] = seams
                #endif
                jobs[i] = nil
                if let result { image.image = UIImage(cgImage:result) }
                else {
                    failed.insert(i)
                    image.image = UIImage(systemName:"arrow.clockwise")
                    image.contentMode = .center
                    image.accessibilityLabel = "按确定重试"
                }
            }
        }
    }

    private func recycle(_ i: Int) {
        jobs.removeValue(forKey:i)?.cancel()
        #if os(tvOS)
        gaps.removeValue(forKey:i)
        #endif
        failed.remove(i)
        guard let image = visible.removeValue(forKey:i) else { return }
        image.removeFromSuperview()
        image.image = nil
        image.contentMode = .scaleToFill
        image.accessibilityLabel = nil
        if pool.count < 6 { pool.append(image) }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        Page.clearBitmaps()
        for i in visible.keys where !visible[i]!.frame.intersects(view.bounds) { recycle(i) }
        pool.removeAll()
    }

    #if os(tvOS)
    @objc private func scroll(_ pan: UIPanGestureRecognizer) {
        guard !paused else { return }
        if pan.state == .began {
            interruptAuto()
            stop()
            origin = offset
        }
        if pan.state == .cancelled || pan.state == .failed { stop(); return }
        if pan.state == .began && bottom && pan.velocity(in:view).y < 0 {
            end?()
            return
        }
        render(offset + options.drag(pan.translation(in:view).y))
        pan.setTranslation(.zero, in: view)
        if pan.state == .ended {
            let speed = options.release(pan.velocity(in:view).y,height:view.bounds.height)
            moveStrip(from:origin ?? offset,delta:speed/TVScrollOptions.touchFriction,
                      friction:TVScrollOptions.touchFriction,allowExtension:false)
        }
    }

    #else
    private func scrollByScreen(_ direction:CGFloat) {
        let limit = max(0,scrollView.contentSize.height - view.bounds.height)
        let y = min(limit,max(0,offset + direction * view.bounds.height * 5/6))
        scrollView.setContentOffset(CGPoint(x:0,y:y),animated:true)
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !paused else { super.pressesBegan(presses, with:event); return }
        switch presses.first?.type {
        case .upArrow: scrollByScreen(-1)
        case .downArrow:
            if bottom { stop(); end?() } else { scrollByScreen(1) }
        case .select:
            selectPage()
        default: super.pressesBegan(presses, with: event)
        }
    }

    #endif
    @objc private func selectPage() {
        guard !paused else { return }
        stop()
        let retry = failed.filter { visible[$0]?.frame.intersects(view.bounds) == true }
        if retry.isEmpty { toggle?() }
        else {
            for i in retry { recycle(i) }
            render(offset)
        }
    }

    #if os(tvOS)
    private func stop() {
        heldDirection = 0
        origin = nil
        landing = nil
        guideLine.layer.removeAllAnimations()
        guideLine.removeFromSuperview()
        link?.invalidate()
        link = nil
    }

    private func coast(_ velocity: CGFloat, damping: CGFloat = 6) {
        self.damping = damping
        stop()
        speed = velocity
        startLink()
    }

    private func startLink() {
        link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func step(_ timer: CADisplayLink) {
        let step = min(0.08,timer.targetTimestamp-timer.timestamp)
        if heldDirection != 0 {
            let previous = offset
            render(offset + heldDirection * options.heldDistance(height:view.bounds.height,seconds:step))
            if previous == offset { stop() }
            return
        }
        if autoRate > 0 {
            render(offset + autoRate * step)
            if bottom { stop(); end?() }
            return
        }
        let decay = exp(-damping * (timer.targetTimestamp - timer.timestamp))
        let old = offset
        render(offset + speed * (1-decay)/damping)
        speed *= decay
        if abs(speed) < 10 || old == offset {
            let start = origin
            if let landing { render(landing) }
            stop()
            if let start { showGuide(from:start) }
        }
    }
    #else
    private func stop() {
        scrollView.setContentOffset(scrollView.contentOffset,animated:false)
    }
    #endif
}

#if os(iOS)
extension StripController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView:UIScrollView) {
        guard !frames.isEmpty, scrollView.bounds.size == layoutSize else { return }
        render(scrollView.contentOffset.y)
    }

    func scrollViewWillBeginDragging(_ scrollView:UIScrollView) {
        beganAtBottom = bottom
    }

    func scrollViewDidEndDragging(_ scrollView:UIScrollView, willDecelerate decelerate:Bool) {
        // A fast flick reaching the last page must not also finish the chapter.
        let limit = max(0,scrollView.contentSize.height - scrollView.bounds.height)
        guard !paused, beganAtBottom, scrollView.contentOffset.y - limit >= 36 else { return }
        end?()
    }
}
#endif
#endif

#if os(tvOS)
import AVFoundation

// Short, nonmusical navigation clicks, mixed with other audio.
@MainActor
final class LibraryClicks {
    static let shared = LibraryClicks()
    private let move = makeClick(duration:0.045, frequency:780)
    private let enter = makeClick(duration:0.085, frequency:510)
    private var last: TimeInterval = 0

    func play(entering: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard entering || now-last > 0.12 else { return }
        last = now
        let player = entering ? enter : move
        player?.currentTime = 0
        player?.play()
    }

    private static func makeClick(duration: Double, frequency: Double) -> AVAudioPlayer? {
        let rate = 44100
        let count = Int(duration * Double(rate))
        var data = Data()
        func tag(_ text: String) { data.append(contentsOf:text.utf8) }
        func number<T: FixedWidthInteger>(_ n:T) {
            withUnsafeBytes(of:n.littleEndian) { data.append(contentsOf:$0) }
        }
        tag("RIFF"); number(UInt32(36 + count*2)); tag("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(rate)); number(UInt32(rate*2)); number(UInt16(2)); number(UInt16(16))
        tag("data"); number(UInt32(count*2))
        for i in 0..<count {
            let t = Double(i)/Double(rate)
            let envelope = min(t*1500,1) * exp(-7*t/duration)
            let phase = 2 * Double.pi * frequency * t
            number(Int16(8200 * envelope * (sin(phase) + 0.33*sin(phase*2.31))))
        }
        let player = try? AVAudioPlayer(data:data)
        player?.prepareToPlay()
        return player
    }

    private init() {
        try? AVAudioSession.sharedInstance().setCategory(.ambient,options:.mixWithOthers)
    }
}
#endif
