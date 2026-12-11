import AVFoundation
import Foundation

/// Speaks replies. Uses the Google HD voice when switched on with a key, else ElevenLabs when its key
/// and a voice are set, otherwise the Mac voice.
@MainActor
final class VoiceOut: NSObject, ObservableObject, AVAudioPlayerDelegate {
    struct Voice: Identifiable, Hashable, Decodable {
        let voice_id: String
        let name: String
        var id: String { voice_id }
    }

    @Published private(set) var voices: [Voice] = []
    @Published var selectedVoiceID: String {
        didSet { UserDefaults.standard.set(selectedVoiceID, forKey: "elevenVoiceID") }
    }
    @Published private(set) var lastError: String = ""

    /// Multilingual model: handles Korean well.
    private let modelID = "eleven_multilingual_v2"
    private var player: AVAudioPlayer?
    private var finished: (() -> Void)?

    override init() {
        selectedVoiceID = UserDefaults.standard.string(forKey: "elevenVoiceID") ?? ""
        googleVoice = UserDefaults.standard.string(forKey: "googleVoiceName") ?? ""
        googleOn = UserDefaults.standard.object(forKey: "googleVoiceOn") as? Bool ?? true
        super.init()
    }

    /// true with the free AI on this Mac: nothing leaves the Mac, so the Mac voice speaks.
    var macVoiceOnly = false

    var usesElevenLabs: Bool { !macVoiceOnly && KeyStore.load(.elevenLabs) != nil && !selectedVoiceID.isEmpty }

    // MARK: Google Cloud Text-to-Speech (Chirp 3 HD)

    @Published private(set) var googleVoices: [String] = []
    @Published var googleVoice: String {
        didSet { UserDefaults.standard.set(googleVoice, forKey: "googleVoiceName") }
    }
    /// Switch to try the Google voice against ElevenLabs / the Mac voice.
    @Published var googleOn: Bool {
        didSet { UserDefaults.standard.set(googleOn, forKey: "googleVoiceOn") }
    }

    var usesGoogle: Bool {
        !macVoiceOnly && googleOn && KeyStore.load(.googleTTS) != nil && !googleVoice.isEmpty
    }

    /// Korean Chirp 3 HD voices the key can use.
    func loadGoogleVoices() {
        guard let key = KeyStore.load(.googleTTS) else { googleVoices = []; return }
        Task {
            struct Reply: Decodable {
                struct V: Decodable { let name: String }
                let voices: [V]?
            }
            var request = URLRequest(url: URL(string: "https://texttospeech.googleapis.com/v1/voices?languageCode=ko-KR")!)
            request.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else {
                    print("[voice-out] Google voices \(status): \(String(decoding: data.prefix(300), as: UTF8.self))")
                    lastError = Self.googleProblem(status: status, data: data)
                    return
                }
                googleVoices = (try JSONDecoder().decode(Reply.self, from: data).voices ?? [])
                    .map(\.name).filter { $0.contains("Chirp3-HD") }.sorted()
                lastError = googleVoices.isEmpty ? "구글: 한국어 HD 목소리를 못 찾았어요" : ""
                if !googleVoices.contains(googleVoice), let first = googleVoices.first { googleVoice = first }
            } catch {
                lastError = "구글 연결 오류: \(error.localizedDescription)"
            }
        }
    }

    /// Turns Google's error reply into one plain Korean line saying what to fix.
    /// The step numbers match the links under the Google key box in settings.
    static func googleProblem(status: Int, data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        if text.contains("API_KEY_INVALID") {
            return "구글 키가 틀렸어요. 키를 처음부터 끝까지 다시 복사해서 넣어 주세요."
        }
        if text.contains("SERVICE_DISABLED") {
            return "음성 기능이 아직 꺼져 있어요. 아래 ② '음성 기능 켜기'에서 '사용'을 눌러 주세요. 켜진 뒤 몇 분 걸릴 수 있어요."
        }
        if text.contains("BILLING_DISABLED") {
            return "구글에 결제 카드가 연결되지 않았어요. 아래 ① '카드 등록'을 해 주세요. 한 달 100만 자까지는 돈이 안 나가요."
        }
        if status == 403 {
            return "이 키는 음성 기능을 못 쓰게 막혀 있어요. 아래 ③ '키 만들기' 화면에서 키 이름을 누르고, 'API 제한사항'에 Cloud Text-to-Speech API를 체크한 뒤 저장해 주세요."
        }
        if status == 429 {
            return "구글 사용량이 잠깐 너무 많아요. 조금 있다가 다시 말해 주세요."
        }
        return "구글 목소리 오류(\(status))예요. 잠시 뒤 다시 해 보고, 계속되면 문의해 주세요."
    }

    /// Returns MP3 bytes, or nil after noting the problem in lastError.
    private func googleSpeech(_ sentence: String, key: String) async -> Data? {
        var request = URLRequest(url: URL(string: "https://texttospeech.googleapis.com/v1/text:synthesize")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let body: [String: Any] = [
            "input": ["text": sentence],
            "voice": ["languageCode": "ko-KR", "name": googleVoice],
            "audioConfig": ["audioEncoding": "MP3"],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let t0 = Date()
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            print(String(format: "[voice-out] Google %d, %.1f s, %d chars, %@", status,
                         Date().timeIntervalSince(t0), sentence.count, googleVoice))
            guard status == 200 else {
                print("[voice-out] Google error body: \(String(decoding: data.prefix(300), as: UTF8.self))")
                lastError = Self.googleProblem(status: status, data: data)
                return nil
            }
            struct Reply: Decodable { let audioContent: String }
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            return Data(base64Encoded: reply.audioContent)
        } catch {
            lastError = "구글 연결 오류: \(error.localizedDescription)"
            return nil
        }
    }

    private func speakWithGoogle(_ sentence: String, key: String, started: @escaping () -> Void,
                                 done: @escaping () -> Void) {
        Task {
            guard let data = await googleSpeech(sentence, key: key), let p = try? AVAudioPlayer(data: data) else {
                started()
                return speakWithMac(sentence, done: done)
            }
            p.delegate = self
            player = p
            finished = done
            lastError = ""
            started()
            p.play()
        }
    }

    func loadVoices() {
        guard let key = KeyStore.load(.elevenLabs) else { voices = []; return }
        Task {
            struct Reply: Decodable { let voices: [Voice] }
            var problems: [String] = []
            // Newer list endpoint first, then the older one.
            for address in ["https://api.elevenlabs.io/v2/voices?page_size=100",
                            "https://api.elevenlabs.io/v1/voices"] {
                var request = URLRequest(url: URL(string: address)!)
                request.setValue(key, forHTTPHeaderField: "xi-api-key")
                do {
                    let (data, response) = try await URLSession.shared.data(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        problems.append("\(status) \(String(decoding: data.prefix(160), as: UTF8.self))")
                        continue
                    }
                    voices = try JSONDecoder().decode(Reply.self, from: data).voices
                        .sorted { $0.name < $1.name }
                    lastError = ""
                    if selectedVoiceID.isEmpty, let first = voices.first { selectedVoiceID = first.voice_id }
                    return
                } catch {
                    problems.append(error.localizedDescription)
                }
            }
            let message = "ElevenLabs 목소리 목록 오류: " + problems.joined(separator: " / ")
            print("[voice-out] \(message)")
            // A voice ID typed in by hand still speaks fine without the list,
            // so only show the red text when there is no voice to use at all.
            lastError = selectedVoiceID.isEmpty ? message : ""
        }
    }

    /// Speaks the sentence and calls `done` when the sound has finished.
    func speak(_ sentence: String, started: @escaping () -> Void = {}, done: @escaping () -> Void) {
        if usesGoogle, let key = KeyStore.load(.googleTTS) {
            return speakWithGoogle(sentence, key: key, started: started, done: done)
        }
        guard usesElevenLabs, let key = KeyStore.load(.elevenLabs) else {
            started()
            return speakWithMac(sentence, done: done)
        }
        var comps = URLComponents(string: "https://api.elevenlabs.io/v1/text-to-speech/\(selectedVoiceID)")!
        comps.queryItems = [URLQueryItem(name: "output_format", value: "mp3_22050_32")]
        var request = URLRequest(url: comps.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "accept")
        let body: [String: Any] = ["text": sentence, "model_id": modelID]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        Task {
            do {
                let t0 = Date()
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                print(String(format: "[voice-out] ElevenLabs %d, %.1f s, %d bytes, %d chars", status,
                             Date().timeIntervalSince(t0), data.count, sentence.count))
                guard status == 200 else {
                    print("[voice-out] ElevenLabs error body: \(String(decoding: data.prefix(200), as: UTF8.self))")
                    lastError = "ElevenLabs 오류 \(status): \(String(decoding: data.prefix(200), as: UTF8.self))"
                    started()
                    return speakWithMac(sentence, done: done)
                }
                let p = try AVAudioPlayer(data: data)
                p.delegate = self
                player = p
                finished = done
                lastError = ""
                started()
                p.play()
            } catch {
                lastError = "ElevenLabs 연결 오류: \(error.localizedDescription)"
                started()
                speakWithMac(sentence, done: done)
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.player = nil
            let done = self.finished
            self.finished = nil
            done?()
        }
    }

    private func speakWithMac(_ sentence: String, done: @escaping () -> Void) {
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-v", "Yuna", sentence]
            try? p.run()
            p.waitUntilExit()
            await MainActor.run { done() }
        }
    }
}
