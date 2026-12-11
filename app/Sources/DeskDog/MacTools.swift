import AVFoundation
import AppKit
import Foundation

/// Things the AI may do on this Mac. Each tool is small and specific; there is no free shell access.
/// Anything hard to undo asks for a YES first: on the board, or on the Mac screen without one.
@MainActor
final class MacTools {
    private let board: BoardLink
    private let focus: FocusTimer
    private let macApproval = MacApproval()
    /// Says a short question out loud before the YES/NO appears.
    var sayQuestion: (String) async -> Void = { _ in }
    /// Webcam watch while the user is away (set by the app).
    var awayGuard: AwayGuard?
    /// Reminders and habits (set by the app).
    var reminders: Reminders?

    init(board: BoardLink, focus: FocusTimer) {
        self.board = board
        self.focus = focus
    }

    // MARK: Tool definitions sent to Claude

    private static func tool(_ name: String, _ description: String,
                             _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "strict": true,
            "input_schema": [
                "type": "object",
                "properties": properties,
                "required": required,
                "additionalProperties": false,
            ] as [String: Any],
        ]
    }

    static let definitions: [[String: Any]] = [
        tool("get_current_time", "지금 날짜와 시간(한국 시간)을 알려준다."),
        tool("sing_song", "클짱이가 직접 노래를 부른다. '크리스마스 캐럴 불러봐', '크리스마스 캐롤 불러줘', '캐럴 한 곡 해봐', '노래 불러봐', '노래해 줘', '징글벨 불러줘'처럼 클짱이에게 노래를 부르라고 하면 다른 도구(앱 열기, 화면 조작, 유튜브)를 쓰지 말고 바로 이 도구를 써. 크리스마스 캐럴을 부르라고 하면 song은 '징글벨'. 맥 스피커로 노래가 나오고 보드 얼굴도 같이 부른다. 앱에 들어 있는 곡만 부를 수 있다(지금은 징글벨, 12월 한정). 노래가 다 끝나야 결과가 온다. 부르기 전에 길게 말하지 마.",
             ["song": ["type": "string", "description": "곡 이름 일부(예: '징글벨'). 정하지 않았으면 빈 문자열."]], required: ["song"]),
        tool("ask_permission", "되돌리기 어려운 화면 조작(메시지·메일 보내기, 글 올리기, 결제·구매, 삭제, 설정 바꾸기, 파일 덮어쓰기) 직전에 사용자 허락을 받는다. 질문을 소리로 말하고 보드나 맥 화면에 YES/NO가 뜬다. 결과가 NO면 그 동작을 하지 않는다.",
             ["question": ["type": "string", "description": "소리로 물을 짧은 한국어 반말 질문. 예: '엄마한테 이 메시지 보낼까?'"],
              "label": ["type": "string", "description": "보드에 보일 아주 짧은 영어 대문자 설명(20자 이내). 예: SEND MESSAGE"]],
             required: ["question", "label"]),
        tool("start_focus_timer", "집중 타이머를 시작한다. 보드나 맥 메뉴 막대에 남은 시간이 보이고, 집중하는 동안 유튜브·넷플릭스·인스타·X·틱톡·트위치·페이스북·레딧 탭을 자동으로 닫는다(유튜브 스튜디오는 허용).",
             ["minutes": ["type": "integer", "description": "1~180분"]], required: ["minutes"]),
        tool("stop_focus_timer", "돌고 있는 집중 타이머를 멈춘다."),
        tool("list_installed_apps", "이 맥에 설치된 앱 이름 목록을 준다. 앱 이름이 확실하지 않을 때 먼저 쓴다."),
        tool("open_app", "앱을 연다. name은 맥의 실제 앱 이름(예: Google Chrome, KakaoTalk, Microsoft Excel).",
             ["name": ["type": "string"]], required: ["name"]),
        tool("quit_app", "앱을 종료한다. 저장 안 된 작업이 있을 수 있어서 이 도구가 스스로 사용자 허락을 받은 뒤에만 실행된다. 먼저 ask_permission을 부르지 마.",
             ["name": ["type": "string"]], required: ["name"]),
        tool("open_url", "기본 브라우저로 웹 주소를 연다. http 또는 https 주소만.",
             ["url": ["type": "string"]], required: ["url"]),
        tool("set_volume", "맥 소리 크기를 0~100으로 맞춘다.",
             ["percent": ["type": "integer"]], required: ["percent"]),
        tool("start_away_guard", "사용자가 자리를 비운다고 하면(예: '자리 비울게', '화장실 갔다 올게', '잠깐 나갔다 올게') 켠다. 화면을 잠그고, 그동안 웹캠으로 누가 화면을 2~3초 넘게 쳐다보면 소리로 경고한다. 사용자가 돌아와서 화면 잠금을 풀면 저절로 꺼진다. 사진은 저장하지 않는다. 사용자가 자리를 비운다고 말할 때마다 반드시 이 도구를 다시 호출해. 앞의 대화에서 켰더라도 그 사이에 꺼졌을 수 있어. 이미 켜져 있으면 도구가 알려 준다."),
        tool("stop_away_guard", "자리 비움 감시를 끈다(사용자가 돌아왔다거나 끄라고 할 때)."),
        tool("edit_photo", "사진을 말로 시킨 대로 편집한다(세계 1위 사진 편집 AI). 색 바꾸기, 배경 바꾸기·지우기, 사람·물건 넣기·빼기, 사진 속 글자 바꾸기, 시간대·날씨·분위기 바꾸기, 화질 살리기 등. Finder에서 선택한 사진(없으면 복사해 둔 사진)을 편집해 원본 옆에 새 파일로 저장하고 연다. 원본은 그대로다. 한 장에 약 50원. 사진 편집을 시키면 못 한다고 하지 말고 이 도구를 써.",
             ["instruction": ["type": "string", "description": "편집 지시를 영어 한 문장으로. 사용자 말을 빠짐없이 그대로 옮기고, 바꿀 대상을 색·위치로 정확히 짚어. 나머지는 그대로 두라고 덧붙여. 예: 'Change the sky to a clear sunset and keep everything else the same.'"],
              "transparent_background": ["type": "boolean", "description": "배경을 지워 투명하게 만들 때만 true"]],
             required: ["instruction", "transparent_background"]),
        tool("add_reminder", "알림을 예약한다. 그 시간이 되면 클짱이가 소리로 말하고 보드에 표정이 뜬다. '30분 뒤에 알려줘'는 in_minutes, '3시에 회의 알려줘'는 at_time, '매일 아침 9시에 약 먹으라고 해줘'는 daily. 맥이 켜져 있고 클짱이 앱이 돌고 있어야 울린다.",
             ["text": ["type": "string", "description": "그 시간에 소리로 말할 짧은 한국어 반말 문장. 예: '회의 10분 전이야.', '약 먹을 시간이야.'"],
              "mode": ["type": "string", "enum": ["in_minutes", "at_time", "daily"]],
              "minutes": ["type": "integer", "description": "in_minutes일 때 몇 분 뒤(1~1440). 아니면 0."],
              "hour": ["type": "integer", "description": "at_time, daily일 때 24시간제 시(0~23). 오전·오후 말이 없으면 지금 이후 가장 가까운 시간으로 정해. in_minutes면 0."],
              "minute": ["type": "integer", "description": "at_time, daily일 때 분(0~59). in_minutes면 0."]],
             required: ["text", "mode", "minutes", "hour", "minute"]),
        tool("add_habit", "정해진 간격마다 반복해서 알려 주는 습관을 만든다. 예: '1시간마다 물 마시라고 해줘', '50분마다 스트레칭하라고 해줘'. 같은 습관을 다시 만들면 간격이 바뀐다.",
             ["name": ["type": "string", "description": "습관 이름(짧게). 예: '물 마시기', '스트레칭'"],
              "text": ["type": "string", "description": "알릴 때 소리로 말할 짧은 반말. 끝에 했으면 말해 달라고 붙여. 예: '물 마실 시간이야. 마시면 말해 줘.'"],
              "every_minutes": ["type": "integer", "description": "몇 분마다(10~720)"]],
             required: ["name", "text", "every_minutes"]),
        tool("log_habit_done", "사용자가 습관을 했다고 하면 기록한다. 예: 알림 뒤에 '마셨어', '했어', '스트레칭했어'. 습관 이름을 모르겠으면 빈 문자열로 주면 방금 알린 습관으로 기록된다.",
             ["habit": ["type": "string", "description": "습관 이름 또는 빈 문자열"]], required: ["habit"]),
        tool("list_reminders", "예약된 알림·반복 습관 목록과, 습관별 오늘·최근 7일 한 횟수를 준다. '알림 뭐 있어?', '오늘 물 몇 번 마셨어?' 같은 질문에 쓴다."),
        tool("remove_reminder", "알림이나 습관을 지운다. query는 지울 알림의 내용이나 습관 이름 일부. '알림 다 지워'처럼 모두 지우라고 분명히 말했을 때만 빈 문자열.",
             ["query": ["type": "string"]], required: ["query"]),
        tool("read_clipboard", "사용자가 복사해 둔 글을 읽는다."),
        tool("write_clipboard", "글을 복사해 둔다. 사용자는 바로 붙여넣기 할 수 있다.",
             ["text": ["type": "string"]], required: ["text"]),
    ]

    // MARK: Running a tool

    struct Result {
        let text: String
        let isError: Bool
        /// JPEG picture (base64) handed back to Claude, e.g. a screenshot.
        var jpegBase64: String? = nil
        static func ok(_ t: String) -> Result { Result(text: t, isError: false) }
        static func fail(_ t: String) -> Result { Result(text: t, isError: true) }
    }

    /// Asks out loud, then waits for YES/NO on the board, or on the Mac screen when no board is there.
    private func approve(_ question: String, boardTitle: String, boardSubtitle: String) async -> Bool {
        await sayQuestion(question + " 화면에서 눌러 줘.")
        if board.isConnected { return await board.askYesNo(boardTitle, subtitle: boardSubtitle) }
        return await macApproval.ask(question)
    }

    func run(_ name: String, _ input: [String: Any]) async -> Result {
        switch name {
        case "ask_permission":
            let question = (input["question"] as? String) ?? "해도 돼?"
            let label = String(((input["label"] as? String) ?? "DO IT")
                .uppercased().unicodeScalars.filter { $0.isASCII }.map(Character.init).prefix(20))
            return await approve(question, boardTitle: "OK TO DO?", boardSubtitle: label.isEmpty ? "DO IT" : label)
                ? .ok("사용자가 YES를 눌렀어. 진행해.")
                : .ok("사용자가 허락하지 않았어. 그 동작은 하지 마.")

        case "get_current_time":
            let f = DateFormatter()
            f.locale = Locale(identifier: "ko_KR")
            f.timeZone = TimeZone(identifier: "Asia/Seoul")
            f.dateFormat = "yyyy년 M월 d일 EEEE a h시 m분"
            return .ok(f.string(from: Date()))

        case "start_focus_timer":
            let minutes = (input["minutes"] as? Int) ?? 25
            guard (1...180).contains(minutes) else { return .fail("1~180분만 돼") }
            focus.start(minutes: minutes)
            return .ok("\(minutes)분 집중 타이머 시작함")

        case "stop_focus_timer":
            guard focus.state != .idle else { return .ok("돌고 있는 타이머가 없었어") }
            focus.stop()
            return .ok("타이머 멈춤")

        case "edit_photo":
            let instruction = (input["instruction"] as? String) ?? ""
            guard !instruction.isEmpty else { return .fail("편집 지시가 비어 있어") }
            return await PhotoEditor.edit(instruction: instruction,
                                          transparent: (input["transparent_background"] as? Bool) ?? false)

        case "start_away_guard":
            guard let awayGuard else { return .fail("자리 비움 감시를 쓸 수 없어") }
            let r = await awayGuard.start(lockScreen: true)
            return r.ok ? .ok(r.text) : .fail(r.text)

        case "stop_away_guard":
            guard let awayGuard, awayGuard.isOn else { return .ok("감시가 켜져 있지 않았어") }
            awayGuard.stop()
            return .ok("자리 비움 감시 끔")

        case "add_reminder":
            guard let reminders else { return .fail("알림을 쓸 수 없어") }
            let text = ((input["text"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return .fail("알릴 말이 비어 있어") }
            let mode = (input["mode"] as? String) ?? ""
            let minutes = (input["minutes"] as? Int) ?? 0
            let hour = (input["hour"] as? Int) ?? -1
            let minute = (input["minute"] as? Int) ?? 0
            switch mode {
            case "in_minutes":
                guard (1...1440).contains(minutes) else { return .fail("1~1440분만 돼") }
                let item = reminders.addOnce(text: text, at: Date().addingTimeInterval(TimeInterval(minutes * 60)))
                return .ok("예약함: " + Reminders.describe(item))
            case "at_time", "daily":
                guard (0...23).contains(hour), (0...59).contains(minute) else { return .fail("시간이 이상해") }
                let item = mode == "daily"
                    ? reminders.addDaily(text: text, hour: hour, minute: minute)
                    : reminders.addOnce(text: text, at: Reminders.nextDaily(hour: hour, minute: minute, after: Date()))
                return .ok("예약함: " + Reminders.describe(item))
            default:
                return .fail("mode가 이상해")
            }

        case "add_habit":
            guard let reminders else { return .fail("습관 알림을 쓸 수 없어") }
            let name = ((input["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let text = ((input["text"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let every = (input["every_minutes"] as? Int) ?? 0
            guard !name.isEmpty, !text.isEmpty else { return .fail("습관 이름이나 말이 비어 있어") }
            guard (10...720).contains(every) else { return .fail("10~720분 간격만 돼") }
            let item = reminders.addHabit(name: name, text: text, everyMinutes: every)
            return .ok("습관 만듦: " + Reminders.describe(item))

        case "log_habit_done":
            guard let reminders else { return .fail("습관 기록을 쓸 수 없어") }
            guard let name = reminders.logDone(habit: input["habit"] as? String) else {
                return .fail("어떤 습관인지 모르겠어. 습관 이름을 물어봐.")
            }
            let today = reminders.stats().first { $0.name == name }?.today ?? 1
            return .ok("\(name) 기록함. 오늘 \(today)번째.")

        case "list_reminders":
            guard let reminders else { return .fail("알림을 쓸 수 없어") }
            let list = reminders.items.map(Reminders.describe)
            let stats = reminders.stats().map { "\($0.name): 오늘 \($0.today)번, 최근 7일 \($0.week)번" }
            return .ok((list.isEmpty ? "예약된 알림 없음" : "알림: " + list.joined(separator: " / "))
                       + (stats.isEmpty ? "" : "\n습관 기록: " + stats.joined(separator: " / ")))

        case "remove_reminder":
            guard let reminders else { return .fail("알림을 쓸 수 없어") }
            let gone = reminders.remove(matching: (input["query"] as? String) ?? "")
            return gone.isEmpty ? .ok("맞는 알림이 없었어")
                                : .ok("지움: " + gone.map(Reminders.describe).joined(separator: " / "))

        case "list_installed_apps":
            return .ok(Self.installedApps().joined(separator: ", "))

        case "open_app":
            guard let appName = input["name"] as? String, let url = Self.appURL(appName) else {
                return .fail("그런 이름의 앱을 못 찾았어. list_installed_apps로 정확한 이름을 확인해.")
            }
            let ok = await withCheckedContinuation { cont in
                NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
                    cont.resume(returning: error == nil)
                }
            }
            return ok ? .ok("\(url.deletingPathExtension().lastPathComponent) 열었어") : .fail("앱을 여는 데 실패했어")

        case "quit_app":
            guard let appName = input["name"] as? String,
                  let app = Self.runningApp(appName)
            else { return .fail("그 이름으로 켜져 있는 앱이 없어") }
            let shown = app.localizedName ?? appName
            if app.bundleIdentifier == Bundle.main.bundleIdentifier { return .fail("나 자신은 못 꺼") }
            let english = app.bundleURL?.deletingPathExtension().lastPathComponent ?? shown
            guard await approve("\(shown) 끌까?", boardTitle: "QUIT APP?", boardSubtitle: english) else {
                return .ok("사용자가 허락하지 않아서 끄지 않았어")
            }
            return app.terminate() ? .ok("\(shown) 종료 요청함") : .fail("종료 요청이 거절됐어")

        case "open_url":
            guard let s = input["url"] as? String, let url = URL(string: s),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            else { return .fail("http/https 주소만 열 수 있어") }
            return NSWorkspace.shared.open(url) ? .ok("열었어") : .fail("주소를 못 열었어")

        case "set_volume":
            let p = max(0, min(100, (input["percent"] as? Int) ?? 50))
            let script = NSAppleScript(source: "set volume output volume \(p)")
            var err: NSDictionary?
            script?.executeAndReturnError(&err)
            return err == nil ? .ok("소리 \(p)으로 맞춤") : .fail("소리 조절 실패")

        case "read_clipboard":
            let text = NSPasteboard.general.string(forType: .string) ?? ""
            return text.isEmpty ? .ok("복사된 글이 없어") : .ok(String(text.prefix(8000)))

        case "write_clipboard":
            let text = (input["text"] as? String) ?? ""
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return .ok("복사해 뒀어")

        case "sing_song":
            return await Singer.sing((input["song"] as? String) ?? "", board: board)

        default:
            return .fail("모르는 도구: \(name)")
        }
    }

    // MARK: Helpers

    private static let appFolders = ["/Applications", "/System/Applications",
                                     "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]

    static func installedApps() -> [String] {
        appFolders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
                .filter { $0.hasSuffix(".app") }
                .map { String($0.dropLast(4)) }
        }
        .sorted()
    }

    private static func appURL(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        for folder in appFolders {
            let items = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            if let hit = items.first(where: { $0.lowercased() == wanted + ".app" }) {
                return URL(fileURLWithPath: folder).appendingPathComponent(hit)
            }
        }
        // Korean or other display names, e.g. "카카오톡".
        if let running = NSWorkspace.shared.runningApplications
            .first(where: { $0.localizedName?.lowercased() == wanted })?.bundleURL { return running }
        if case .app(_, let url) = AppFinder.find([name]) { return url }
        return nil
    }

    private static func runningApp(_ name: String) -> NSRunningApplication? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        return NSWorkspace.shared.runningApplications.first { app in
            app.activationPolicy == .regular &&
                (app.localizedName?.lowercased() == wanted ||
                 app.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == wanted)
        }
    }
}

/// 0.8.0 (December only): sings a song — "<name>.m4a" plus "<name>.txt" (one line per sung
/// syllable: start seconds, seconds, syllable) from the app's Resources/songs, or from
/// ~/Music/클짱이노래. The board shows its talking face meanwhile. With `singLipSync` set
/// (only on a board running the content-sing firmware) the board draws a mouth that follows
/// each syllable instead (SING_FACE / SING_MOUTH). `singAnytime` lifts the December limit.
@MainActor
enum Singer {
    static let folders = [(Bundle.main.resourcePath ?? "") + "/songs", NSHomeDirectory() + "/Music/클짱이노래"]
    private static var player: AVAudioPlayer?

    private struct Note { let start: Double; let dur: Double; let syl: String }

    /// Song name → folder it is in (the app's own songs first).
    static func songs() -> [(name: String, folder: String)] {
        var out: [(name: String, folder: String)] = []
        for folder in folders {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for f in files.sorted() where f.hasSuffix(".m4a") {
                let name = String(f.dropLast(4))
                if files.contains(name + ".txt") && !out.contains(where: { $0.name == name }) {
                    out.append((name, folder))
                }
            }
        }
        return out
    }

    static func sing(_ wanted: String, board: BoardLink) async -> MacTools.Result {
        if player != nil { return .fail("이미 노래하는 중이야") }
        let d = UserDefaults.standard
        if Calendar.current.component(.month, from: Date()) != 12 && !d.bool(forKey: "singAnytime") {
            return .ok("크리스마스 캐럴은 12월에만 부를 수 있어. 사용자에게 12월에 다시 불러 달라고 짧게 말해.")
        }
        let list = songs()
        guard !list.isEmpty else { return .fail("앱에 노래 파일이 없어") }
        let w = wanted.trimmingCharacters(in: .whitespaces)
        let song = list.first { !w.isEmpty && ($0.name.contains(w) || w.contains($0.name)) } ?? list[0]
        let name = song.name, folder = song.folder
        let lipSync = d.bool(forKey: "singLipSync")
        let text = (try? String(contentsOfFile: folder + "/\(name).txt", encoding: .utf8)) ?? ""
        let notes: [Note] = text.split(separator: "\n").compactMap {
            let p = $0.split(separator: " ")
            guard p.count >= 3, let s = Double(p[0]), let d = Double(p[1]) else { return nil }
            return Note(start: s, dur: d, syl: String(p[2]))
        }
        guard let p = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: folder + "/\(name).m4a")) else {
            return .fail("노래 파일을 못 열었어")
        }
        player = p
        defer { player = nil }
        board.send(lipSync ? "SING_FACE ON" : "talking_default_loop")
        try? await Task.sleep(nanoseconds: 300_000_000)
        p.play()
        var last = (-1, -1)
        while p.isPlaying {
            if lipSync {
                let m = mouth(notes, at: p.currentTime + 0.06)
                if m != last { board.send("SING_MOUTH \(m.0) \(m.1)"); last = m }
            }
            try? await Task.sleep(nanoseconds: 33_000_000)
        }
        if lipSync {
            board.send("SING_MOUTH 0 0")
            try? await Task.sleep(nanoseconds: 500_000_000)
            board.send("SING_FACE OFF")
        }
        board.send("working_in>working_loop")  // the AI is still answering
        return .ok("'\(name)' 다 불렀어. 이제 아주 짧게 한마디만 해.")
    }

    /// Mouth for a Hangul syllable: vowel → 1 A, 2 O, 3 U, 4 E, 5 I; lips shut at the start or end for ㅁㅂㅍ.
    private static func mouth(_ notes: [Note], at time: Double) -> (Int, Int) {
        guard let n = notes.first(where: { time >= $0.start && time < $0.start + $0.dur }),
              let u = n.syl.unicodeScalars.first?.value, u >= 0xAC00, u <= 0xD7A3 else { return (0, 0) }
        let i = Int(u - 0xAC00)
        let cho = i / (21 * 28), jung = (i / 28) % 21, jong = i % 28
        let shape: Int
        switch jung {
        case 0, 2, 9: shape = 1                    // ㅏ ㅑ ㅘ
        case 4, 6, 14, 8, 12: shape = 2            // ㅓ ㅕ ㅝ ㅗ ㅛ
        case 13, 16, 17: shape = 3                 // ㅜ ㅟ ㅠ
        case 18, 19, 20: shape = 5                 // ㅡ ㅢ ㅣ
        default: shape = 4                         // ㅐ ㅒ ㅔ ㅖ ㅙ ㅚ ㅞ
        }
        let local = time - n.start, left = n.dur - local
        if [6, 7, 8, 17].contains(cho) && local < 0.06 { return (0, 0) }
        if [16, 17, 18, 26].contains(jong) && left < min(0.12, n.dur * 0.3) { return (0, 0) }
        var open = min(1, local / 0.07)
        if local > 0.07 { open = 0.85 + 0.1 * sin(2 * .pi * 5 * local) }
        if left < 0.06 { open *= max(0.3, left / 0.06) }
        if [4, 8, 21].contains(jong) && left < n.dur * 0.25 { open *= 0.55 }
        return (shape, Int(open * 100))
    }
}
