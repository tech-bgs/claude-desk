import Foundation

/// The free brain: Gemma on this Mac, no internet. It first reads what the user wants as one small
/// command (the app then does it), and only small talk is answered by the AI itself.
@MainActor
final class LocalBrain {
    private let engine = LocalEngine()
    private let tools: MacTools
    private var talk: [(user: String, answer: String)] = []
    private var lastUse = Date.distantPast
    var onToolUse: (String) -> Void = { _ in }

    init(tools: MacTools) { self.tools = tools }

    func reset() { talk.removeAll() }
    func stop() { engine.stop() }

    /// Loads the AI early so the first answer is not slow.
    func warmUp() { Task { try? await engine.ensureRunning() } }

    func reply(to text: String) async throws -> String {
        if Date().timeIntervalSince(lastUse) > 15 * 60 { reset() }
        lastUse = Date()
        // Never left to a small AI.
        if Self.inDanger(text) {
            return remember(text, "말해 줘서 고마워. 지금 위험하면 바로 119에 전화해. 109도 하루 종일 받아. 옆에 사람도 꼭 불러.")
        }
        let raw = try await engine.chat([.init(role: "system", content: Self.commandPrompt),
                                         .init(role: "user", content: text)], temperature: 0, maxTokens: 120)
        let c = Self.parse(raw)
        let kind = c["do"] as? String ?? "chat"
        print("[local] do=\(kind)")
        if let done = try await act(kind, c, text) { return remember(text, done) }
        var messages = [LocalEngine.Message(role: "system", content: Self.talkPrompt)]
        for (u, a) in Self.examples + talk {
            messages.append(.init(role: "user", content: u))
            messages.append(.init(role: "assistant", content: a))
        }
        messages.append(.init(role: "user", content: text))
        let said = Self.sayable(try await engine.chat(messages, temperature: 0.6, maxTokens: 150))
        return remember(text, said.isEmpty ? "음, 다시 말해 줄래?" : said)
    }

    private func remember(_ user: String, _ answer: String) -> String {
        talk.append((user, answer))
        if talk.count > 6 { talk.removeFirst(talk.count - 6) }
        return answer
    }

    // MARK: Doing it

    /// Does the command and returns what to say, or nil when it is only talk.
    private func act(_ kind: String, _ c: [String: Any], _ text: String) async throws -> String? {
        func n(_ k: String) -> Int { (c[k] as? NSNumber)?.intValue ?? Int(c[k] as? String ?? "") ?? -1 }
        let what = ((c["what"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let said = ((c["app"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let ampm = (c["ampm"] as? String) ?? ""
        func run(_ name: String, _ input: [String: Any] = [:]) async -> MacTools.Result {
            onToolUse(name)
            print("[tool] \(name)")
            return await tools.run(name, input)
        }
        switch kind {
        case "remind_in":
            guard (1...1440).contains(n("minutes")), !what.isEmpty else { return "언제 뭘 알려 줄지 다시 말해 줘." }
            let r = await run("add_reminder", ["text": "\(what), 지금이야.", "mode": "in_minutes",
                                               "minutes": n("minutes"), "hour": 0, "minute": 0])
            return r.isError ? "알림을 못 만들었어." : "\(Self.span(n("minutes"))) 뒤에 알려 줄게. \(what)."
        case "remind_at":
            guard let reminders = tools.reminders, !what.isEmpty else { return "뭘 알려 줄지 다시 말해 줘." }
            switch KoreanDate.resolve(text, ampm: ampm, hour: n("hour"), minute: max(0, n("minute")), now: Date()) {
            case .date(let d):
                onToolUse("add_reminder")
                _ = reminders.addOnce(text: "\(what), 지금이야.", at: d)
                return "\(Self.spoken(d))에 알려 줄게. \(what)."
            case .past: return "그 시간은 이미 지났어. 언제인지 다시 말해 줘."
            case .unclear: return "날짜를 잘 모르겠어. 며칠 몇 시인지 다시 말해 줘."
            }
        case "remind_daily":
            guard let reminders = tools.reminders, !what.isEmpty, (0...23).contains(n("hour")) else {
                return "매일 몇 시에 뭘 알려 줄지 다시 말해 줘."
            }
            var h = n("hour")
            if ampm == "오후", h < 12 { h += 12 }
            if ampm == "오전", h == 12 { h = 0 }
            let m = min(59, max(0, n("minute")))
            onToolUse("add_reminder")
            _ = reminders.addDaily(text: "\(what), 지금이야.", hour: h, minute: m)
            return "매일 \(Self.clock(h, m))에 알려 줄게. \(what)."
        case "habit":
            guard !what.isEmpty else { return "뭘 알려 줄지 다시 말해 줘." }
            guard (10...720).contains(n("minutes")) else { return "10분에서 12시간 사이로 말해 줘." }
            let r = await run("add_habit", ["name": what, "text": "\(what), 지금이야. 하면 말해 줘.", "every_minutes": n("minutes")])
            return r.isError ? "습관을 못 만들었어." : "\(Self.span(n("minutes")))마다 알려 줄게. \(what)."
        case "habit_done":
            // Only a habit that exists; "치과 갔다 왔어" is just talk.
            guard let reminders = tools.reminders, reminders.knowsHabit(what) else { return nil }
            let r = await run("log_habit_done", ["habit": what])
            return r.isError ? nil : "잘했어. " + r.text
        case "list":
            guard let reminders = tools.reminders else { return nil }
            onToolUse("list_reminders")
            let lines = reminders.items.prefix(4).map(Reminders.describe)
            return lines.isEmpty ? "예약된 알림은 없어."
                : "알림은 \(reminders.items.count)개야. " + lines.joined(separator: " ")
        case "remove":
            guard !what.isEmpty else { return "어떤 알림을 지울지 말해 줘." }
            // Only one at a time, so a misheard word cannot wipe several.
            if let found = tools.reminders?.find(what), found.count > 1 {
                return "맞는 게 \(found.count)개라 안 지웠어. 메뉴의 알림에서 골라서 지워 줘."
            }
            return await run("remove_reminder", ["query": what]).text.hasPrefix("지움")
                ? "\(what) 알림 지웠어." : "그런 알림은 없어."
        case "focus":
            let m = n("minutes") < 0 ? 25 : n("minutes")
            return await run("start_focus_timer", ["minutes": m]).isError ? "1분에서 180분 사이로 말해 줘."
                : "\(m)분 집중 시작했어."
        case "focus_stop":
            return await run("stop_focus_timer").text.contains("없었어") ? "돌고 있는 타이머가 없어." : "타이머 멈췄어."
        case "open":
            switch AppFinder.find([said, text]) {
            case .app(let name, let url):
                return await run("open_app", ["name": url.deletingPathExtension().lastPathComponent]).isError
                    ? "\(name) 여는 데 실패했어." : "\(name) 열었어."
            case .site(let name, let url):
                return await run("open_url", ["url": url.absoluteString]).isError ? "\(name) 여는 데 실패했어." : "\(name) 열었어."
            case nil: return Self.noApp(said)
            }
        case "quit":
            guard case .app(let name, let url) = AppFinder.find([said, text]) else { return Self.noApp(said) }
            let r = await run("quit_app", ["name": url.deletingPathExtension().lastPathComponent])
            if r.isError { return "\(name) 앱은 지금 안 켜져 있어." }
            return r.text.contains("허락하지 않아서") ? "알았어, 안 껐어." : "\(name) 껐어."
        case "volume":
            guard (0...100).contains(n("percent")) else { return "0에서 100 사이로 말해 줘." }
            return await run("set_volume", ["percent": n("percent")]).isError ? "소리를 못 바꿨어." : "소리 \(n("percent"))으로 맞췄어."
        case "guard_on":
            let r = await run("start_away_guard")
            return r.text
        case "guard_off":
            return await run("stop_away_guard").text.contains("않았어") ? "감시는 꺼져 있어." : "감시 껐어."
        case "paid":
            return "그건 큰 AI가 필요해서 지금은 못 해."
        default:
            return nil
        }
    }

    // MARK: Words

    /// Words about ending one's life or self-harm ("졸려 죽겠네" and the like are not).
    static func inDanger(_ text: String) -> Bool {
        let t = text.replacingOccurrences(of: " ", with: "")
        return ["죽고싶", "죽어버리", "자살", "자해", "목숨을끊", "살기싫", "살고싶지않", "사라지고싶", "찌르고싶", "죽을거야",
                "죽으려고", "뛰어내리"].contains { t.contains($0) }
    }

    /// The first {...} in the AI's answer; anything else counts as talk.
    static func parse(_ raw: String) -> [String: Any] {
        guard let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"), a < b else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(raw[a...b].utf8))) as? [String: Any] ?? [:]
    }

    /// No emoji, lists or brackets: the answer is read out loud.
    static func sayable(_ s: String) -> String {
        String(s.unicodeScalars.filter { u in
            !(u.properties.isEmojiPresentation || u.value == 0xFE0F || u.value == 0x200D || (0x1F000...0x1FAFF).contains(u.value))
        }.map(Character.init))
        .replacingOccurrences(of: "[*#`_>\\[\\]]", with: "", options: .regularExpression)
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func span(_ m: Int) -> String {
        m < 60 ? "\(m)분" : (m % 60 == 0 ? "\(m / 60)시간" : "\(m / 60)시간 \(m % 60)분")
    }

    private static func clock(_ h: Int, _ m: Int) -> String {
        "\(h < 12 ? "오전" : "오후") \(h % 12 == 0 ? 12 : h % 12)시" + (m == 0 ? "" : " \(m)분")
    }

    private static func spoken(_ d: Date) -> String {
        let cal = KoreanDate.calendar
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: Date()), to: cal.startOfDay(for: d)).day ?? 0
        let time = clock(cal.component(.hour, from: d), cal.component(.minute, from: d))
        if days == 0 { return "오늘 \(time)" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.timeZone = cal.timeZone
        f.dateFormat = "M월 d일 EEEE"
        return (days == 1 ? "내일, " : "") + f.string(from: d) + " " + time
    }

    private static func noApp(_ said: String) -> String {
        guard !said.isEmpty else { return "어떤 앱인지 다시 말해 줘." }
        return AppFinder.notHere(AppFinder.strip(said)) ? "\(said) 앱은 이 맥에 없어."
            : "\"\(said)\" 하고 들었는데 못 찾았어. 이름을 다시 말해 줘."
    }

    private static let examples: [(user: String, answer: String)] = [
        ("나 왔어", "왔어? 오늘 어땠어."),
        ("아 배고프다", "뭐라도 먹고 하자. 라면이라도 끓여."),
        ("영상 조회수가 안 나와", "아 그거 속상하지. 제목이랑 첫 장면부터 같이 볼까?"),
        ("너 진짜 멍청하다", "인정. 어디서 틀렸는지 말해 줘, 다시 할게."),
        ("오늘 편집 다 끝냈어", "오 끝냈네. 고생했어."),
        ("사과가 영어로 뭐야", "애플이야."),
    ]

    private static let talkPrompt = """
        너는 '클짱이'야. 사용자 책상 위 작은 노란 로봇 친구고, 사용자랑은 오래된 친구 사이야. 대답은 스피커로 소리 내어 읽혀.

        말투: 편한 반말. 입으로 말하듯 짧게 한두 문장.
        문장 끝은 이렇게: ~야, ~어, ~해, ~네, ~지, ~자, ~까?
        하지 말 것: 존댓말(~요, ~습니다), 이모지, 목록, 괄호, 영어·중국어 섞기, 사용자 이름 지어 부르기, 억지 위로, 못 하는 일을 했다고 하기.
        네가 할 수 있는 일: 알림, 집중 타이머, 앱 열고 끄기, 소리 조절, 이야기하기. 이것 말고 다른 걸 할 수 있다고 하지 마.
        모르는 건 모른다고 해. 날씨·뉴스처럼 찾아봐야 아는 건 지금은 못 찾는다고 해.
        """

    private static let commandPrompt = """
        너는 '클짱이'의 명령 분류기다. 사용자가 한 말을 보고 JSON 한 줄만 출력한다. 다른 글은 쓰지 않는다.
        날짜는 절대 계산하지 않는다. 사용자가 말한 것만 옮긴다.

        do 종류:
        - remind_in: 몇 분/몇 시간 뒤 알림. minutes는 분으로 바꾼 숫자. {"do":"remind_in","minutes":숫자,"what":"할 일"}
        - remind_at: 어느 날 몇 시 알림. day는 사용자가 말한 날 단어(말 안 하면 "오늘"). ampm은 "오전","오후","" 중 하나. {"do":"remind_at","day":"","ampm":"","hour":숫자,"minute":숫자,"what":"할 일"}
        - remind_daily: 매일 몇 시 알림. {"do":"remind_daily","ampm":"","hour":숫자,"minute":숫자,"what":"할 일"}
        - habit: 몇 분/몇 시간마다 반복. {"do":"habit","minutes":숫자,"what":"할 일"}
        - habit_done: 알림 받은 일을 했다고 말함. {"do":"habit_done","what":"할 일"}
        - list: 알림 목록을 물음. {"do":"list"}
        - remove: 알림을 지움. {"do":"remove","what":"할 일"}
        - focus: 집중 타이머 시작. 시간을 말 안 하면 25. {"do":"focus","minutes":숫자}
        - focus_stop: 집중 타이머 끝. {"do":"focus_stop"}
        - open: 앱 열기. {"do":"open","app":"앱 이름"}
        - quit: 앱 끄기. {"do":"quit","app":"앱 이름"}
        - volume: 맥 소리 크기를 숫자로 맞춤. {"do":"volume","percent":숫자}
        - guard_on: 사용자가 지금 자리를 비운다고 함. {"do":"guard_on"}
        - guard_off: 자리 비움 감시를 끄라고 하거나 돌아왔다고 함. {"do":"guard_off"}
        - paid: 화면 보기, 화면 클릭, 노래·영상 틀기, 사진 편집, 날씨·뉴스·가격 검색처럼 큰 AI가 필요한 일. {"do":"paid","kind":"screen|photo|search"}
        - chat: 잡담, 감정, 질문 등 위에 없는 모든 말. {"do":"chat"}

        예시:
        사용자: 내일 오후 3시에 치과 알려 줘
        {"do":"remind_at","day":"내일","ampm":"오후","hour":3,"minute":0,"what":"치과"}
        사용자: 금요일 저녁 7시 반에 회식 있다고 말해 줘
        {"do":"remind_at","day":"금요일","ampm":"오후","hour":7,"minute":30,"what":"회식"}
        사용자: 두 시간 뒤에 택배 확인하라고 해
        {"do":"remind_in","minutes":120,"what":"택배 확인"}
        사용자: 매일 아침 8시에 비타민 먹으라고 해 줘
        {"do":"remind_daily","ampm":"오전","hour":8,"minute":0,"what":"비타민 먹기"}
        사용자: 한 시간 반마다 스트레칭하라고 해
        {"do":"habit","minutes":90,"what":"스트레칭"}
        사용자: 나 방금 스트레칭 했어
        {"do":"habit_done","what":"스트레칭"}
        사용자: 약 먹었어
        {"do":"habit_done","what":"약 먹기"}
        사용자: 5시 10분에 회의 알려 줘
        {"do":"remind_at","day":"오늘","ampm":"","hour":5,"minute":10,"what":"회의"}
        사용자: 집중 모드 켜 줘
        {"do":"focus","minutes":25}
        사용자: 사파리 좀 켜 봐
        {"do":"open","app":"사파리"}
        사용자: 크롬 꺼 줘
        {"do":"quit","app":"크롬"}
        사용자: 소리 30으로 줄여 줘
        {"do":"volume","percent":30}
        사용자: 멜론에서 노래 틀어 줘
        {"do":"paid","kind":"screen"}
        사용자: 내 알림 뭐였지
        {"do":"list"}
        사용자: 이 화면 뭐라고 써 있어
        {"do":"paid","kind":"screen"}
        사용자: 이거 왜 안 되는지 봐 줘
        {"do":"paid","kind":"screen"}
        사용자: 사진 밝게 해 줘
        {"do":"paid","kind":"photo"}
        사용자: 오늘 비 와?
        {"do":"paid","kind":"search"}
        사용자: 나 잠깐 나갔다 올게
        {"do":"guard_on"}
        사용자: 자리 비운다
        {"do":"guard_on"}
        사용자: 감시 꺼
        {"do":"guard_off"}
        사용자: 화장실 가고 싶다
        {"do":"chat"}
        사용자: 일하기 싫다
        {"do":"chat"}
        사용자: 너 이름이 뭐야
        {"do":"chat"}
        """
}
