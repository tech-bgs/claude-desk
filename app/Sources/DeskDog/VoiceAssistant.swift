import AppKit
import AVFoundation
import Foundation

/// Hold the board → record the Mac mic → whisper.cpp turns Korean speech into text → reply out loud.
/// The board shows listening / working / talking faces along the way.
@MainActor
final class VoiceAssistant: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case listening
        case thinking
        case speaking
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var heard: String = ""
    @Published private(set) var replied: String = ""
    @Published private(set) var doing: String = ""
    /// How long each step took last time, e.g. "받아쓰기 1.0초 · AI 3.2초 · 목소리 1.4초".
    @Published private(set) var timing: String = ""
    private var stepStart = Date()
    private var steps: [String] = []
    private let brain: Brain
    private let localBrain: LocalBrain
    /// true: the free AI on this Mac answers. false: Claude over the internet.
    /// The developer's Mac: shows test buttons, voice and photo-edit key fields.
    /// (Turned on with: defaults write local.deskdog.app developerMode -bool YES)
    nonisolated static let developer = UserDefaults.standard.bool(forKey: "developerMode")

    /// 클짱이 always answers with Claude (the user's own key). The free Mac AI is not used (2026-12-03).
    /// Without a key, Brain throws .noKey and 클짱이 says to put a key in.
    let useLocal = false
    /// What the board shows when nothing is being said (e.g. a running focus timer).
    var idleScreen: () -> Void = {}

    /// Where whisper.cpp and its model live: inside the app (so it works on any Mac), else the
    /// developer's copies (Homebrew / downloaded once).
    nonisolated static let whisperPath = bundled("whisper/whisper-cli") ?? "/opt/homebrew/bin/whisper-cli"
    nonisolated static let modelPath = bundled("whisper/ggml-small.bin")
        ?? NSHomeDirectory() + "/taby/models/ggml-small.bin"

    /// Full path of a file in the app's Resources folder, or nil when it is not there.
    nonisolated private static func bundled(_ name: String) -> String? {
        guard let path = Bundle.main.resourceURL?.appendingPathComponent(name).path,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    private let board: BoardLink
    let voiceOut = VoiceOut()
    private var recorder: AVAudioRecorder?
    private let recordingURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("deskdog-voice.wav")

    init(board: BoardLink, tools: MacTools) {
        self.board = board
        self.brain = Brain(tools: tools)
        self.localBrain = LocalBrain(tools: tools)
        super.init()
        brain.onToolUse = { [weak self] name in self?.doing = Self.describe(name) }
        localBrain.onToolUse = { [weak self] name in self?.doing = Self.describe(name) }
        voiceOut.macVoiceOnly = useLocal
        if useLocal { localBrain.warmUp() }
        // Before a YES/NO on the board or the Mac screen, say the question out loud.
        tools.sayQuestion = { [weak self] question in
            guard let self else { return }
            self.board.send("talking_default_loop")
            await withCheckedContinuation { cont in
                self.voiceOut.speak(question) { cont.resume() }
            }
        }
    }

    private static func describe(_ tool: String) -> String {
        switch tool {
        case "web_search": return "검색하는 중"
        case "screenshot", "zoom": return "화면 보는 중"
        case "left_click", "right_click", "double_click", "triple_click", "left_click_drag",
             "mouse_move", "scroll", "type", "key", "wait", "cursor_position": return "화면 조작 중"
        case "ask_permission": return "허락 기다리는 중"
        case "start_focus_timer", "stop_focus_timer": return "타이머 조작"
        case "open_app": return "앱 여는 중"
        case "quit_app": return "앱 끄기 (허락 필요)"
        case "open_url": return "웹페이지 여는 중"
        case "set_volume": return "소리 조절"
        case "read_clipboard", "write_clipboard": return "복사한 글 다루는 중"
        default: return tool
        }
    }

    /// Board gestures: holding starts listening, letting go sends it off.
    func handleGesture(_ gesture: String) {
        print("[voice] gesture=\(gesture) phase=\(phase)")
        switch gesture {
        case "hold_start": startListening()
        case "hold_end": stopListening()
        default: break
        }
    }

    func startListening() {
        guard phase != .listening, phase != .thinking else { return }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                if granted {
                    self.beginRecording()
                } else {
                    self.fail("마이크 권한이 없어요. 시스템 설정 → 개인정보 보호 및 보안 → 마이크에서 클짱이를 켜 주세요.")
                }
            }
        }
    }

    private func beginRecording() {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ]
        do {
            try? FileManager.default.removeItem(at: recordingURL)
            let r = try AVAudioRecorder(url: recordingURL, settings: settings)
            guard r.record() else { return fail("녹음을 시작하지 못했어요.") }
            recorder = r
            heard = ""
            phase = .listening
            board.send("listening_in>listening_loop")
            // Never leave the mic recording if nobody ends it (e.g. the menu was closed).
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, self.recorder === r else { return }
                self.stopListening()
            }
        } catch {
            fail("녹음을 시작하지 못했어요.")
        }
    }

    func stopListening() {
        guard phase == .listening, let r = recorder else { return }
        let seconds = r.currentTime
        r.stop()
        recorder = nil
        if seconds < 0.4 {
            phase = .idle
            idleScreen()
            return
        }
        phase = .thinking
        board.send("working_in>working_loop")
        let url = recordingURL
        steps = []
        stepStart = Date()
        Task.detached {
            let text = Self.transcribe(url)
            await MainActor.run {
                self.mark("받아쓰기")
                self.answer(text)
            }
        }
    }

    nonisolated private static func transcribe(_ url: URL) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: whisperPath)
        p.arguments = ["-m", modelPath, "-f", url.path, "-l", "ko", "-nt", "-np"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func answer(_ text: String?) {
        guard let text else {
            return fail("받아쓰기 프로그램(whisper)을 실행하지 못했어요.")
        }
        guard !text.isEmpty, text != "[BLANK_AUDIO]" else {
            heard = "(못 알아들었어요)"
            return speak("잘 못 들었어요. 다시 말해 주세요.")
        }
        heard = text
        doing = ""
        replied = ""
        guard License.shared.allowed else {
            if case .problem(let why) = License.shared.state, why == License.otherBoardText {
                replied = why
                return speak("처음 등록한 보드가 아니야. 원래 보드를 연결해 줘.")
            }
            replied = "구매 확인을 해 주세요. 메뉴 → 설정 → 정보 → 구매 확인"
            return speak("구매 확인을 먼저 해 줘. 메뉴의 설정에서 주문번호를 넣을 수 있어.")
        }
        // Still the working face while Claude thinks.
        Task {
            do {
                let local = useLocal
                let answer = local ? try await localBrain.reply(to: text) : try await brain.reply(to: text)
                mark(local ? "맥 안 AI" : "AI" + (brain.lastRounds > 1 ? "(\(brain.lastRounds)번 오감)" : ""))
                replied = answer
                speak(answer)
            } catch let e as LocalEngine.EngineError {
                print("[local] error \(e)")
                replied = LocalEngine.installed ? "맥 안 AI를 켜지 못했어요." : "맥 안 AI를 먼저 받아야 해요. 메뉴에서 받기를 눌러 주세요."
                speak(LocalEngine.installed ? "맥 안 AI를 못 켰어. 다시 해 줘." : "먼저 AI를 받아야 해. 메뉴에서 받기를 눌러 줘.")
            } catch Brain.BrainError.noKey {
                replied = "API 키가 없어요. 메뉴에서 키를 넣어 주세요."
                speak("API 키가 아직 없어요. 메뉴에서 키를 넣어 주세요.")
            } catch Brain.BrainError.badKey {
                replied = "API 키가 맞지 않아요(401)."
                speak("API 키가 맞지 않아요. 키를 다시 확인해 주세요.")
            } catch Brain.BrainError.refused {
                replied = "AI가 이 요청은 답하지 않았어요."
                speak("미안해요, 그건 대답하기 어려워요.")
            } catch Brain.BrainError.http(_, let detail) where detail.contains("credit balance") {
                replied = "API 크레딧이 다 떨어졌어요. platform.claude.com → Billing에서 충전해 주세요."
                speak("크레딧이 다 떨어졌어. 충전해 주면 다시 대답할게.")
            } catch Brain.BrainError.http(let code, let detail) {
                replied = "AI 연결 오류 \(code): \(detail)"
                print("[brain] error http \(code): \(detail)")
                speak("AI 연결에 문제가 생겼어요.")
            } catch {
                replied = "AI 연결 오류: \(error.localizedDescription)"
                print("[brain] error \(error)")
                speak("AI 연결에 문제가 생겼어요. 인터넷을 확인해 주세요.")
            }
        }
    }

    /// A sentence that came from the wake word ("헤이 클로드, ...") instead of holding the board.
    func respond(to text: String) {
        print("[voice] respond (phase=\(phase))")
        switch phase {
        case .idle, .failed: break
        default: return
        }
        phase = .thinking
        board.send("working_in>working_loop")
        steps = []
        stepStart = Date()
        answer(text)
    }

    /// Wake word alone: show the listening face and wait for the next sentence.
    func showWokeUp() {
        NSSound(named: "Tink")?.play()
        board.send("listening_in>listening_loop")
    }

    func showGaveUp() {
        idleScreen()
    }

    /// The free AI was just downloaded.
    func localAIReady() { if useLocal { localBrain.warmUp() } }

    /// Frees what the free AI holds (the app is quitting).
    func shutDown() { localBrain.stop() }

    func resetConversation() {
        brain.reset()
        localBrain.reset()
        heard = ""
        replied = ""
    }

    private func mark(_ name: String) {
        let seconds = Date().timeIntervalSince(stepStart)
        steps.append(String(format: "%@ %.1f초", name, seconds))
        stepStart = Date()
        timing = steps.joined(separator: " · ")
        print("[timing] \(timing)")
    }

    private func speak(_ sentence: String) {
        phase = .speaking
        board.send("talking_default_loop")
        stepStart = Date()
        voiceOut.speak(sentence, started: { [weak self] in self?.mark("목소리 준비") }) { [weak self] in
            guard let self else { return }
            self.phase = .idle
            self.idleScreen()
        }
    }

    private func fail(_ message: String) {
        recorder?.stop()
        recorder = nil
        phase = .failed(message)
        idleScreen()
    }
}
