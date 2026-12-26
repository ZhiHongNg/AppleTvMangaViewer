#if os(tvOS)
import SwiftUI
import UIKit

struct TVReader: UIViewControllerRepresentable {
    let pages: [Page]
    @Binding var index: Int
    let paused: Bool
    let toggle: () -> Void
    func makeUIViewController(context: Context) -> StripController {
        let controller = StripController()
        controller.pages = pages
        controller.page = index
        controller.toggle = toggle
        controller.changed = { index = $0 }
        return controller
    }
    func updateUIViewController(_ controller: StripController, context: Context) {
        controller.pause(paused)
        if controller.page != index { controller.jump(index) }
    }
}

final class StripController: UIViewController {
    var pages = [Page]()
    var page = 0
    var toggle: (() -> Void)?
    var changed: ((Int) -> Void)?
    var paused = false
    func pause(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        if value { stop(); resignFirstResponder() } else { becomeFirstResponder() }
    }
    func jump(_ i: Int) {
        page = i
        if frames.indices.contains(i) { render(frames[i].minY) }
    }
    private var frames = [CGRect]()
    private var visible = [Int: UIImageView]()
    private var offset: CGFloat = 0
    private var speed: CGFloat = 0
    private var damping: CGFloat = 6
    private var link: CADisplayLink?
    override var canBecomeFirstResponder: Bool { !paused }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let pan = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        view.addGestureRecognizer(pan)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let first = frames.isEmpty
        let width = view.bounds.width * 0.66
        var y: CGFloat = 0
        frames = pages.map { page in
            let frame = CGRect(x: (view.bounds.width-width)/2, y: y, width: width, height: page.height(at: width))
            y = frame.maxY
            return frame
        }
        render(first ? frames[page].minY : offset)
    }

    private func render(_ target: CGFloat) {
        let height = view.bounds.height
        offset = max(0, min(target, (frames.last?.maxY ?? 0) - height))
        if let i = frames.firstIndex(where: { $0.maxY > offset + 1 }), i != page {
            page = i
            changed?(i)
        }
        let area = CGRect(x: 0, y: offset-height, width: view.bounds.width, height: height*3)
        for (i, frame) in frames.enumerated() {
            guard frame.intersects(area) else {
                visible.removeValue(forKey: i)?.removeFromSuperview()
                continue
            }
            let image = visible[i] ?? UIImageView()
            image.frame = frame.offsetBy(dx: 0, dy: -offset)
            if visible[i] == nil {
                visible[i] = image
                view.addSubview(image)
                let page = pages[i]
                Task { [weak image] in
                    let result = await Task.detached { page.decode() }.value
                    image?.image = result.map { UIImage(cgImage: $0) } ?? UIImage(systemName: "photo")
                }
            }
        }
    }

    @objc private func scroll(_ pan: UIPanGestureRecognizer) {
        guard !paused else { return }
        stop()
        render(offset - pan.translation(in: view).y * 1.65)
        pan.setTranslation(.zero, in: view)
        if pan.state == .ended {
            // Integrated distance = initial speed / damping. Cap only touch inertia.
            let friction: CGFloat = 10
            let limit = view.bounds.height * 0.28 * friction
            let velocity = -pan.velocity(in: view).y * 1.4
            if abs(velocity) > 65 {
                coast(min(limit,max(-limit,velocity)), damping:friction)
            }
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !paused else { super.pressesBegan(presses, with:event); return }
        switch presses.first?.type {
        case .upArrow: coast(-view.bounds.height * 5)
        case .downArrow: coast(view.bounds.height * 5)
        case .select: stop(); toggle?()
        default: super.pressesBegan(presses, with: event)
        }
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }

    private func coast(_ velocity: CGFloat, damping: CGFloat = 6) {
        self.damping = damping
        stop()
        speed = velocity
        link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func step(_ timer: CADisplayLink) {
        let decay = exp(-damping * (timer.targetTimestamp - timer.timestamp))
        let old = offset
        render(offset + speed * (1-decay)/damping)
        speed *= decay
        if abs(speed) < 10 || old == offset { stop() }
    }
}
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
