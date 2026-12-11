import AppKit
import Foundation

/// Reminders and habits, set by voice.
///   * once  : "30분 뒤에 알려줘", "3시에 회의 알려줘"
///   * daily : "매일 아침 9시에 약 먹으라고 해줘"
///   * habit : "1시간마다 물 마시라고 해줘" (repeats every N minutes; "마셨어" is logged)
/// Saved in ~/Library/Application Support/DeskDog/reminders.json, so they survive a restart.
@MainActor
final class Reminders: ObservableObject {
    enum Kind: Codable, Equatable {
        case once
        case daily(hour: Int, minute: Int)
        case every(minutes: Int)
    }

    struct Item: Codable, Identifiable, Equatable {
        var id = UUID()
        var text: String          // what to say, e.g. "물 마실 시간이야"
        var habit: String?        // habit name for logging, e.g. "물 마시기"
        var kind: Kind
        var next: Date
    }

    private struct Saved: Codable {
        var items: [Item]
        var log: [String: [Date]]
    }

    @Published private(set) var items: [Item] = []
    /// Habit name -> times the user said it was done.
    @Published private(set) var log: [String: [Date]] = [:]
    /// The last habit DeskDog reminded about ("마셨어" right after it means that one).
    private(set) var lastHabitAlert: (name: String, at: Date)?

    /// Shows and says the reminder. Returns false if DeskDog is busy (talking, listening,
    /// away guard on): the reminder then waits for the next check.
    var fire: (Item) -> Bool = { _ in false }

    private var timer: Timer?
    private let file: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DeskDog", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("reminders.json")
    }()

    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return c
    }()

    init() {
        load()
    }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
        check()
    }

    // MARK: Adding / removing

    func addOnce(text: String, at date: Date) -> Item {
        add(Item(text: Self.sayable(text, habit: nil), habit: nil, kind: .once, next: date))
    }

    func addDaily(text: String, hour: Int, minute: Int) -> Item {
        add(Item(text: Self.sayable(text, habit: nil), habit: nil, kind: .daily(hour: hour, minute: minute),
                 next: Self.nextDaily(hour: hour, minute: minute, after: Date())))
    }

    func addHabit(name: String, text: String, everyMinutes: Int) -> Item {
        let name = Self.clean(name).isEmpty ? "습관" : Self.clean(name)
        // One reminder per habit: setting it again replaces the old interval.
        items.removeAll { $0.habit == name && $0.kind != .once }
        return add(Item(text: Self.sayable(text, habit: name), habit: name, kind: .every(minutes: everyMinutes),
                        next: Date().addingTimeInterval(TimeInterval(everyMinutes * 60))))
    }

    /// The AI sometimes leaks tool-call markup ("<parameter name=...>") into the words.
    /// Strip any <...> tags and stray brackets, and trim.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]*>?", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[<>]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Words to say out loud: cleaned, and a plain default when nothing sensible is left
    /// (or when only the habit name itself is left).
    static func sayable(_ text: String, habit: String?) -> String {
        let t = clean(text)
        if let habit, t.isEmpty || t == habit { return "\(habit) 할 시간이야. 하면 말해 줘." }
        return t.isEmpty ? "알림 시간이야." : t
    }

    private func add(_ item: Item) -> Item {
        items.append(item)
        items.sort { $0.next < $1.next }
        save()
        print("[remind] added \(item.kind) '\(item.text)' next \(item.next)")
        return item
    }

    /// What `remove(matching:)` would remove (never everything: an empty query finds nothing).
    func find(_ query: String) -> [Item] {
        let q = query.replacingOccurrences(of: " ", with: "")
        return q.isEmpty ? [] : items.filter { Self.matches($0, q) }
    }

    /// Removes reminders whose text or habit name contains `query` (empty = all).
    func remove(matching query: String) -> [Item] {
        let q = query.replacingOccurrences(of: " ", with: "")
        let gone = items.filter { q.isEmpty || Self.matches($0, q) }
        items.removeAll { gone.contains($0) }
        save()
        print("[remind] removed \(gone.count) by voice")
        return gone
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        print("[remind] removed 1 in the menu")
        save()
    }

    private static func matches(_ item: Item, _ q: String) -> Bool {
        let t = item.text.replacingOccurrences(of: " ", with: "")
        let h = (item.habit ?? "").replacingOccurrences(of: " ", with: "")
        return t.contains(q) || (!h.isEmpty && (h.contains(q) || q.contains(h)))
    }

    // MARK: Habit log

    /// Logs "done". With no name, the habit DeskDog reminded about most recently (last 3 hours).
    func logDone(habit: String?) -> String? {
        var name = habit?.trimmingCharacters(in: .whitespaces) ?? ""
        if name.isEmpty, let last = lastHabitAlert, Date().timeIntervalSince(last.at) < 3 * 3600 {
            name = last.name
        }
        guard !name.isEmpty else { return nil }
        // Use the stored habit's exact name when it matches ("물" -> "물 마시기").
        let q = name.replacingOccurrences(of: " ", with: "")
        if let known = Set(items.compactMap(\.habit) + Array(log.keys)).first(where: {
            let k = $0.replacingOccurrences(of: " ", with: "")
            return k.contains(q) || q.contains(k)
        }) {
            name = known
        }
        log[name, default: []].append(Date())
        save()
        print("[remind] done: \(name)")
        return name
    }

    /// A habit with this name exists (or, with no name, one was just reminded).
    func knowsHabit(_ name: String) -> Bool {
        let q = name.replacingOccurrences(of: " ", with: "")
        if q.isEmpty { return lastHabitAlert.map { Date().timeIntervalSince($0.at) < 3 * 3600 } ?? false }
        return Set(items.compactMap(\.habit) + Array(log.keys)).contains {
            let k = $0.replacingOccurrences(of: " ", with: "")
            return k.contains(q) || q.contains(k)
        }
    }

    /// Times done today and in the last 7 days, per habit.
    func stats() -> [(name: String, today: Int, week: Int)] {
        let cal = Self.calendar
        let now = Date()
        let startToday = cal.startOfDay(for: now)
        let weekStart = cal.date(byAdding: .day, value: -6, to: startToday)!
        let names = Set(items.compactMap(\.habit) + Array(log.keys))
        return names.sorted().map { name in
            let times = log[name] ?? []
            return (name, times.filter { $0 >= startToday }.count, times.filter { $0 >= weekStart }.count)
        }
    }

    // MARK: Checking

    private func check() {
        let now = Date()
        var changed = false
        for item in items where item.next <= now {
            let late = now.timeIntervalSince(item.next)
            // A daily or habit reminder missed by a long time (Mac was asleep) is skipped,
            // not said hours late; a one-time reminder is still said (it was asked for once).
            if item.kind != .once && late > 30 * 60 {
                reschedule(item, from: now)
                changed = true
                continue
            }
            guard fire(item) else { continue }       // busy: try again on the next check
            if let h = item.habit { lastHabitAlert = (h, now) }
            if item.kind == .once {
                items.removeAll { $0.id == item.id }
            } else {
                reschedule(item, from: now)
            }
            changed = true
        }
        if changed {
            items.sort { $0.next < $1.next }
            save()
        }
    }

    private func reschedule(_ item: Item, from now: Date) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        switch item.kind {
        case .once:
            items.remove(at: i)
        case .daily(let h, let m):
            items[i].next = Self.nextDaily(hour: h, minute: m, after: now)
        case .every(let minutes):
            items[i].next = now.addingTimeInterval(TimeInterval(minutes * 60))
        }
    }

    static func nextDaily(hour: Int, minute: Int, after date: Date) -> Date {
        let cal = calendar
        var c = cal.dateComponents([.year, .month, .day], from: date)
        c.hour = hour
        c.minute = minute
        c.second = 0
        let today = cal.date(from: c)!
        return today > date ? today : cal.date(byAdding: .day, value: 1, to: today)!
    }

    // MARK: Words for the AI and the menu

    static func describe(_ item: Item) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.timeZone = calendar.timeZone
        f.dateFormat = "M월 d일 a h시 m분"
        switch item.kind {
        case .once:
            return "\(f.string(from: item.next))에 한 번: \(item.text)"
        case .daily(let h, let m):
            return "매일 \(h)시 \(m)분: \(item.text)"
        case .every(let minutes):
            let every = minutes % 60 == 0 ? "\(minutes / 60)시간" : "\(minutes)분"
            f.dateFormat = "a h시 m분"
            return "\(every)마다 (\(item.habit ?? "습관")), 다음 \(f.string(from: item.next)): \(item.text)"
        }
    }

    // MARK: Saving

    private func load() {
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        // Repair words saved before the cleaning existed.
        items = saved.items.map { item in
            var it = item
            if let h = it.habit { it.habit = Self.clean(h).isEmpty ? "습관" : Self.clean(h) }
            it.text = Self.sayable(it.text, habit: it.habit)
            return it
        }.sorted { $0.next < $1.next }
        log = saved.log
        print("[remind] loaded \(items.count) reminders")
    }

    private func save() {
        // Keep the log small: 60 days.
        let cutoff = Date().addingTimeInterval(-60 * 86400)
        for k in log.keys { log[k] = log[k]?.filter { $0 >= cutoff } }
        if let data = try? JSONEncoder().encode(Saved(items: items, log: log)) {
            try? data.write(to: file, options: .atomic)
        }
    }
}
