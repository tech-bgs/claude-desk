import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only: no Dock icon.
        NSApp.setActivationPolicy(.accessory)
        // Write log lines right away (they go to logs/deskdog.log).
        setvbuf(stdout, nil, _IOLBF, 0)
        // New versions from GitHub: checked once a day, asks before installing.
        Updater.shared.start()
        // 설치 코드: decides "free / bought / missing" once at start, re-checks a bought code weekly.
        License.shared.refresh()
    }

    var onQuit: () -> Void = {}

    func applicationWillTerminate(_ notification: Notification) {
        onQuit()
    }
}

@main
struct DeskDogApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var board: BoardLink
    @StateObject private var focus: FocusTimer
    @StateObject private var voice: VoiceAssistant
    @StateObject private var wake: WakeListener
    @StateObject private var awayGuard: AwayGuard
    @StateObject private var idleSleep: IdleSleep
    @StateObject private var reminders: Reminders
    @StateObject private var screenFace: ScreenFace
    @StateObject private var modelDownload: ModelDownload
    private var wakeWatch: AnyCancellable?
    private var modelWatch: AnyCancellable?
    private var welcome: WelcomeWindow?
    private var quitHook: () -> Void = {}

    init() {
        // Log lines go straight to logs/deskdog.log (set before anything prints).
        // Opened from Finder there is no log file, so write to ~/Library/Logs/클짱이.log.
        var st = stat()
        if fstat(1, &st) == 0, (st.st_mode & S_IFMT) != S_IFREG {
            let log = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/클짱이.log").path
            if let size = (try? FileManager.default.attributesOfItem(atPath: log))?[.size] as? Int,
                size > 2_000_000
            {
                try? FileManager.default.removeItem(atPath: log)
            }
            freopen(log, "a", stdout)
            freopen(log, "a", stderr)
            print("---- 클짱이 started \(Date()) ----")
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let board = BoardLink()
        let screenFace = ScreenFace()
        let modelDownload = ModelDownload()
        _modelDownload = StateObject(wrappedValue: modelDownload)
        let focus = FocusTimer(board: board, blocker: DistractionBlocker())
        let tools = MacTools(board: board, focus: focus)
        let voice = VoiceAssistant(board: board, tools: tools)
        // Away guard: webcam watch while the user is away (turned on by voice).
        let awayGuard = AwayGuard()
        tools.awayGuard = awayGuard
        // While guarding, the board keeps the alert "watching" face instead of the idle one.
        voice.idleScreen = { [weak focus, weak awayGuard, weak board] in
            if awayGuard?.isOn == true { board?.send("listening_loop") } else { focus?.redraw() }
        }
        var warnings = 0
        awayGuard.onChange = { [weak focus, weak board, weak voice] on in
            warnings = 0
            if on {
                board?.send("listening_loop")
            } else {
                focus?.redraw()
                // The AI still remembers "guard turned on" and would answer "already on" next
                // time without turning it on. The owner is back, so start a fresh conversation.
                voice?.resetConversation()
            }
        }
        awayGuard.onLook = { [weak voice, weak board] in
            let lines = [
                "저기요! 주인 지금 자리 비웠어요. 화면 보지 마세요.",
                "계속 보시면 주인한테 알릴 거예요.",
                "보지 말라니까요!",
            ]
            let line = lines[min(warnings, lines.count - 1)]
            warnings += 1
            board?.send("turn_off_tv")
            voice?.voiceOut.speak(line) { [weak board, weak awayGuard] in
                if awayGuard?.isOn == true { board?.send("listening_loop") }
            }
        }
        _awayGuard = StateObject(wrappedValue: awayGuard)
        // Sleep face after a while with nothing going on.
        let idleSleep = IdleSleep(board: board, focus: focus, voice: voice, awayGuard: awayGuard)
        _idleSleep = StateObject(wrappedValue: idleSleep)
        // Reminders and habits: at the set time DeskDog makes a sound, shows a face and says it.
        let reminders = Reminders()
        tools.reminders = reminders
        reminders.fire = { [weak voice, weak board, weak awayGuard, weak idleSleep] item in
            guard let voice, let board else { return false }
            // Not while DeskDog is listening, thinking or talking, and not while the owner is away.
            var free = voice.phase == .idle
            if case .failed = voice.phase { free = true }
            guard free, awayGuard?.isOn != true else { return false }
            print("[remind] fire: \(item.text)")
            idleSleep?.poke()
            board.send("wow")
            NSSound(named: "Glass")?.play()
            voice.voiceOut.speak(item.text, started: { [weak board] in board?.send("talking_default_loop") }) {
                [weak voice] in voice?.idleScreen()
            }
            return true
        }
        _reminders = StateObject(wrappedValue: reminders)
        // As soon as the free AI has been downloaded, get it ready.
        modelWatch = modelDownload.$state.sink { [weak voice] state in
            if state == .done { voice?.localAIReady() }
        }
        board.onGesture = { [weak voice] gesture in voice?.handleGesture(gesture) }
        // The board told its versions: tell the user if the site has a newer board program.
        board.onInfo = { info in Task { await Updater.shared.boardConnected(info) } }
        _board = StateObject(wrappedValue: board)
        _focus = StateObject(wrappedValue: focus)
        _voice = StateObject(wrappedValue: voice)
        let wake = WakeListener()
        // While the away guard is on, talking to DeskDog at all ("헤이 클로드 ...") means the
        // owner is back: the guard turns off right here, without asking the AI (the AI sometimes
        // only answered in words, and speech recognition can mishear "꺼"). A short or "stop"
        // sentence ends there; a real question still goes on to the AI.
        let stopGuardIfAsked: (String) -> Bool = { [weak awayGuard, weak voice, weak board] text in
            guard let awayGuard, awayGuard.isOn else { return false }
            print("[guard] owner spoke: guard off (no AI)")
            awayGuard.stop()
            let t = text.replacingOccurrences(of: " ", with: "").lowercased()
            let stopWords = ["꺼", "끄", "거", "그만", "멈춰", "중지", "해제", "감시", "왔어", "왔다", "돌아왔", "stop"]
            guard t.count <= 8 || stopWords.contains(where: { t.contains($0) }) else { return false }
            board?.send("talking_default_loop")
            voice?.voiceOut.speak("감시 껐어.") { voice?.idleScreen() }
            return true
        }
        wake.onCommand = { [weak voice] text in
            if voice == nil { print("[wake] voice assistant is gone") }
            if stopGuardIfAsked(text) { return }
            voice?.respond(to: text)
        }
        wake.onWokeUp = { [weak voice] in voice?.showWokeUp() }
        wake.onGaveUp = { [weak voice] in voice?.showGaveUp() }
        // Stop listening for the wake word while DeskDog is listening, thinking or talking.
        wakeWatch = voice.$phase.sink { [weak wake] phase in
            switch phase {
            case .idle, .failed: wake?.setBusy(false)
            default: wake?.setBusy(true)
            }
        }
        _wake = StateObject(wrappedValue: wake)
        // Developer test only (app opened with DESKDOG_DEV=1): text sent as the distributed
        // notification "local.deskdog.dev.say" is handled like speech.
        if ProcessInfo.processInfo.environment["DESKDOG_DEV"] == "1" {
            print("[dev] test commands on")
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("local.deskdog.dev.say"), object: nil, queue: .main
            ) { [weak voice] note in
                guard let text = note.object as? String, !text.isEmpty else { return }
                print("[dev] say: \(text)")
                Task { @MainActor in
                    if stopGuardIfAsked(text) { return }
                    voice?.respond(to: text)
                }
            }
        }
        // Developer test only: "local.deskdog.dev.download" (object "start" or "pause").
        if ProcessInfo.processInfo.environment["DESKDOG_DEV"] == "1" {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("local.deskdog.dev.download"), object: nil, queue: .main
            ) { [weak modelDownload] note in
                let start = note.object as? String == "start"
                Task { @MainActor in start ? modelDownload?.start() : modelDownload?.pause() }
            }
        }
        // Developer test only: "local.deskdog.dev.snapshot" saves a picture of the menu window
        // (object = "<page>|<file path>", page empty = home) to check the layout.
        if ProcessInfo.processInfo.environment["DESKDOG_DEV"] == "1" {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("local.deskdog.dev.snapshot"), object: nil, queue: .main
            ) { [weak board, weak focus, weak voice, weak wake, weak awayGuard, weak reminders] note in
                guard let arg = note.object as? String, let board, let focus, let voice, let wake, let awayGuard,
                      let reminders else { return }
                let parts = arg.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2 else { return }
                Task { @MainActor in
                    let view = MenuView(board: board, focus: focus, voice: voice, wake: wake, awayGuard: awayGuard,
                                        reminders: reminders, screenFace: screenFace, modelDownload: modelDownload,
                                        startPage: MenuView.Page(rawValue: parts[0]))
                        .background(Color(nsColor: .windowBackgroundColor))
                    let r = ImageRenderer(content: view)
                    r.scale = 2
                    if let img = r.nsImage, let tiff = img.tiffRepresentation,
                       let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: parts[1]))
                        print("[dev] snapshot saved \(parts[1])")
                    }
                }
            }
        }
        // The face on the Mac screen follows the same commands as the board.
        board.onCommand = { [weak screenFace] in screenFace?.handle($0) }
        screenFace.onClick = { [weak voice, weak idleSleep, weak awayGuard] in
            // Not while guarding: a passer-by must not be able to use it.
            guard let voice, awayGuard?.isOn != true else { return }
            idleSleep?.poke()
            voice.phase == .listening ? voice.stopListening() : voice.startListening()
        }
        _screenFace = StateObject(wrappedValue: screenFace)
        // The app must be running before a window can be shown.
        let welcome = WelcomeWindow()
        self.welcome = welcome
        DispatchQueue.main.async { [weak voice] in
            screenFace.start(focus: focus)
            // No Claude key yet: ask for it right away, in the middle of the screen (클짱이 only uses Claude).
            if KeyStore.load() == nil { welcome.show() }
        }
        board.connect()
        wake.start()
        idleSleep.start()
        reminders.start()
        // Hearing its name wakes the sleeping dog, even before a command follows.
        let showWokeUp = wake.onWokeUp
        wake.onWokeUp = { [weak idleSleep] in
            idleSleep?.poke()
            showWokeUp()
        }
        // Leave the board on a plain screen when the app quits.
        quitHook = { [weak board, weak voice] in
            board?.send("CLEAR")
            voice?.shutDown()
        }
    }

    var body: some Scene {
        let _ = { delegate.onQuit = quitHook }()
        MenuBarExtra {
            MenuView(board: board, focus: focus, voice: voice, wake: wake, awayGuard: awayGuard,
                     reminders: reminders, screenFace: screenFace, modelDownload: modelDownload)
        } label: {
            HStack(spacing: 4) {
                Image(nsImage: MenuBarIcon.glyph)
                if focus.state != .idle {
                    Text(FocusTimer.format(focus.remaining)).monospacedDigit()
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuView: View {
    @ObservedObject var board: BoardLink
    @ObservedObject var focus: FocusTimer
    @ObservedObject var voice: VoiceAssistant
    @ObservedObject var wake: WakeListener
    @ObservedObject var awayGuard: AwayGuard
    @ObservedObject var reminders: Reminders
    @ObservedObject var screenFace: ScreenFace
    @ObservedObject var modelDownload: ModelDownload

    enum Page: String, CaseIterable { case talk = "대화", focus = "집중", remind = "알림", habit = "습관", away = "자리 비움", settings = "설정" }
    @State private var page: Page?
    @State private var hasClaudeKey = KeyStore.load() != nil
    @State private var settingsTab: SettingsTab = .basic

    init(board: BoardLink, focus: FocusTimer, voice: VoiceAssistant, wake: WakeListener, awayGuard: AwayGuard,
         reminders: Reminders, screenFace: ScreenFace, modelDownload: ModelDownload, startPage: Page? = nil) {
        self.board = board
        self.focus = focus
        self.voice = voice
        self.wake = wake
        self.awayGuard = awayGuard
        self.reminders = reminders
        self.screenFace = screenFace
        self.modelDownload = modelDownload
        _page = State(initialValue: startPage)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let page {
                HStack(spacing: 6) {
                    Button { self.page = nil } label: {
                        Image(systemName: "chevron.left").font(.system(size: 13, weight: .bold)).foregroundStyle(Brand.amber)
                    }
                    .buttonStyle(.borderless)
                    Text(page.rawValue).font(.headline)
                    Spacer()
                }
                Divider()
                detail(page)
            } else {
                header
                if let line = voiceLine { line }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    Tile(icon: "bubble.left.fill", title: "대화", subtitle: talkSubtitle) { page = .talk }
                    Tile(icon: "timer", title: "집중", subtitle: focusSubtitle,
                         active: focus.state != .idle) { page = .focus }
                    Tile(icon: "bell.fill", title: "알림", subtitle: remindSubtitle) { page = .remind }
                    Tile(icon: "flame.fill", title: "습관", subtitle: habitSubtitle) { page = .habit }
                    Tile(icon: "eye.fill", title: "자리 비움", subtitle: awayGuard.isOn ? "감시 중" : "꺼짐",
                         active: awayGuard.isOn) { page = .away }
                    Tile(icon: "gearshape.fill", title: "설정", subtitle: "기본 · 성격 · 키 · 정보") { page = .settings }
                }
                HStack {
                    Spacer()
                    Button("클짱이 종료") { NSApp.terminate(nil) }
                        .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
        .tint(Brand.amber)          // buttons, switches and links in every page use the 클짱이 yellow
    }

    // MARK: Home

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text("클짱이").font(.system(size: 18, weight: .heavy)).foregroundStyle(Brand.ink)
                Text(wake.enabled ? "부르는 말: \(WakeListener.wakeName)" : "눌러서 말 걸기")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Brand.ink.opacity(0.7)).lineLimit(1)
            }
            Spacer(minLength: 4)
            switch board.status {
            case .connected:
                StatusPill(color: .green, text: "보드 연결됨")
            case .busy:
                Button { board.connect() } label: { StatusPill(color: .orange, text: "다시 찾기") }.buttonStyle(.plain)
            case .searching, .notFound:
                // The board is optional; the app keeps looking for it by itself.
                StatusPill(color: .gray, text: "보드 없음")
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18)
            .fill(LinearGradient(colors: [Brand.yellow, Brand.amber], startPoint: .topLeading, endPoint: .bottomTrailing)))
    }

    /// One line under the header while DeskDog is busy (or something went wrong).
    private var voiceLine: AnyView? {
        switch voice.phase {
        case .idle: return nil
        case .listening: return AnyView(Label("듣는 중…", systemImage: "mic.fill").font(.caption).foregroundStyle(.red))
        case .thinking: return AnyView(Label(voice.doing.isEmpty ? "생각하는 중…" : voice.doing + "…",
                                             systemImage: "ellipsis.bubble").font(.caption))
        case .speaking: return AnyView(Label("대답하는 중…", systemImage: "speaker.wave.2.fill").font(.caption))
        case .failed(let m): return AnyView(Text(m).font(.caption).foregroundStyle(.red).lineLimit(2))
        }
    }

    private var talkSubtitle: String {
        switch voice.phase {
        case .idle: return wake.enabled ? "\"\(WakeListener.wakeName)\" 하고 부르기" : "누르고 말하기"
        case .listening: return "듣는 중"
        case .thinking: return "생각하는 중"
        case .speaking: return "대답하는 중"
        case .failed: return "문제 있음"
        }
    }

    private var focusSubtitle: String {
        switch focus.state {
        case .idle: return "꺼짐"
        case .running: return "\(FocusTimer.format(focus.remaining)) 남음"
        case .paused: return "일시정지 \(FocusTimer.format(focus.remaining))"
        }
    }

    private var remindItems: [Reminders.Item] { reminders.items.filter { $0.habit == nil } }
    private var habitItems: [Reminders.Item] { reminders.items.filter { $0.habit != nil } }

    private var remindSubtitle: String { remindItems.isEmpty ? "없음" : "\(remindItems.count)개 예약" }

    private var habitSubtitle: String {
        if let s = reminders.stats().first(where: { $0.today > 0 }) { return "\(s.name) 오늘 \(s.today)번" }
        return habitItems.isEmpty ? "없음" : "\(habitItems.count)개 진행 중"
    }

    // MARK: Pages

    @ViewBuilder private func detail(_ page: Page) -> some View {
        switch page {
        case .talk: talkPage
        case .focus: focusPage
        case .remind: remindPage
        case .habit: habitPage
        case .away: awayPage
        case .settings: settingsPage
        }
    }

    @ViewBuilder private var talkPage: some View {
        Hint((wake.enabled ? "\"\(WakeListener.wakeName)\" 하고 부르거나, " : "")
             + (board.isConnected ? "보드를 꾹 누른 채로 말하고 손을 떼세요. 아래 버튼도 돼요."
                                  : "아래 버튼을 누르고 말하세요."))
        if voice.phase == .listening {
            Button("다 말했어") { voice.stopListening() }
        } else {
            Button("말하기") { voice.startListening() }
                .disabled(voice.phase == .thinking || voice.phase == .speaking)
        }
        if let line = voiceLine { line }
        if voice.heard.isEmpty {
            Hint("아직 대화가 없어요.")
        } else {
            Card {
                Text("들은 말").font(.caption2).foregroundStyle(.secondary)
                Text(voice.heard).font(.callout).textSelection(.enabled)
                if !voice.replied.isEmpty {
                    Text("대답").font(.caption2).foregroundStyle(.secondary).padding(.top, 4)
                    Text(voice.replied).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !voice.timing.isEmpty {
                Text("걸린 시간: \(voice.timing)").font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("대화 새로 시작") { voice.resetConversation() }
        }
    }

    @ViewBuilder private var focusPage: some View {
        switch focus.state {
        case .idle:
            Hint(board.isConnected ? "시간을 고르면 보드에 남은 시간이 떠요." : "시간을 고르면 맥 메뉴 막대에 남은 시간이 떠요.")
            HStack {
                Button("25분") { focus.start(minutes: 25) }
                Button("50분") { focus.start(minutes: 50) }
                if VoiceAssistant.developer { Button("1분 테스트") { focus.start(minutes: 1) } }
            }
        case .running, .paused:
            Text(FocusTimer.format(focus.remaining))
                .font(.system(size: 38, weight: .semibold)).monospacedDigit()
                .foregroundStyle(focus.state == .idle ? .secondary : .primary)
                .frame(maxWidth: .infinity)
            HStack {
                if case .paused = focus.state {
                    Button("계속") { focus.resume() }
                } else {
                    Button("일시정지") { focus.pause() }
                }
                Button("멈추기") { focus.stop() }
            }
            .frame(maxWidth: .infinity)
        }
        Divider()
        BlockerRow(blocker: focus.blocker, focusing: focus.state != .idle)
    }

    @ViewBuilder private var remindPage: some View {
        if remindItems.isEmpty {
            Hint("\"30분 뒤에 알려줘\", \"3시에 회의 알려줘\", \"매일 9시에 약 먹으라고 해줘\"처럼 말하면 생겨요.")
        } else {
            ForEach(remindItems) { item in ItemRow(text: Reminders.describe(item)) { reminders.remove(id: item.id) } }
        }
    }

    @ViewBuilder private var habitPage: some View {
        if habitItems.isEmpty {
            Hint("\"1시간마다 물 마시라고 해줘\"처럼 말하면 생겨요. 알림 뒤에 \"마셨어\"라고 하면 기록돼요.")
        } else {
            ForEach(habitItems) { item in ItemRow(text: Reminders.describe(item)) { reminders.remove(id: item.id) } }
        }
        let stats = reminders.stats()
        if !stats.isEmpty {
            Card {
                Text("기록").font(.caption2).foregroundStyle(.secondary)
                ForEach(stats, id: \.name) { s in
                    HStack {
                        Text(s.name).font(.callout)
                        Spacer()
                        Text("오늘 \(s.today)번 · 7일 \(s.week)번").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private var awayPage: some View {
        if awayGuard.isOn {
            Label("감시 중 (웹캠 켜짐)", systemImage: "eye.fill").foregroundStyle(.orange)
            Button("끄기") { awayGuard.stop() }
        } else {
            Hint("\"자리 비울게\"라고 말하면 화면이 잠기고, 누가 화면을 보면 경고해요. 잠금을 풀면 꺼져요.")
            if VoiceAssistant.developer {
                Button("화면 잠그지 않고 켜기 (시험용)") { Task { _ = await awayGuard.start(lockScreen: false) } }
            }
        }
    }

    enum SettingsTab: String, CaseIterable { case basic = "기본", persona = "성격", keys = "키·목소리", info = "정보" }

    /// Settings split into four tabs; opens where something still needs doing.
    @ViewBuilder private var settingsPage: some View {
        Picker("", selection: $settingsTab) {
            ForEach(SettingsTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .onAppear {
            var needsCode = false
            switch License.shared.state {
            case .missing, .problem: needsCode = true
            default: break
            }
            if needsCode { settingsTab = .info }
            else if KeyStore.load() == nil { settingsTab = .keys }
            else { settingsTab = .basic }
        }
        switch settingsTab {
        case .basic:
            Toggle("\"\(WakeListener.wakeName)\" 하고 부르기", isOn: $wake.enabled)
            if wake.enabled && !wake.status.isEmpty {
                Text(wake.status).font(.caption2).foregroundStyle(.secondary)
            }
            NameSection { wake.nameChanged() }
            Divider()
            Toggle("화면에 클짱이 얼굴 보이기", isOn: $screenFace.enabled)
        case .persona:
            PersonaSection()
        case .keys:
            Text("내 Claude 키 (꼭 필요)").font(.caption).bold()
            Hint("클짱이는 Claude Haiku가 대답해요. 내 Claude API 키를 넣어야 말을 알아들어요. 사용료는 Anthropic에 직접 내요.")
            KeySection(slot: .anthropic, title: "Claude", placeholder: "sk-ant-...") {
                hasClaudeKey = KeyStore.load() != nil
            }
            Link("키 만드는 법 보기", destination: URL(string: "https://tech-bgs.github.io/klzzangi/#key")!)
                .font(.caption)
            Divider()
            VoiceSection(voiceOut: voice.voiceOut)
            if VoiceAssistant.developer {
                Divider()
                KeySection(slot: .fal, title: "사진 편집 (fal)", placeholder: "fal 키")
            }
        case .info:
            LicenseSection()
            UpdateSection(board: board)
            if !board.isConnected {
                Divider()
                Button("보드 다시 찾기") { board.connect() }
            }
        }
    }
}

// MARK: Small building blocks of the menu

/// 설치 확인: the 리틀리 order number + the mail paid with, once. Hidden while selling is off or for free users.
struct LicenseSection: View {
    @ObservedObject private var license = License.shared
    @State private var order = ""
    @State private var email = ""

    private var canSend: Bool {
        !order.filter(\.isNumber).isEmpty && email.contains("@") && license.state != .checking
    }

    var body: some View {
        switch license.state {
        case .free:
            EmptyView()
        case .ok:
            HStack {
                Label("구매 확인됨", systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("지우기") { license.remove() }.font(.caption)
            }
            Divider()
        case .missing, .checking, .problem:
            Text("구매 확인 (꼭 필요)").font(.caption).bold()
            Hint("리틀리에서 결제하면 카카오톡 알림톡으로 주문번호(숫자 16자리)가 와요. 주문번호와 결제할 때 넣은 메일을 넣어요. 보드를 USB로 연결한 채로 넣어야 해요. 주문 1건으로 보드 1대를 써요.")
            TextField("주문번호 (숫자 16자리)", text: $order)
                .textFieldStyle(.roundedBorder)
            HStack {
                TextField("결제할 때 넣은 메일", text: $email)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if canSend { license.enter(order: order, email: email) } }
                Button("확인") { license.enter(order: order, email: email) }
                    .disabled(!canSend)
            }
            if license.state == .checking {
                Text("확인하는 중…").font(.caption2).foregroundStyle(.secondary)
            }
            if case .problem(let why) = license.state {
                Text(why).font(.caption2).foregroundStyle(.red)
            }
            Link("구매하기 (9,900원)", destination: License.buyURL).font(.caption)
            Divider()
        }
    }
}

/// "부를 이름": the user names their robot ("클짱이") and calls it by that name ("클짱아, 날씨 어때").
/// Empty = the default "헤이 클로드".
struct NameSection: View {
    let onChange: () -> Void
    @State private var text = UserDefaults.standard.string(forKey: WakeName.key) ?? ""
    @State private var saved = WakeName.custom

    var body: some View {
        Text("부를 이름").font(.caption).bold()
        HStack {
            TextField("비우면 클짱이", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            Button("저장", action: save)
        }
        if let saved {
            Hint("이제 \"\(WakeName.forms(of: saved).sorted { $0.count < $1.count }.prefix(3).joined(separator: "\", \""))\" 하고 부르면 대답해요. 앞에 \"헤이\"를 붙여도 돼요.")
        } else {
            Hint("원하는 이름을 넣으면 그 이름으로 불러요. 세 글자 이상이 잘 알아들어요. 너무 흔한 말은 TV 소리에도 깰 수 있어요.")
        }
    }

    private func save() {
        UserDefaults.standard.set(text.trimmingCharacters(in: .whitespacesAndNewlines), forKey: WakeName.key)
        saved = WakeName.custom
        onChange()
    }
}

/// 클짱이 colours (the yellow of the robot, a little deeper so it reads on white menus).
enum Brand {
    static let amber = Color(red: 0.96, green: 0.63, blue: 0.06)
    static let yellow = Color(red: 1.0, green: 0.84, blue: 0.30)
    static let ink = Color(red: 0.15, green: 0.16, blue: 0.19)
}

struct Tile: View {
    let icon: String
    let title: String
    let subtitle: String
    var active = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(active ? Brand.amber : Brand.yellow.opacity(0.35))
                    Image(systemName: icon).font(.system(size: 14, weight: .bold))
                        .foregroundStyle(active ? Color.white : Brand.amber)
                }
                .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .stroke(active ? Brand.amber : Color.primary.opacity(0.08), lineWidth: active ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }
}


struct StatusPill: View {
    let color: Color
    let text: String
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Brand.ink)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(Color.white.opacity(0.75)))
    }
}

/// The user's own personality / way of talking for 클짱이, and what it calls the user.
struct PersonaSection: View {
    @State private var userName = UserDefaults.standard.string(forKey: Persona.callKey) ?? ""
    @State private var style = UserDefaults.standard.string(forKey: Persona.styleKey) ?? ""
    @State private var savedNote = ""

    var body: some View {
        Text("성격·말투").font(.caption).bold()
        TextEditor(text: $style)
            .font(.caption)
            .frame(height: 64)
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
            .overlay(alignment: .topLeading) {
                if style.isEmpty {
                    Text("예: 너는 경상도 사람이라 경상도 사투리를 써. 무뚝뚝해도 속은 따뜻해.")
                        .font(.caption).foregroundStyle(.tertiary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .allowsHitTesting(false)
                }
            }
        Text("나를 부르는 말").font(.caption).bold()
        HStack {
            TextField("예: 형님, 대표님 (비우면 안 불러요)", text: $userName)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            Button("저장", action: save)
        }
        Hint(savedNote.isEmpty ? "비워 두면 친구처럼 편한 반말로 말해요. 다 쓰고 저장을 누르세요." : savedNote)
    }

    private func save() {
        UserDefaults.standard.set(style.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Persona.styleKey)
        UserDefaults.standard.set(userName.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Persona.callKey)
        savedNote = "저장했어요. 다음 대답부터 이 성격으로 말해요."
    }
}

struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct Card<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 4) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
    }
}

struct ItemRow: View {
    let text: String
    let remove: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: remove) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.borderless).help("지우기")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
    }
}

/// Lets the user paste their own API key; it goes straight into the Keychain.
struct KeySection: View {
    let slot: KeyStore.Slot
    let title: String
    let placeholder: String
    var onChange: () -> Void = {}
    @State private var hasKey = false
    @State private var draft = ""

    var body: some View {
        Group {
            if hasKey {
                HStack {
                    Label("\(title) 키 저장됨", systemImage: "key.fill").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("키 지우기") {
                        KeyStore.delete(slot)
                        hasKey = false
                        onChange()
                    }
                    .font(.caption)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(title) API 키를 붙여넣으세요").font(.caption)
                    SecureField(placeholder, text: $draft)
                    Button("저장") {
                        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !key.isEmpty, KeyStore.save(key, slot) {
                            hasKey = true
                            onChange()
                        }
                        draft = ""
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .onAppear { hasKey = KeyStore.load(slot) != nil }
    }
}

/// Voice settings. Everyone: optional Google HD voice (Mac voice is the default).
/// Developer's Mac only: ElevenLabs.
struct VoiceSection: View {
    @ObservedObject var voiceOut: VoiceOut

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if VoiceAssistant.developer {
                elevenLabs
                Divider()
            }
            Text("목소리 (선택)").font(.caption).bold()
            Hint("기본은 맥 목소리예요. 구글 클라우드 키를 넣으면 더 자연스러운 HD 목소리로 말해요. 한 달 100만 자까지 무료예요.")
            KeySection(slot: .googleTTS, title: "구글 HD 목소리", placeholder: "구글 클라우드 API 키") {
                voiceOut.loadGoogleVoices()
            }
            if KeyStore.load(.googleTTS) == nil || voiceOut.googleVoices.isEmpty {
                GoogleKeySteps()
            }
            if KeyStore.load(.googleTTS) != nil {
                Toggle("구글 HD 목소리 쓰기", isOn: $voiceOut.googleOn).font(.caption)
                if !voiceOut.googleVoices.isEmpty {
                    Picker("구글 목소리", selection: $voiceOut.googleVoice) {
                        ForEach(voiceOut.googleVoices, id: \.self) { name in
                            Text(name.replacingOccurrences(of: "ko-KR-Chirp3-HD-", with: "")).tag(name)
                        }
                    }
                    .font(.caption)
                }
            }
            if !voiceOut.lastError.isEmpty {
                Text(voiceOut.lastError).font(.caption2).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if VoiceAssistant.developer && voiceOut.voices.isEmpty { voiceOut.loadVoices() }
            if voiceOut.googleVoices.isEmpty { voiceOut.loadGoogleVoices() }
        }
    }

    /// ElevenLabs key + which of the account's voices to use (developer only).
    @ViewBuilder private var elevenLabs: some View {
        KeySection(slot: .elevenLabs, title: "ElevenLabs", placeholder: "ElevenLabs 키") {
            voiceOut.loadVoices()
        }
        if !voiceOut.voices.isEmpty {
            Picker("목소리", selection: $voiceOut.selectedVoiceID) {
                ForEach(voiceOut.voices) { v in Text(v.name).tag(v.voice_id) }
            }
            .font(.caption)
        } else if KeyStore.load(.elevenLabs) != nil {
            // Works even when the key cannot read the voice list (text-to-speech permission only).
            VStack(alignment: .leading, spacing: 4) {
                Text("목소리 ID 직접 입력").font(.caption)
                TextField("예: 5YNYBvUfTmaOVgh6BprD", text: $voiceOut.selectedVoiceID)
                    .font(.caption)
            }
        }
    }
}

/// The three Google Cloud pages a customer needs, in order, each opened directly.
struct GoogleKeySteps: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("구글 키 만들기 (구글 계정으로 로그인한 채로 차례대로 누르세요)")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("① 카드 등록 (한 달 100만 자 무료)",
                 destination: URL(string: "https://console.cloud.google.com/billing")!)
            Link("② 음성 기능 켜기 → '사용' 누르기",
                 destination: URL(string: "https://console.cloud.google.com/apis/library/texttospeech.googleapis.com")!)
            Link("③ 키 만들기 → '사용자 인증 정보 만들기' → 'API 키'",
                 destination: URL(string: "https://console.cloud.google.com/apis/credentials")!)
            Text("③에서 'API 제한' 칸이 나오면 Cloud Text-to-Speech API를 고르세요. 만든 키를 복사해서 위 칸에 붙여 넣으면 끝이에요.")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }
}

/// Focus blocking switch and what it has done so far.
struct BlockerRow: View {
    @ObservedObject var blocker: DistractionBlocker
    let focusing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("집중할 때 딴짓 사이트 닫기", isOn: $blocker.enabled).font(.caption)
            if blocker.enabled {
                Text("유튜브·넷플릭스·인스타·X·틱톡·트위치·페이스북·레딧 (유튜브 스튜디오는 허용)")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if focusing && blocker.closedCount > 0 {
                Text("이번 집중에서 닫은 탭: \(blocker.closedCount)개").font(.caption2)
            }
            if !blocker.lastProblem.isEmpty {
                Text(blocker.lastProblem).font(.caption2).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
