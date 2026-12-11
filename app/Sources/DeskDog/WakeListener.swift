import AVFoundation
import Foundation
import Speech

/// Always-on listening for the wake phrase ("헤이 클로드": the "헤이" keeps everyday talk about Claude from waking it;
/// it also works without the pause). The wake word is spotted by Apple's speech recognition, running only on this
/// Mac, with "헤이 클로드" registered as a known word. If that is not allowed or not available, each
/// spoken chunk is transcribed with whisper instead. "헤이 클로드, 날씨 어때" runs the command at once;
/// "헤이 클로드" alone makes it listen for the next sentence. "헤이 클로바" never counts (the last
/// sound must be 드-like).
/// Listening pauses while DeskDog itself is busy or talking, so it never wakes on its own voice.
@MainActor
final class WakeListener: ObservableObject {
    /// What to say to wake it: "헤이 클로드", or the name the user picked in 설정 (e.g. "클짱이").
    /// Variants below cover common mishearings of "헤이 클로드".
    static var wakeName: String { WakeName.custom ?? "헤이 클로드" }
    private static let devMode = ProcessInfo.processInfo.environment["DESKDOG_DEV"] == "1"
    private static let wakePattern = "(?<![가-힣])(헤이|해이|hey)\\s*,?\\s*(클|크|끌|글)\\s*(로|러|라)\\s*(드|두|더|뜨)(?![가-힣--[아야이가]])|(헤이|해이|hey)\\s*,?\\s*claude"

    /// Lines whisper invents from silence, beeps or noise (TV-caption style).
    private static let noisePattern = "^\\W*(MBC|KBS|SBS|YTN|JTBC)|뉴스\\s*\\S*입니다|시청\\s*해\\s*주셔서|구독\\s*(과|와)?\\s*좋아요|다음\\s*영상에서|^\\W*(감사합니다|고맙습니다)\\W*$"

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "wakeEnabled")
            enabled ? start() : stop()
        }
    }
    @Published private(set) var status = ""

    /// Runs a command sentence (wired to VoiceAssistant).
    var onCommand: (String) -> Void = { _ in }
    /// Board faces / sounds when the wake word alone was heard.
    var onWokeUp: () -> Void = {}
    var onGaveUp: () -> Void = {}

    private let engine = AVAudioEngine()
    private let chunker = SpeechChunker()
    private let spotter = AppleWakeSpotter()
    /// true: Apple speech recognition finds the wake word; false: whisper does.
    private var useApple = false
    private var busy = false
    private var settleTimer: DispatchWorkItem?
    private var running = false
    private var waitingForCommand = false
    private var commandTimeout: DispatchWorkItem?

    init() {
        enabled = UserDefaults.standard.object(forKey: "wakeEnabled") as? Bool ?? true
        chunker.onChunk = { [weak self] samples, voiced in
            Task { @MainActor in self?.handle(samples, voiced: voiced) }
        }
        chunker.onSpeechStart = { [weak self] in
            Task { @MainActor in self?.speechStarted() }
        }
        spotter.onText = { [weak self] alternatives in
            Task { @MainActor in self?.appleHeard(alternatives) }
        }
        spotter.onUnavailable = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.useApple else { return }
                // Fall back to whisper. Turning on Dictation in System Settings and
                // restarting the app brings Apple recognition back.
                print("[wake] Apple recognition not working (\(reason)); using whisper")
                self.useApple = false
                self.updateSpotter()
            }
        }
    }

    /// Apple listens for the wake word only while nothing else is going on.
    private func updateSpotter() {
        spotter.setActive(useApple && running && !busy && !waitingForCommand)
    }

    /// Pause while DeskDog is listening by touch, thinking or talking.
    func setBusy(_ busy: Bool) {
        print("[wake] busy=\(busy)")
        self.busy = busy
        if busy {
            chunker.paused = true
            updateSpotter()
        } else {
            // Short gap so the end of our own voice is not picked up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, !self.busy else { return }
                self.chunker.reset()
                self.chunker.paused = false
                self.updateSpotter()
            }
        }
    }

    func start() {
        guard enabled, !running else { return }
        // Never block the app while macOS shows the microphone permission box:
        // ask in the background and only start listening once it is answered.
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        print("[wake] mic permission: \(auth.rawValue) (0 ask, 1 restricted, 2 denied, 3 allowed)")
        switch auth {
        case .authorized:
            break
        case .notDetermined:
            status = "마이크 허용을 기다리는 중"
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                print("[wake] mic permission answered: \(granted)")
                Task { @MainActor in
                    if granted { self.start() } else { self.status = "마이크 권한이 꺼져 있어요" }
                }
            }
            return
        default:
            status = "마이크 권한이 꺼져 있어요 (시스템 설정 → 개인정보 보호 및 보안 → 마이크)"
            return
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            status = "마이크를 못 찾았어요"
            return
        }
        chunker.prepare(inputFormat: format)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [chunker, spotter] buffer, _ in
            chunker.feed(buffer)
            spotter.feed(buffer)
        }
        do {
            try engine.start()
            running = true
            status = "\"\(Self.wakeName)\" 듣는 중"
            print("[wake] mic started, \(format.sampleRate) Hz, \(format.channelCount) ch")
            chooseEngine()
        } catch {
            status = "마이크를 켜지 못했어요"
            print("[wake] mic start failed: \(error)")
        }
    }

    /// Use Apple speech recognition when it is allowed and works without the internet.
    private func chooseEngine() {
        let decide: (SFSpeechRecognizerAuthorizationStatus) -> Void = { auth in
            Task { @MainActor in
                self.useApple = auth == .authorized && self.spotter.worksOnDevice
                print("[wake] wake word engine: \(self.useApple ? "Apple (on this Mac)" : "whisper")"
                      + " (speech permission \(auth.rawValue): 0 ask, 1 denied, 2 restricted, 3 allowed)")
                self.updateSpotter()
            }
        }
        let auth = SFSpeechRecognizer.authorizationStatus()
        if auth == .notDetermined {
            SFSpeechRecognizer.requestAuthorization(decide)
        } else {
            decide(auth)
        }
    }

    /// The name was changed in 설정: listen for the new one from now on.
    func nameChanged() {
        if running { status = "\"\(Self.wakeName)\" 듣는 중" }
        spotter.restart()   // Apple gets the new name as a known word
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        updateSpotter()
        status = "꺼짐"
    }

    /// Whisper runs one chunk at a time, in the order they were heard.
    private let whisperQueue = DispatchQueue(label: "local.deskdog.wake.whisper")

    private func handle(_ samples: [Float], voiced: Double) {
        let asCommand = waitingForCommand
        if useApple && !asCommand { return }  // Apple is listening for the wake word
        // A click, a knock or the end of our own "tink" is not words: skip it (and keep waiting).
        if voiced < 0.3 { return }
        if asCommand {
            // The answer has arrived: don't give up while it is being written down.
            commandTimeout?.cancel()
            waitingForCommand = false
        }
        print(String(format: "[wake] sound chunk %.1f s (voice %.1f s)%@",
                     Double(samples.count) / 16_000, voiced, asCommand ? " = command" : ""))
        // Each chunk gets its own file, so chunks heard close together never overwrite each other.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskdog-wake-\(UUID().uuidString).wav")
        whisperQueue.async { [weak self] in
            WavFile.write(samples, to: url)
            let text = Self.transcribe(url, biasWake: !asCommand)
            try? FileManager.default.removeItem(at: url)
            DispatchQueue.main.async { self?.decide(text ?? "", asCommand: asCommand) }
        }
    }

    /// Someone started talking while we wait for the command: give them time to finish.
    private func speechStarted() {
        guard waitingForCommand else { return }
        startCommandWait(seconds: 15)
    }

    private func startCommandWait(seconds: Double) {
        commandTimeout?.cancel()
        waitingForCommand = true
        updateSpotter()
        let giveUp = DispatchWorkItem { [weak self] in
            guard let self, self.waitingForCommand else { return }
            self.waitingForCommand = false
            print("[wake] no command, gave up")
            self.onGaveUp()
            self.updateSpotter()
        }
        commandTimeout = giveUp
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: giveUp)
    }

    private func decide(_ text: String, asCommand: Bool) {
        let heard = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Debug only short wake-like phrases (never ordinary conversation).
        if heard.count <= 14, heard.range(of: "모니|머니|moni|money", options: [.regularExpression, .caseInsensitive]) != nil {
            print("[wake] short wake-like text: \(heard)")
        }
        if asCommand {
            // Whisper makes up TV-like lines from beeps and room noise; that is not a command.
            if heard.isEmpty || heard.hasPrefix("[")
                || heard.range(of: Self.noisePattern, options: .regularExpression) != nil {
                print("[wake] noise instead of a command, still listening")
                startCommandWait(seconds: 7)
                return
            }
            print("[wake] command received")
            onCommand(heard)
            updateSpotter()
            return
        }
        if heard.isEmpty || heard.hasPrefix("[") { return }

        let end: String.Index
        if WakeName.custom != nil {
            guard let e = WakeName.end(in: heard) else {
                if Self.devMode, heard.count <= 20 { print("[dev] heard: \(heard)") }
                // Only the length, never the words themselves.
                if heard.count <= 20 { print("[wake] not the name (\(heard.count) letters)") }
                return
            }
            end = e
        } else if let range = heard.range(of: Self.wakePattern, options: [.regularExpression, .caseInsensitive]) {
            end = range.upperBound
        } else if let fuzzy = WakeMatch.find(in: heard) {
            end = fuzzy
        } else {
            // Only how close it came, never the words themselves (except in a developer test run).
            if Self.devMode, heard.count <= 20 { print("[dev] heard: \(heard)") }
            if heard.count <= 20 {
                print(String(format: "[wake] not the wake word (closest %.2f)", WakeMatch.closest(in: heard)))
            }
            return
        }
        wakeHeard(rest: String(heard[end...]))
    }

    /// Apple sometimes drops the last syllable; "헤이 모니" (not 모니터) still counts.
    private static let appleExtra = "(헤이|해이|hey)\\s*,?\\s*(클|크)\\s*로(?![가-힣--[아야이가드두더]])|(헤이|해이|hey)\\s*,?\\s*clau"

    /// Where the wake word ends in Apple's text, if it is there.
    private static func appleWakeEnd(in text: String) -> String.Index? {
        if WakeName.custom != nil { return WakeName.end(in: text) }
        if let end = wakeEnd(in: text) { return end }
        return text.range(of: appleExtra, options: [.regularExpression, .caseInsensitive])?.upperBound
    }

    /// Where the wake word ends in `text`, if it is there.
    private static func wakeEnd(in text: String) -> String.Index? {
        if let range = text.range(of: wakePattern, options: [.regularExpression, .caseInsensitive]) {
            return range.upperBound
        }
        return WakeMatch.find(in: text)
    }

    /// Apple's running guesses of what was said (best first). When one holds the wake word,
    /// wait until the speaker pauses, so "헤이 클로드 몇 시야" arrives whole.
    private func appleHeard(_ alternatives: [String]) {
        if Self.devMode { print("[dev] apple: \(alternatives.prefix(3))") }
        guard useApple, !busy, !waitingForCommand else { return }
        guard let text = alternatives.first(where: { Self.appleWakeEnd(in: $0) != nil }),
              let end = Self.appleWakeEnd(in: text)
        else { return }
        // Apple sometimes repeats a piece of the name after it ("헤이 클로드 클로"): drop it.
        var rest = String(text[end...])
        while WakeName.custom == nil,
              let r = rest.range(of: "^[\\s,.!?]*((헤이|hey)\\s*)?(클|크)\\s*로\\s*[드두]?",
                                 options: [.regularExpression, .caseInsensitive]), !r.isEmpty {
            rest.removeSubrange(r)
        }
        settleTimer?.cancel()
        let fire = DispatchWorkItem { [weak self] in
            guard let self, !self.busy, !self.waitingForCommand else { return }
            self.spotter.restart()  // start fresh so the same words don't wake it twice
            print("[wake] Apple heard the wake word")
            self.wakeHeard(rest: rest)
        }
        settleTimer = fire
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: fire)
    }

    private func wakeHeard(rest command: String) {
        // Whatever comes after the name is the command, e.g. "헤이 클로드 날씨 어때".
        var rest = command
        // Drop a calling particle right after the name ("헤이 클로드야") and stray punctuation.
        rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?~"))
        if let first = rest.first, "아야이가".contains(first) { rest = String(rest.dropFirst()) }
        rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?~"))
        print("[wake] wake word heard, command \(rest.isEmpty ? "follows" : "included")")
        if rest.count >= 2 {
            onCommand(rest)
            updateSpotter()
        } else {
            // Plug the ears during the "tink" (0.56 s), or the beep itself becomes the command.
            chunker.paused = true
            onWokeUp()
            startCommandWait(seconds: 8)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self, self.waitingForCommand else { return }
                self.chunker.reset()
                self.chunker.paused = false
            }
        }
    }

    nonisolated private static func transcribe(_ url: URL, biasWake: Bool) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: VoiceAssistant.whisperPath)
        var args = ["-m", VoiceAssistant.modelPath, "-f", url.path, "-l", "ko", "-nt", "-np"]
        // No --prompt: giving the wake phrase as a hint makes whisper leave it out of the text.
        _ = biasWake
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}

/// Turns the mic stream into short "someone spoke" chunks (16 kHz mono) using loudness.
final class SpeechChunker: @unchecked Sendable {
    /// (16 kHz samples, seconds of actual voice in them)
    var onChunk: ([Float], Double) -> Void = { _, _ in }
    var onSpeechStart: () -> Void = {}
    var paused: Bool {
        get { lock.withLock { _paused } }
        set { lock.withLock { _paused = newValue; if newValue { clear() } } }
    }

    private let lock = NSLock()
    private var _paused = false
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false)!
    private var noiseFloor: Float = 0.005
    private var speech: [Float] = []
    private var preRoll: [Float] = []
    private var inSpeech = false
    private var silentFrames = 0
    private var leadIn = 0   // samples of quiet kept before the voice started

    private let frame = 480                 // 30 ms at 16 kHz
    private let endSilenceFrames = 23       // ~0.7 s of quiet ends a sentence
    private let maxSamples = 16_000 * 10    // never longer than 10 s
    private let minSamples = 16_000 * 4 / 10

    func prepare(inputFormat: AVAudioFormat) {
        converter = AVAudioConverter(from: inputFormat, to: target)
    }

    func reset() { lock.withLock { clear() } }

    private func clear() {
        speech.removeAll()
        preRoll.removeAll()
        inSpeech = false
        silentFrames = 0
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var used = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let ch = out.floatChannelData else { return }
        let samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
        lock.withLock { process(samples) }
    }

    private func process(_ samples: [Float]) {
        if _paused { return }
        var i = 0
        while i + frame <= samples.count {
            let chunk = Array(samples[i..<i + frame])
            i += frame
            let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(frame))
            let loud = rms > max(noiseFloor * 3.5, 0.012)
            if !inSpeech {
                // Slowly learn the room's background noise level.
                noiseFloor = noiseFloor * 0.98 + min(rms, 0.05) * 0.02
                preRoll.append(contentsOf: chunk)
                if preRoll.count > 16_000 / 3 { preRoll.removeFirst(preRoll.count - 16_000 / 3) }
                if loud {
                    inSpeech = true
                    silentFrames = 0
                    speech = preRoll
                    leadIn = max(preRoll.count - frame, 0)
                    onSpeechStart()
                }
            } else {
                speech.append(contentsOf: chunk)
                silentFrames = loud ? 0 : silentFrames + 1
                if silentFrames >= endSilenceFrames || speech.count >= maxSamples {
                    let done = speech
                    let voiced = Double(done.count - leadIn - silentFrames * frame) / 16_000
                    clear()
                    if done.count >= minSamples { onChunk(done, max(voiced, 0)) }
                }
            }
        }
    }
}

enum WavFile {
    /// 16-bit PCM mono WAV at 16 kHz.
    static func write(_ samples: [Float], to url: URL) {
        var data = Data()
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); le(UInt32(36 + bytes))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); le(UInt32(16)); le(UInt16(1)); le(UInt16(1))
        le(UInt32(16_000)); le(UInt32(32_000)); le(UInt16(2)); le(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); le(UInt32(bytes))
        for s in samples { le(Int16(max(-1, min(1, s)) * 32_767)) }
        try? data.write(to: url)
    }
}

/// The name the user picked in 설정 ("클짱이"), and the ways people call it.
/// Nothing set = the original "헤이 클로드" with all its mishearing rules.
enum WakeName {
    static let key = "wakeNameCustom"

    /// Name used when the box is left empty (the product is called 클짱이).
    static let defaultName = "클짱이"

    /// The picked name; an empty box means 클짱이. nil only when the user typed
    /// "클로드" / "헤이 클로드" on purpose (the old built-in wake phrase).
    static var custom: String? {
        let raw = (UserDefaults.standard.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? defaultName : normalize(raw)
    }

    /// "헤이 클짱이" -> "클짱이" (헤이 is always allowed in front anyway);
    /// "", "클로드", "헤이 클로드", "Hey Claude" -> nil (the default).
    static func normalize(_ raw: String) -> String? {
        var name = raw.filter { !$0.isWhitespace && !",.!?~".contains($0) }
        if let r = name.range(of: "^(헤이|해이|hey)", options: [.regularExpression, .caseInsensitive]) {
            name.removeSubrange(r)
        }
        return ["", "클로드", "claude"].contains(name.lowercased()) ? nil : name
    }

    /// The name used in talk ("클짱이"), "클로드" by default.
    static var callName: String { custom ?? "클로드" }

    /// Last syllable has a final consonant (받침): 짱 yes, 이 no.
    static func hasFinal(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value, (0xAC00...0xD7A3).contains(v) else { return false }
        return (v - 0xAC00) % 28 != 0
    }

    /// "클짱이" -> 클짱이, 클짱이야, 클짱아 / "모모" -> 모모, 모모야 / "클짱" -> 클짱, 클짱아, 클짱이야.
    static func forms(of name: String? = custom) -> [String] {
        guard let name, let last = name.last else { return [] }
        var out = [name]
        if hasFinal(last) {
            out += [name + "아", name + "이야", name + "이"]
        } else {
            out.append(name + "야")
        }
        // A nickname ending in 이 after a final consonant ("클짱이") is called with 아 ("클짱아").
        if last == "이", name.count >= 2, hasFinal(name[name.index(name.endIndex, offsetBy: -2)]) {
            out.append(String(name.dropLast()) + "아")
        }
        return Array(Set(out)).sorted { $0.count > $1.count }   // longest first
    }

    /// Where the called name ends in `text` ("헤이" in front is allowed), or nil.
    /// Spaces between syllables are allowed ("클 짱아"); it must not be glued to other words.
    static func end(in text: String, name: String? = custom) -> String.Index? {
        let alts = forms(of: name).map { form in
            form.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s*")
        }
        guard !alts.isEmpty else { return nil }
        let pattern = "(?<![가-힣])((헤이|해이|hey)\\s*,?\\s*)?(" + alts.joined(separator: "|") + ")(?![가-힣])"
        if let exact = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
            return exact.upperBound
        }
        return fuzzyEnd(in: text, name: name)
    }

    /// Small mishearings still count: "클장아", "끌짱아" for 클짱아. Compared by consonants and
    /// vowels; one part may differ (two for long names). Short names (under 7 parts, "모모") must match exactly.
    static func fuzzyEnd(in text: String, name: String? = custom) -> String.Index? {
        let letters = text.indices.filter { WakeMatch.isHangul(text[$0]) }
        guard !letters.isEmpty else { return nil }
        var best: (d: Int, end: String.Index)?
        for form in forms(of: name) {
            let want = Array(form).flatMap(WakeMatch.jamo)
            guard want.count >= 7 else { continue }
            let allowed = want.count >= 12 ? 2 : 1
            let n = form.count
            for start in letters.indices {
                // Must start a word and end one (not "하클짱아", not "클짱이가").
                let first = letters[start]
                if first > text.startIndex, WakeMatch.isHangul(text[text.index(before: first)]) { continue }
                for len in max(1, n - 1)...(n + 1) where start + len <= letters.count {
                    let span = letters[start..<start + len]
                    let after = text.index(after: span.last!)
                    if after < text.endIndex, WakeMatch.isHangul(text[after]) { continue }
                    // At most one space between syllables ("클 짱아"), never across other words.
                    if text.distance(from: span.first!, to: span.last!) > 2 * (len - 1) { continue }
                    let d = WakeMatch.distance(span.flatMap { WakeMatch.jamo(text[$0]) }, want)
                    if d <= allowed, best == nil || d < best!.d { best = (d, after) }
                }
            }
        }
        return best?.end
    }
}

/// Sound-alike matching for the wake word: compares Korean letters by their consonants and
/// vowels, so small mishearings ("헤이 크로드", "해이 클로두") still count as "헤이 클로드".
enum WakeMatch {
    /// (phrase, how many letter-parts may differ)
    static let targets: [(String, Int)] = [("헤이클로드", 2)]

    static func jamo(_ c: Character) -> [String] {
        guard let v = c.unicodeScalars.first?.value, (0xAC00...0xD7A3).contains(v) else {
            return [String(c).lowercased()]
        }
        let i = Int(v - 0xAC00)
        var parts = ["c\(i / 588)", "v\((i % 588) / 28)"]
        if i % 28 != 0 { parts.append("t\(i % 28)") }
        return parts
    }

    static func distance(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    static func isHangul(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0xAC00...0xD7A3).contains(v)
    }

    /// The name must end in a 드-like sound (ㄷ/ㄸ/ㅌ + ㅡ/ㅜ/ㅓ), so "헤이 클로바" never counts.
    static func endsLikePet(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value, (0xAC00...0xD7A3).contains(v) else { return false }
        let i = Int(v - 0xAC00)
        return [3, 4, 16].contains(i / 588) && [18, 13, 4].contains((i % 588) / 28)
    }

    /// How far the closest stretch of `text` is from the wake word (0 = same, 1 = nothing alike).
    static func closest(in text: String) -> Double {
        let letters = Array(text.filter { $0.isLetter })
        guard !letters.isEmpty else { return 1 }
        let want = Array(targets[0].0).flatMap(jamo)
        let n = targets[0].0.count
        var best = 1.0
        for start in 0..<letters.count {
            for len in max(1, n - 2)...(n + 2) where start + len <= letters.count {
                let d = Double(distance(letters[start..<start + len].flatMap(jamo), want)) / Double(want.count)
                best = min(best, d)
            }
        }
        return best
    }

    /// Returns where the wake phrase ends in `text`, or nil.
    static func find(in text: String) -> String.Index? {
        // Letters only (no spaces or punctuation), remembering where each one sits.
        let letters = text.indices.filter { text[$0].isLetter }
        guard !letters.isEmpty else { return nil }
        var best: (score: Double, end: String.Index)?
        for (phrase, allowed) in targets {
            let want = Array(phrase).flatMap(jamo)
            let n = phrase.count
            for start in 0..<letters.count {
                // The name starts a word: "하모니 펫샵" (모 glued to 하) does not count.
                let first = letters[start]
                if first > text.startIndex, isHangul(text[text.index(before: first)]) { continue }
                for len in max(1, n - 2)...(n + 2) where start + len <= letters.count {
                    let got = letters[start..<start + len].flatMap { jamo(text[$0]) }
                    let d = distance(got, want)
                    if d <= allowed, endsLikePet(text[letters[start + len - 1]]) {
                        let score = Double(d) / Double(want.count)
                        if best == nil || score < best!.score {
                            best = (score, text.index(after: letters[start + len - 1]))
                        }
                    }
                }
            }
        }
        return best?.end
    }
}

/// Apple speech recognition (on this Mac only) listening for the wake word.
/// Fed with the same mic buffers as the chunker. A recognition run is restarted every
/// 50 seconds, after each wake word, and after errors, so its text never grows long.
final class AppleWakeSpotter: @unchecked Sendable {
    /// Best guesses of what was said so far in this run (best first).
    var onText: ([String]) -> Void = { _ in }
    /// Apple recognition keeps failing (e.g. Dictation is off in System Settings).
    var onUnavailable: (String) -> Void = { _ in }
    private var failuresInARow = 0

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))
    private let lock = NSLock()
    private var active = false
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var run = 0
    private var startedAt = Date()

    var worksOnDevice: Bool { recognizer?.supportsOnDeviceRecognition == true }

    func setActive(_ on: Bool) {
        let changed = lock.withLock { () -> Bool in
            defer { active = on }
            return active != on
        }
        if changed { restart() }
    }

    /// Ends the current run and, if listening, starts a fresh one.
    func restart() {
        lock.withLock {
            request?.endAudio()
            task?.cancel()
            request = nil
            task = nil
            run += 1
            guard active, let recognizer, recognizer.isAvailable else { return }
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.requiresOnDeviceRecognition = true  // the sound never leaves this Mac
            req.shouldReportPartialResults = true
            req.addsPunctuation = false
            req.contextualStrings = WakeName.custom.map { _ in WakeName.forms() } ?? ["헤이 클로드", "클로드", "Hey Claude"]
            let thisRun = run
            request = req
            startedAt = Date()
            task = recognizer.recognitionTask(with: req) { [weak self] result, error in
                guard let self else { return }
                if let result {
                    self.lock.withLock { self.failuresInARow = 0 }
                    self.onText(result.transcriptions.prefix(5).map(\.formattedString))
                }
                // "No speech detected" (1110) is normal in a quiet room; only quick failures count.
                if let error, (error as NSError).code != 1110 {
                    let failures = self.lock.withLock { () -> Int in
                        guard self.run == thisRun, Date().timeIntervalSince(self.startedAt) < 3 else { return 0 }
                        self.failuresInARow += 1
                        return self.failuresInARow
                    }
                    if failures >= 3 {
                        self.lock.withLock { self.active = false }
                        self.onUnavailable(error.localizedDescription)
                        return
                    }
                }
                if let error, ProcessInfo.processInfo.environment["DESKDOG_DEV"] == "1" {
                    print("[dev] apple error: \(error.localizedDescription)")
                }
                if error != nil || result?.isFinal == true {
                    // Start over, unless a newer run already replaced this one.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        if self.lock.withLock({ self.run == thisRun }) { self.restart() }
                    }
                }
            }
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        let tooOld = lock.withLock { () -> Bool in
            guard active, let request else { return false }
            request.append(buffer)
            return Date().timeIntervalSince(startedAt) > 50
        }
        if tooOld {
            lock.withLock { startedAt = Date() }  // only one restart
            DispatchQueue.main.async { self.restart() }
        }
    }
}
