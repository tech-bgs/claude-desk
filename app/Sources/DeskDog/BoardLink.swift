import Darwin
import Foundation

/// USB serial link to the desk board (Taby-compatible firmware, 115200 baud, newline commands).
final class SerialPort {
    let path: String
    private(set) var fd: Int32 = -1

    init(path: String) { self.path = path }

    /// Returns nil on success, or the errno on failure.
    func open() -> Int32? {
        fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        if fd < 0 { return errno }
        var t = termios()
        tcgetattr(fd, &t)
        cfmakeraw(&t)
        cfsetspeed(&t, speed_t(B115200))
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)
        t.c_cflag &= ~tcflag_t(HUPCL)
        tcsetattr(fd, TCSANOW, &t)
        // Keep DTR/RTS low so opening the port does not reset the board.
        var bits: Int32 = 0x2 | 0x4  // TIOCM_DTR | TIOCM_RTS
        let tiocmbic: UInt = 0x8004_746B  // TIOCMBIC
        _ = withUnsafeMutablePointer(to: &bits) { ioctl(fd, tiocmbic, $0) }
        return nil
    }

    func send(_ line: String) {
        guard fd >= 0 else { return }
        let bytes = Array((line + "\n").utf8)
        bytes.withUnsafeBufferPointer { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    func readAvailable() -> String {
        guard fd >= 0 else { return "" }
        var buf = [UInt8](repeating: 0, count: 1024)
        var out = [UInt8]()
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return String(decoding: out, as: UTF8.self)
    }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }
}

/// Finds the board among /dev/cu.usbmodem* ports by asking PING and waiting for TABY:PONG,
/// so a Stack-chan plugged into another port is never mistaken for it.
@MainActor
final class BoardLink: ObservableObject {
    enum Status: Equatable {
        case searching
        case connected(String)
        case busy(String)
        case notFound
    }

    @Published private(set) var status: Status = .searching
    /// Every face command, also without a board (the face on the Mac screen follows it).
    var onCommand: (String) -> Void = { _ in }
    /// Called with "tap", "hold_start" or "hold_end" when the screen is touched.
    var onGesture: ((String) -> Void)?
    /// Versions the board reports (INFO), once after each connect.
    struct Info: Equatable {
        let firmware: String
        let assets: String
    }
    @Published private(set) var info: Info?
    var onInfo: ((Info) -> Void)?
    private var port: SerialPort?
    private var lineBuffer = ""
    private var readTimer: Timer?
    private var lastGestureSignal: Int?
    private var lastReply = Date()
    private var lastStateLine = ""

    /// Keep looking for the board every few seconds while it is missing.
    private func retryLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, !self.isConnected else { return }
            if case .searching = self.status { return }
            self.connect()
        }
    }

    var isConnected: Bool {
        if case .connected = status { return true }
        return false
    }

    func connect() {
        disconnect()
        // Developer test only: behave as if no board is plugged in.
        if ProcessInfo.processInfo.environment["DESKDOG_NO_BOARD"] == "1" {
            status = .notFound
            return
        }
        status = .searching
        Task.detached { [weak self] in
            let result = Self.findBoard()
            await MainActor.run { self?.finishConnect(result) }
        }
    }

    private enum FindResult { case found(SerialPort), busy(String), none }

    private func finishConnect(_ result: FindResult) {
        switch result {
        case .found(let p):
            port = p
            status = .connected(p.path)
            // Start from a clean screen (a face can be left over if the app quit mid-sentence).
            p.send("CLEAR")
            p.send("idle_01_loop")
            // Ask which board program and face pack it runs (for the update notice).
            p.send("INFO")
            lastGestureSignal = nil
            lastReply = Date()
            print("[board] connected \(p.path)")
            // The board only answers when asked, so ask for the latest touch gesture often.
            readTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    // While a yes/no question is on screen, ask which button was pressed instead.
                    self.port?.send(self.pendingChoice == nil ? "GESTURE_SIGNAL" : "CHOICE_SIGNAL")
                    self.pollIncoming()
                    // No answer for 3 s: the board rebooted or the cable moved. Find it again.
                    if Date().timeIntervalSince(self.lastReply) > 3 {
                        print("[board] no reply for 3 s, reconnecting")
                        self.connect()
                    }
                }
            }
        case .busy(let path):
            status = .busy(path)
            retryLater()
        case .none:
            status = .notFound
            retryLater()
        }
    }

    nonisolated private static func findBoard() -> FindResult {
        let candidates = ((try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? [])
            .filter { $0.hasPrefix("cu.usbmodem") }
            .sorted()
            .map { "/dev/" + $0 }
        var busyPath: String?
        for path in candidates {
            let p = SerialPort(path: path)
            if let err = p.open() {
                if err == EBUSY { busyPath = path }
                continue
            }
            // The board may reboot when the port opens; keep asking for a few seconds.
            let deadline = Date().addingTimeInterval(6)
            var reply = ""
            while Date() < deadline {
                p.send("PING")
                Thread.sleep(forTimeInterval: 0.5)
                reply += p.readAvailable()
                if reply.contains("TABY:PONG") { return .found(p) }
            }
            p.close()
        }
        if let busyPath { return .busy(busyPath) }
        return .none
    }

    func send(_ command: String) {
        onCommand(command)
        guard let port else { return }
        port.send(command)
    }

    private func pollIncoming() {
        guard let port else { return }
        let text = port.readAvailable()
        if text.isEmpty { return }
        if text.contains("TABY:") { lastReply = Date() }
        // Log face-state changes the board reports (e.g. TABY:OK TALKING), once per change.
        if let r = text.range(of: "TABY:OK [A-Z_]+", options: .regularExpression) {
            let state = String(text[r])
            if state != lastStateLine { lastStateLine = state; print("[board] \(state)") }
        }
        lineBuffer += text
        // Only complete lines matter; logs and replies arrive in chunks.
        while let range = lineBuffer.range(of: "\n") {
            let line = lineBuffer[lineBuffer.startIndex..<range.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            lineBuffer.removeSubrange(lineBuffer.startIndex..<range.upperBound)
            handleLine(line)
        }
    }

    private struct GestureReply: Decodable {
        let signal: Int
        let gesture: String
    }

    // MARK: Yes / no question on the board

    private struct ChoiceReply: Decodable {
        let signal: Int
        let selection: String
    }

    private var pendingChoice: CheckedContinuation<Bool, Never>?
    private var choiceBaseline: Int?
    private var choiceDeadline: Date?

    /// Shows a two-button question (English only: the board's font has no Korean) and waits
    /// up to `seconds` for a tap. YES is the left button. No answer counts as no.
    func askYesNo(_ title: String, subtitle: String = "", seconds: TimeInterval = 20) async -> Bool {
        guard isConnected, pendingChoice == nil else { return false }
        let clean = { (s: String) in
            String(s.uppercased().unicodeScalars.filter { $0.isASCII && $0 != "|" }.prefix(40))
        }
        choiceBaseline = nil
        choiceDeadline = Date().addingTimeInterval(seconds)
        send("UI/choice_2?confirm:\(clean(title))|YES|NO|\(clean(subtitle))")
        return await withCheckedContinuation { cont in pendingChoice = cont }
    }

    private func finishChoice(_ answer: Bool) {
        print("[choice] answer=\(answer)")
        let cont = pendingChoice
        pendingChoice = nil
        choiceDeadline = nil
        lastGestureSignal = nil
        send("CLEAR")
        send("idle_01_loop")
        cont?.resume(returning: answer)
    }

    private func handleChoice(_ line: String) {
        let prefix = "TABY:CHOICE_SIGNAL "
        guard pendingChoice != nil else { return }
        if let deadline = choiceDeadline, Date() > deadline { return finishChoice(false) }
        guard line.hasPrefix(prefix),
              let data = line.dropFirst(prefix.count).data(using: .utf8),
              let reply = try? JSONDecoder().decode(ChoiceReply.self, from: data)
        else { return }
        guard let base = choiceBaseline else {
            choiceBaseline = reply.signal
            return
        }
        guard reply.signal != base else { return }
        switch reply.selection {
        case "choice_1": finishChoice(true)
        case "choice_2": finishChoice(false)
        default: choiceBaseline = reply.signal
        }
    }

    private struct InfoReply: Decodable {
        let firmware_version: String?
        let assets_version: String?
    }

    private func handleLine(_ line: String) {
        let infoPrefix = "TABY:INFO "
        if line.hasPrefix(infoPrefix) {
            if let data = line.dropFirst(infoPrefix.count).data(using: .utf8),
                let reply = try? JSONDecoder().decode(InfoReply.self, from: data)
            {
                let i = Info(firmware: reply.firmware_version ?? "", assets: reply.assets_version ?? "")
                print("[board] firmware \(i.firmware), faces \(i.assets)")
                info = i
                onInfo?(i)
            }
            return
        }
        if pendingChoice != nil { return handleChoice(line) }
        let prefix = "TABY:GESTURE_SIGNAL "
        guard line.hasPrefix(prefix),
              let data = line.dropFirst(prefix.count).data(using: .utf8),
              let reply = try? JSONDecoder().decode(GestureReply.self, from: data)
        else { return }
        defer { lastGestureSignal = reply.signal }
        // The first reply is only a starting point, not a new touch.
        guard let last = lastGestureSignal, reply.signal != last else { return }
        print("[touch] \(reply.gesture)")
        onGesture?(reply.gesture)
    }

    func disconnect() {
        readTimer?.invalidate()
        readTimer = nil
        port?.close()
        port = nil
        // The cable came out during a yes/no question: count it as no instead of waiting forever.
        if pendingChoice != nil { finishChoice(false) }
    }
}
