import AppKit
import Combine

/// Puts the dog (board and Mac screen) to sleep (the Zz face) when DeskDog has not been asked to do
/// anything for a while (no talking, no focus timer, no away guard). Using the Mac does not
/// count (the user is on it all day). Calling DeskDog wakes it up again.
@MainActor
final class IdleSleep: ObservableObject {
    /// How long everything must be quiet before the dog falls asleep.
    /// (A test can shorten it by opening the app with DESKDOG_SLEEP_SECONDS set.)
    static let after: TimeInterval =
        Double(ProcessInfo.processInfo.environment["DESKDOG_SLEEP_SECONDS"] ?? "") ?? 30

    @Published private(set) var asleep = false

    private let board: BoardLink
    private let focus: FocusTimer
    private let voice: VoiceAssistant
    private let awayGuard: AwayGuard
    private var lastActivity = Date()
    private var timer: Timer?
    private var watches: [AnyCancellable] = []

    init(board: BoardLink, focus: FocusTimer, voice: VoiceAssistant, awayGuard: AwayGuard) {
        self.board = board
        self.focus = focus
        self.voice = voice
        self.awayGuard = awayGuard
        // Anything DeskDog does counts as activity (and its own faces replace the sleep face).
        watches.append(voice.$phase.sink { [weak self] phase in
            if phase != .idle { self?.wokeByDeskDog() }
        })
        watches.append(focus.$state.sink { [weak self] state in
            if state != .idle { self?.wokeByDeskDog() }
        })
        watches.append(awayGuard.$isOn.dropFirst().sink { [weak self] _ in
            self?.wokeByDeskDog()
        })
        // The board restarts on its own face after a reconnect (cable moved, board rebooted).
        // If the dog was asleep, put the sleep face back once the board has settled.
        watches.append(board.$status.dropFirst().sink { [weak self] status in
            guard case .connected = status else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let self, self.asleep, self.board.isConnected else { return }
                print("[sleep] board reconnected while asleep: sleeping face again")
                self.board.send("CLEAR")
                self.board.send("sleeping_loop")
            }
        })
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    /// DeskDog heard its name (or anything else that should wake the dog).
    func poke() {
        wokeByDeskDog()
    }

    private func wokeByDeskDog() {
        lastActivity = Date()
        if asleep {
            asleep = false
            print("[sleep] woke up (DeskDog activity)")
        }
    }

    private func check() {
        let busy = voice.phase != .idle || focus.state != .idle || awayGuard.isOn
        if asleep { return }        // only DeskDog activity wakes it (see wokeByDeskDog)
        if busy { lastActivity = Date(); return }
        if Date().timeIntervalSince(lastActivity) >= Self.after {
            asleep = true
            print("[sleep] nothing for \(Int(Self.after)) s: sleeping face")
            board.send("CLEAR")
            board.send("sleeping_loop")
        }
    }
}
