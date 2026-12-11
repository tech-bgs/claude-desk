import AVFoundation
import AppKit
import IOKit.pwr_mgt
import Vision

/// "Away guard": only while the owner is away (turned on by voice), the webcam looks for a
/// face that keeps looking at the screen. Pictures are checked in memory and thrown away at
/// once: nothing is saved or sent anywhere.
///
/// Turning on also locks the screen; unlocking it (Touch ID / password) turns the guard off,
/// so the owner coming back is never warned.
@MainActor
final class AwayGuard: NSObject, ObservableObject {
    @Published private(set) var isOn = false
    /// Someone kept looking at the screen long enough: warn them.
    var onLook: () -> Void = {}
    /// The guard turned on or off.
    var onChange: (Bool) -> Void = { _ in }

    /// Time to walk away after turning it on (the owner's own face is ignored meanwhile).
    static let grace: TimeInterval = 8
    /// How long a face must keep looking at the screen before a warning.
    static let lookSeconds: TimeInterval = 2.5
    /// At least this long between two warnings.
    static let cooldown: TimeInterval = 10

    private var session: AVCaptureSession?
    private let queue = DispatchQueue(label: "local.deskdog.awayguard")
    private var reader: FrameReader?
    private var sleepBlock: IOPMAssertionID = 0
    private var startedAt = Date.distantPast
    private var lookingSince: Date?
    private var lastWarn = Date.distantPast
    private var unlockWatch: NSObjectProtocol?

    /// Turns the guard on. Returns a short Korean sentence for the AI (or an error).
    func start(lockScreen: Bool) async -> (ok: Bool, text: String) {
        if isOn { return (true, "이미 자리 비움 감시 중이야.") }
        // Locking the screen needs the Accessibility permission. Without it the Mac would stay open
        // while we say it is locked, so ask for it first.
        if lockScreen && !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            return (false, "화면을 잠그려면 권한이 필요해. 시스템 설정의 손쉬운 사용에서 클짱이를 켜고 다시 말해 줘.")
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if !granted { return (false, "카메라 권한을 허락하지 않아서 못 켰어.") }
        default:
            return (false, "카메라 권한이 없어. 시스템 설정의 개인정보 보호, 카메라에서 클짱이를 켜 줘.")
        }
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera) else {
            return (false, "웹캠을 찾지 못했어.")
        }
        let session = AVCaptureSession()
        session.sessionPreset = .vga640x480
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        let reader = FrameReader { [weak self] looking in
            Task { @MainActor in self?.see(looking) }
        }
        output.setSampleBufferDelegate(reader, queue: queue)
        guard session.canAddInput(input), session.canAddOutput(output) else {
            return (false, "웹캠을 쓸 수 없었어.")
        }
        session.addInput(input)
        session.addOutput(output)
        self.session = session
        self.reader = reader
        queue.async { session.startRunning() }

        // Keep the Mac awake while guarding (the screen itself may go dark).
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "DeskDog away guard" as CFString, &sleepBlock)
        startedAt = Date()
        lookingSince = nil
        lastWarn = .distantPast
        isOn = true
        onChange(true)
        print("[guard] on (camera: \(camera.localizedName))")

        // Unlocking the screen means the owner is back.
        unlockWatch = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                print("[guard] screen unlocked: owner is back")
                self?.stop()
            }
        }
        if lockScreen {
            // Give the spoken reply a moment, then lock (Control-Command-Q).
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isOn else { return }
                Self.lockScreenNow()
            }
        }
        return (true, lockScreen
            ? "자리 비움 감시를 켰어. 화면은 곧 잠기고, 잠금을 풀면 감시가 저절로 꺼져."
            : "자리 비움 감시를 켰어.")
    }

    func stop() {
        guard isOn else { return }
        if let session {
            queue.async { session.stopRunning() }
        }
        session = nil
        reader = nil
        if sleepBlock != 0 {
            IOPMAssertionRelease(sleepBlock)
            sleepBlock = 0
        }
        if let unlockWatch {
            DistributedNotificationCenter.default().removeObserver(unlockWatch)
        }
        unlockWatch = nil
        isOn = false
        onChange(false)
        print("[guard] off")
    }

    /// One checked picture: is someone looking at the screen right now?
    private func see(_ looking: Bool) {
        guard isOn else { return }
        let now = Date()
        guard now.timeIntervalSince(startedAt) > Self.grace else { return }
        guard looking else {
            lookingSince = nil
            return
        }
        let since = lookingSince ?? now
        lookingSince = since
        if now.timeIntervalSince(since) >= Self.lookSeconds, now.timeIntervalSince(lastWarn) >= Self.cooldown {
            lastWarn = now
            lookingSince = nil
            print("[guard] someone is looking at the screen")
            onLook()
        }
    }

    /// Locks the screen the way the user would: Control-Command-Q (needs Accessibility,
    /// which DeskDog already has for clicking).
    static func lockScreenNow() {
        let q: CGKeyCode = 12
        let flags: CGEventFlags = [.maskCommand, .maskControl]
        let down = CGEvent(keyboardEventSource: nil, virtualKey: q, keyDown: true)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: q, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
        print("[guard] screen lock sent")
    }
}

/// Reads webcam frames on a background queue, about 4 a second, and reports whether a face
/// is turned towards the screen. Frames are never kept.
private final class FrameReader: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let report: (Bool) -> Void
    private var lastCheck = Date.distantPast

    init(report: @escaping (Bool) -> Void) {
        self.report = report
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = Date()
        guard now.timeIntervalSince(lastCheck) >= 0.25,
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastCheck = now
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, options: [:])
        try? handler.perform([request])
        let faces = request.results ?? []
        // "Looking at the screen": a face that is not tiny (not someone far away) and is
        // turned towards the camera (head turned less than about 30 degrees).
        let looking = faces.contains { face in
            let yaw = abs(face.yaw?.doubleValue ?? 0)
            return face.boundingBox.width > 0.08 && yaw < 0.5
        }
        report(looking)
    }
}
