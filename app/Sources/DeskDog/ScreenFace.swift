import AppKit
import Combine

/// 클짱이's face on the Mac screen: a small window that floats in a corner, so the dog is there
/// without a board too. It shows the same expressions as the board (same commands).
/// Click: start/stop talking. Drag: move it. Right click: hide it.
@MainActor
final class ScreenFace: ObservableObject {
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            enabled ? show() : hide()
        }
    }
    /// The face was clicked (not dragged).
    var onClick: () -> Void = {}

    private static let enabledKey = "screenFaceEnabled"
    private static let originKey = "screenFaceOrigin"
    private static let size = NSSize(width: 152, height: 93)

    private var panel: NSPanel?
    private var view: FaceView?
    private var face = "idle"
    private var images: [String: NSImage] = [:]
    private var bag: [AnyCancellable] = []

    init() {
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    func start(focus: FocusTimer) {
        // The time left, small at the top, while the focus timer runs.
        focus.$remaining.combineLatest(focus.$state).sink { [weak self] left, state in
            self?.view?.setCaption(state == .idle ? "" : FocusTimer.format(left))
        }.store(in: &bag)
        if enabled { show() }
    }

    /// A command meant for the board, e.g. "listening_in>listening_loop".
    func handle(_ command: String) {
        let name: String
        switch command.split(separator: ">").last.map(String.init) ?? command {
        case "CLEAR", "idle_01_loop": name = "idle"
        case "listening_loop": name = "listen"
        case "working_loop": name = "think"
        case "talking_default_loop": name = "talk"
        case "sleeping_loop": name = "sleep"
        case "trophy": name = "happy"
        case "wow": name = "surprised"
        case "turn_off_scroll", "turn_off_tv": name = "shock"
        case let c where c.hasPrefix("UI/timer"): name = "idle"
        default: return
        }
        guard name != face else { return }
        face = name
        view?.setImage(image(name))
    }

    private func image(_ name: String) -> NSImage? {
        if let i = images[name] { return i }
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("faces/\(name).gif"),
              let i = NSImage(contentsOf: url) else { return nil }
        images[name] = i
        return i
    }

    private func show() {
        guard panel == nil else { return }
        guard image("idle") != nil else { return print("[face] no face pictures in the app") }
        let v = FaceView(frame: NSRect(origin: .zero, size: Self.size))
        v.setImage(image(face))
        v.onClick = { [weak self] in self?.onClick() }
        v.onHide = { [weak self] in self?.enabled = false }
        v.onMoved = { [weak self] in
            guard let o = self?.panel?.frame.origin else { return }
            UserDefaults.standard.set([Double(o.x), Double(o.y)], forKey: Self.originKey)
        }
        let p = NSPanel(contentRect: NSRect(origin: Self.startOrigin(), size: Self.size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = v
        p.orderFrontRegardless()
        panel = p
        view = v
        print("[face] shown")
    }

    private func hide() {
        panel?.orderOut(nil)
        panel = nil
        view = nil
        print("[face] hidden")
    }

    /// The place it was dragged to, if that is still on a screen; else the lower right corner.
    private static func startOrigin() -> NSPoint {
        if let o = UserDefaults.standard.array(forKey: originKey) as? [Double], o.count == 2 {
            let r = NSRect(x: o[0], y: o[1], width: size.width, height: size.height)
            if NSScreen.screens.contains(where: { $0.visibleFrame.contains(r) }) { return r.origin }
        }
        let area = NSScreen.screens.first?.visibleFrame ?? .zero
        return NSPoint(x: area.maxX - size.width - 20, y: area.minY + 20)
    }
}

private final class FaceView: NSView {
    var onClick: () -> Void = {}
    var onHide: () -> Void = {}
    var onMoved: () -> Void = {}
    private let picture = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    private var grab: NSPoint?
    private var dragged = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(red: 242/255, green: 190/255, blue: 48/255, alpha: 1).cgColor  // 클짱이 yellow
        layer?.cornerRadius = 20
        layer?.masksToBounds = true
        picture.frame = bounds
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.animates = true
        addSubview(picture)
        caption.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        caption.textColor = NSColor(red: 30/255, green: 22/255, blue: 8/255, alpha: 1)
        caption.alignment = .center
        caption.frame = NSRect(x: 0, y: bounds.height - 19, width: bounds.width, height: 15)
        addSubview(caption)
        toolTip = "누르면 듣기 시작, 한 번 더 누르면 끝. 끌면 옮겨져요."
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("클짱이에게 말하기")
    }

    required init?(coder: NSCoder) { nil }

    func setImage(_ image: NSImage?) { picture.image = image }
    func setCaption(_ text: String) { caption.stringValue = text }

    // The picture must not swallow clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { onClick(); return true }

    override func mouseDown(with event: NSEvent) {
        grab = event.locationInWindow
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab, let window else { return }
        let m = NSEvent.mouseLocation
        let o = NSPoint(x: m.x - grab.x, y: m.y - grab.y)
        if !dragged, hypot(o.x - window.frame.origin.x, o.y - window.frame.origin.y) < 4 { return }
        dragged = true
        window.setFrameOrigin(o)
    }

    override func mouseUp(with event: NSEvent) {
        grab = nil
        dragged ? onMoved() : onClick()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let m = NSMenu()
        let i = NSMenuItem(title: "얼굴 숨기기 (설정에서 다시 켜기)", action: #selector(hideMe), keyEquivalent: "")
        i.target = self
        m.addItem(i)
        return m
    }

    @objc private func hideMe() { onHide() }
}
