import AppKit
import Foundation

/// Focus timer. The Mac keeps the real time; the board shows it with its own countdown card.
@MainActor
final class FocusTimer: ObservableObject {
    enum State: Equatable {
        case idle
        case running(end: Date, total: Int)
        case paused(remaining: Int, total: Int)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var remaining: Int = 0
    private var tick: Timer?
    private let board: BoardLink
    let blocker: DistractionBlocker

    init(board: BoardLink, blocker: DistractionBlocker) {
        self.board = board
        self.blocker = blocker
        // When a distracting tab gets closed, show a short "stop that" face, then the timer again.
        blocker.onBlocked = { [weak self] in
            guard let self else { return }
            self.board.send("turn_off_scroll")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.state != .idle else { return }
                self.redraw()
            }
        }
    }

    func start(minutes: Int) {
        let total = minutes * 60
        state = .running(end: Date().addingTimeInterval(TimeInterval(total)), total: total)
        remaining = total
        board.send("UI/timer?focus:FOCUS|\(total)|\(total)|\(minutes) MIN|run|0")
        startTicking()
        blocker.start()
    }

    func pause() {
        guard case .running(let end, let total) = state else { return }
        let left = max(0, Int(end.timeIntervalSinceNow.rounded()))
        state = .paused(remaining: left, total: total)
        remaining = left
        tick?.invalidate()
        blocker.stop()
        board.send("UI/timer?focus:FOCUS|\(left)|\(total)|PAUSED|pause|0")
    }

    func resume() {
        guard case .paused(let left, let total) = state else { return }
        state = .running(end: Date().addingTimeInterval(TimeInterval(left)), total: total)
        board.send("UI/timer?focus:FOCUS|\(left)|\(total)|FOCUS|run|0")
        startTicking()
        blocker.start(keepCount: true)
    }

    /// Puts the timer back on the board (after a face or question covered it), or clears the screen.
    func redraw() {
        switch state {
        case .running(let end, let total):
            let left = max(0, Int(end.timeIntervalSinceNow.rounded()))
            board.send("UI/timer?focus:FOCUS|\(left)|\(total)|FOCUS|run|0")
        case .paused(let left, let total):
            board.send("UI/timer?focus:FOCUS|\(left)|\(total)|PAUSED|pause|0")
        case .idle:
            // CLEAR only removes cards; the face must be told to rest, or a talking face keeps talking.
            board.send("CLEAR")
            board.send("idle_01_loop")
        }
    }

    func stop() {
        tick?.invalidate()
        blocker.stop()
        state = .idle
        remaining = 0
        board.send("CLEAR")
        board.send("idle_01_loop")
    }

    private func startTicking() {
        tick?.invalidate()
        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
    }

    private func update() {
        guard case .running(let end, _) = state else { return }
        remaining = max(0, Int(end.timeIntervalSinceNow.rounded()))
        if remaining == 0 { finish() }
    }

    private func finish() {
        tick?.invalidate()
        blocker.stop()
        state = .idle
        board.send("trophy")
        NSSound(named: "Glass")?.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.state == .idle else { return }
            self.board.send("CLEAR")
            self.board.send("idle_01_loop")
        }
    }

    static func format(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
