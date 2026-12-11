import AppKit
import ApplicationServices
import Foundation

/// Runs Claude's computer toolset (computer_toolset_20260801) on this Mac's main display:
/// screenshots, mouse clicks, scrolling and typing.
///
/// Claude's coordinates are pixels of the screenshots we send. Screenshots are made at the
/// display's point size (shrunk if very large), so a coordinate maps to a screen point by
/// dividing by `scale`.
/// Needs two macOS permissions for DeskDog: Screen Recording (screenshots) and
/// Accessibility (clicks and keys).
@MainActor
final class ComputerControl {
    /// Members we don't implement; Claude never sees them.
    static let toolset: [String: Any] = [
        "type": "computer_toolset_20260801",
        "configs": [
            "middle_click": ["enabled": false],
            "left_mouse_down": ["enabled": false],
            "left_mouse_up": ["enabled": false],
            "hold_key": ["enabled": false],
        ],
    ]

    struct Outcome {
        let text: String
        let isError: Bool
        var jpegBase64: String? = nil
    }

    /// Screenshot pixels per screen point (1.0 on a normal laptop screen).
    private var scale: Double = 1
    private var askedForAccessibility = false

    private var displayBounds: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    private func updateScale() {
        let b = displayBounds
        // Long edge at most 1280 px: cheaper screenshots, still sharp enough for buttons.
        scale = min(1, 1280 / max(b.width, b.height))
    }

    func run(_ name: String, _ input: [String: Any]) async -> Outcome {
        updateScale()
        switch name {
        case "screenshot":
            return await screenshot()
        case "zoom":
            return await zoom(input)
        case "cursor_position":
            let p = CGEvent(source: nil)?.location ?? .zero
            return Outcome(text: "[\(Int(p.x * scale)), \(Int(p.y * scale))]", isError: false)
        case "wait":
            let s = min(max(number(input["duration"]) ?? 1, 0), 10)
            try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
            return ok()
        default:
            break
        }

        // Everything below moves the mouse or presses keys.
        guard AXIsProcessTrusted() else {
            if !askedForAccessibility {
                askedForAccessibility = true
                // Shows the macOS box that leads to the Accessibility setting.
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            }
            return Outcome(text: "클릭 권한이 없어. 시스템 설정 → 개인정보 보호 및 보안 → 손쉬운 사용에서 클짱이를 켜야 해.",
                           isError: true)
        }

        let flags = Self.modifierFlags(input["text"] as? String)
        switch name {
        case "left_click", "right_click", "double_click", "triple_click":
            let at = point(input["coordinate"]) ?? currentPoint()
            let button: CGMouseButton = name == "right_click" ? .right : .left
            let count = name == "double_click" ? 2 : name == "triple_click" ? 3 : 1
            click(at, button: button, count: count, flags: flags)
            return ok()

        case "left_click_drag":
            guard let from = point(input["start_coordinate"]), let to = point(input["coordinate"]) else {
                return Outcome(text: "start_coordinate와 coordinate가 필요해", isError: true)
            }
            await drag(from, to, flags: flags)
            return ok()

        case "mouse_move":
            guard let to = point(input["coordinate"]) else { return Outcome(text: "coordinate가 필요해", isError: true) }
            post(mouse: .mouseMoved, at: to, button: .left)
            return ok()

        case "scroll":
            let at = point(input["coordinate"]) ?? currentPoint()
            let amount = Int32(min(max(number(input["scroll_amount"]) ?? 3, 1), 30))
            post(mouse: .mouseMoved, at: at, button: .left)
            let lines = amount * 3
            var dy: Int32 = 0, dx: Int32 = 0
            switch input["scroll_direction"] as? String ?? "down" {
            case "up": dy = lines
            case "left": dx = lines
            case "right": dx = -lines
            default: dy = -lines
            }
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                            wheel1: dy, wheel2: dx, wheel3: 0)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
            return ok()

        case "type":
            let text = input["text"] as? String ?? ""
            guard !text.isEmpty else { return ok() }
            await paste(text)
            return ok()

        case "key":
            let combo = input["text"] as? String ?? ""
            let times = Int(min(max(number(input["repeat"]) ?? 1, 1), 100))
            guard let (code, keyFlags) = Self.parseKey(combo) else {
                return Outcome(text: "모르는 키: \(combo)", isError: true)
            }
            for _ in 0..<times {
                pressKey(code, flags: keyFlags)
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
            return ok()

        default:
            return Outcome(text: "지원하지 않는 동작: \(name)", isError: true)
        }
    }

    private func ok() -> Outcome { Outcome(text: "OK", isError: false) }

    // MARK: Screen

    private func screenshot() async -> Outcome {
        let b = displayBounds
        let w = Int((b.width * scale).rounded()), h = Int((b.height * scale).rounded())
        return await capture(args: ["-m"], width: w, height: h)
    }

    /// A part of the screen at full sharpness, fitted inside the normal screenshot size.
    private func zoom(_ input: [String: Any]) async -> Outcome {
        guard let r = input["region"] as? [Any], r.count == 4,
              let x0 = number(r[0]), let y0 = number(r[1]), let x1 = number(r[2]), let y1 = number(r[3]),
              x1 > x0, y1 > y0
        else { return Outcome(text: "region은 [x0, y0, x1, y1]이어야 해", isError: true) }
        let rect = CGRect(x: x0 / scale, y: y0 / scale, width: (x1 - x0) / scale, height: (y1 - y0) / scale)
        let b = displayBounds
        let fit = min(b.width * scale / rect.width, b.height * scale / rect.height)
        let w = Int(rect.width * fit), h = Int(rect.height * fit)
        let region = "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
        return await capture(args: ["-R", region], width: w, height: h)
    }

    private func capture(args: [String], width: Int, height: Int) async -> Outcome {
        let dir = FileManager.default.temporaryDirectory
        let raw = dir.appendingPathComponent("deskdog-shot.png")
        let small = dir.appendingPathComponent("deskdog-shot.jpg")
        defer {
            try? FileManager.default.removeItem(at: raw)
            try? FileManager.default.removeItem(at: small)
        }
        try? FileManager.default.removeItem(at: raw)
        // -x: no shutter sound.
        guard await Self.runTool("/usr/sbin/screencapture", ["-x"] + args + ["-t", "png", raw.path]),
              FileManager.default.fileExists(atPath: raw.path)
        else {
            return Outcome(text: "화면을 못 찍었어. 시스템 설정 → 개인정보 보호 및 보안 → 화면 및 시스템 오디오 녹음에서 클짱이를 켜야 해.",
                           isError: true)
        }
        // Exact size (sips -z takes height then width) so coordinates line up with the screen.
        _ = await Self.runTool("/usr/bin/sips", ["-z", "\(height)", "\(width)", "-s", "format", "jpeg",
                                                 "-s", "formatOptions", "75", raw.path, "--out", small.path])
        guard let data = try? Data(contentsOf: small) else { return Outcome(text: "찍은 화면을 못 읽었어", isError: true) }
        return Outcome(text: "", isError: false, jpegBase64: data.base64EncodedString())
    }

    static func runTool(_ path: String, _ args: [String]) async -> Bool {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus == 0) }
            do { try p.run() } catch { cont.resume(returning: false) }
        }
    }

    // MARK: Mouse

    private func number(_ v: Any?) -> Double? {
        (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init)
    }

    /// Screenshot pixel [x, y] -> screen point.
    private func point(_ v: Any?) -> CGPoint? {
        guard let a = v as? [Any], a.count == 2, let x = number(a[0]), let y = number(a[1]) else { return nil }
        let b = displayBounds
        return CGPoint(x: min(max(x / scale, 0), b.width - 1) + b.minX,
                       y: min(max(y / scale, 0), b.height - 1) + b.minY)
    }

    private func currentPoint() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func post(mouse type: CGEventType, at p: CGPoint, button: CGMouseButton,
                      clickState: Int64 = 1, flags: CGEventFlags = []) {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clickState)
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }

    private func click(_ p: CGPoint, button: CGMouseButton, count: Int, flags: CGEventFlags) {
        let down: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        let up: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        post(mouse: .mouseMoved, at: p, button: button)
        usleep(40_000)
        for n in 1...count {
            post(mouse: down, at: p, button: button, clickState: Int64(n), flags: flags)
            usleep(20_000)
            post(mouse: up, at: p, button: button, clickState: Int64(n), flags: flags)
            usleep(40_000)
        }
    }

    private func drag(_ from: CGPoint, _ to: CGPoint, flags: CGEventFlags) async {
        post(mouse: .mouseMoved, at: from, button: .left)
        usleep(40_000)
        post(mouse: .leftMouseDown, at: from, button: .left, flags: flags)
        for i in 1...12 {
            let t = Double(i) / 12
            let p = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            post(mouse: .leftMouseDragged, at: p, button: .left, flags: flags)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        post(mouse: .leftMouseUp, at: to, button: .left, flags: flags)
    }

    // MARK: Keyboard

    /// Types by pasting: works for Korean whatever keyboard input mode is on.
    /// The user's clipboard is put back afterwards.
    private func paste(_ text: String) async {
        let pb = NSPasteboard.general
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
        pb.clearContents()
        pb.setString(text, forType: .string)
        pressKey(9, flags: .maskCommand)  // Cmd+V
        try? await Task.sleep(nanoseconds: 400_000_000)
        pb.clearContents()
        let items = saved.map { pairs -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (t, d) in pairs { item.setData(d, forType: t) }
            return item
        }
        if !items.isEmpty { pb.writeObjects(items) }
    }

    private func pressKey(_ code: CGKeyCode, flags: CGEventFlags) {
        let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        usleep(15_000)
        up?.post(tap: .cghidEventTap)
    }

    static func modifierFlags(_ text: String?) -> CGEventFlags {
        var f: CGEventFlags = []
        for part in (text ?? "").lowercased().split(separator: "+") {
            switch part.trimmingCharacters(in: .whitespaces) {
            case "shift": f.insert(.maskShift)
            case "ctrl", "control": f.insert(.maskControl)
            case "alt", "option", "opt": f.insert(.maskAlternate)
            case "super", "cmd", "command", "meta", "win": f.insert(.maskCommand)
            case "fn": f.insert(.maskSecondaryFn)
            default: break
            }
        }
        return f
    }

    /// "cmd+shift+t" -> key code + modifier flags. Names follow xdotool (Return, Tab, Page_Down...).
    static func parseKey(_ combo: String) -> (CGKeyCode, CGEventFlags)? {
        let parts = combo.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, !last.isEmpty else { return nil }
        let flags = modifierFlags(parts.dropLast().joined(separator: "+"))
        guard let code = keyCodes[last.lowercased()] else { return nil }
        // A capital letter alone ("A") means shift.
        if last.count == 1, last.first!.isUppercase { return (code, flags.union(.maskShift)) }
        return (code, flags)
    }

    private static let keyCodes: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "return": 36, "enter": 36, "kp_enter": 76, "tab": 48, "space": 49, " ": 49,
            "escape": 53, "esc": 53, "backspace": 51, "delete": 117, "forwarddelete": 117,
            "home": 115, "end": 119, "page_up": 116, "pageup": 116, "prior": 116,
            "page_down": 121, "pagedown": 121, "next": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
            "f9": 101, "f10": 109, "f11": 103, "f12": 111,
            "minus": 27, "equal": 24, "comma": 43, "period": 47, "slash": 44, "semicolon": 41,
            "apostrophe": 39, "grave": 50, "backslash": 42, "bracketleft": 33, "bracketright": 30,
        ]
        let chars: [(String, CGKeyCode)] = [
            ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8),
            ("v", 9), ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17),
            ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("6", 22), ("5", 23), ("=", 24), ("9", 25),
            ("7", 26), ("-", 27), ("8", 28), ("0", 29), ("]", 30), ("o", 31), ("u", 32), ("[", 33),
            ("i", 34), ("p", 35), ("l", 37), ("j", 38), ("'", 39), ("k", 40), (";", 41), ("\\", 42),
            (",", 43), ("/", 44), ("n", 45), ("m", 46), (".", 47), ("`", 50),
        ]
        for (c, k) in chars { m[c] = k }
        return m
    }()
}
