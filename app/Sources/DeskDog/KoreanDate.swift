import Foundation

/// Works out the day and time of a spoken reminder. The small local AI only reads the hour; the day
/// is always found here, in the user's own words, so a wrong guess cannot ring on the wrong day.
enum KoreanDate {
    enum Outcome: Equatable {
        case date(Date)
        case past          // the user named today, and that time is over
        case unclear       // not a real date or time
    }

    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Seoul")!
        c.firstWeekday = 2      // weeks start on Monday ("다음 주 월요일")
        return c
    }()

    static func resolve(_ text: String, ampm: String, hour: Int, minute: Int, now: Date) -> Outcome {
        guard (0...24).contains(hour), (0...59).contains(minute) else { return .unclear }
        let today = calendar.startOfDay(for: now)
        let named: Date?
        switch day(in: text, today: today) {
        case .none: named = nil
        case .some(.none): return .unclear
        case .some(.some(let d)): named = d
        }
        func make(_ d: Date, _ h: Int) -> Date? {
            calendar.date(byAdding: .minute, value: h * 60 + minute, to: d)
        }
        let t = text.replacingOccurrences(of: " ", with: "")
        let midnight = hour == 24 || (hour == 12 && (t.contains("밤12시") || t.contains("자정") || t.contains("밤열두시")))
        let morning = ampm == "오전" || ["오전", "아침", "새벽"].contains { t.contains($0) }
        let evening = ampm == "오후" || ["오후", "저녁", "낮"].contains { t.contains($0) }
            || t.range(of: "밤[0-9일이세네다여열]", options: .regularExpression) != nil

        // Hours of the day it could mean.
        let hours: [Int]
        if midnight { hours = [24] }
        else if hour > 12 || hour == 0 { hours = [hour] }
        else if morning && !evening { hours = [hour == 12 ? 0 : hour] }
        else if evening { hours = [hour == 12 ? 12 : hour + 12] }
        else if hour == 12 { hours = [12] }
        else { hours = [hour, hour + 12] }

        guard let d = named else {
            // No day said: the next time it comes round.
            for offset in 0...1 {
                let base = calendar.date(byAdding: .day, value: offset, to: today)!
                for h in hours { if let x = make(base, h), x > now { return .date(x) } }
            }
            return .unclear
        }
        if d == today {
            for h in hours { if let x = make(d, h), x > now { return .date(x) } }
            return .past
        }
        // Another day without 오전/오후: 7–11 in the morning, 1–6 in the afternoon.
        let h = hours.count == 1 ? hours[0] : (hour >= 7 ? hour : hour + 12)
        guard let x = make(d, h) else { return .unclear }
        return x > now ? .date(x) : .past
    }

    /// nil: no day mentioned. .some(nil): mentioned but not a real date. Else: that day (0:00).
    private static func day(in text: String, today: Date) -> Date?? {
        func plus(_ n: Int) -> Date { calendar.date(byAdding: .day, value: n, to: today)! }
        let t = text.replacingOccurrences(of: " ", with: "")
        if t.contains("글피") { return plus(t.contains("그글피") ? 4 : 3) }
        if t.contains("내일모레") || t.contains("모레") { return plus(2) }
        if t.contains("내일") { return plus(1) }
        // "12월 3일"
        if let m = match(t, "([0-9]{1,2})월([0-9]{1,2})일"), let mo = Int(m[1]), let da = Int(m[2]) {
            return nextDate(month: mo, day: da, today: today)
        }
        if let m = match(t, "([0-9]{1,3})일(뒤|후|있다가)"), let n = Int(m[1]) { return plus(n) }
        for (w, n) in [("하루뒤", 1), ("하루후", 1), ("이틀뒤", 2), ("이틀후", 2), ("사흘뒤", 3), ("사흘후", 3),
                       ("나흘뒤", 4), ("일주일뒤", 7), ("일주일후", 7)] where t.contains(w) { return plus(n) }
        // "금요일", "이번 주 금요일", "다음 주 월요일"
        if let m = match(t, "(다다음주|다음주|담주|이번주)?([월화수목금토일])요일") {
            let want = ["월": 0, "화": 1, "수": 2, "목": 3, "금": 4, "토": 5, "일": 6][m[2]]!
            let have = (calendar.component(.weekday, from: today) + 5) % 7     // Monday = 0
            switch m[1] {
            case "다다음주": return plus(14 - have + want)
            case "다음주", "담주": return plus(7 - have + want)
            case "이번주": return plus(want - have)
            default: return plus((want - have + 7) % 7)
            }
        }
        // "25일"
        if let m = match(t, "(?<![0-9월])([0-9]{1,2})일(?!(뒤|후|간|동안|마다|있다가|요일))"), let da = Int(m[1]) {
            return nextDate(month: nil, day: da, today: today)
        }
        if t.contains("다음주") || t.contains("다음달") { return .some(nil) }   // which day?
        if t.contains("오늘") || t.contains("이따") { return today }
        return nil
    }

    /// The next time this date comes (this month or year first), or .some(nil) when it does not exist.
    private static func nextDate(month: Int?, day: Int, today: Date) -> Date?? {
        let c = calendar.dateComponents([.year, .month], from: today)
        for step in 0..<12 {
            var y = c.year!, mo = c.month!
            if let month { y += step; mo = month } else { mo += step; y += (mo - 1) / 12; mo = (mo - 1) % 12 + 1 }
            guard (1...12).contains(mo) else { return .some(nil) }
            if let d = calendar.date(from: DateComponents(year: y, month: mo, day: day)),
               calendar.component(.month, from: d) == mo, calendar.component(.day, from: d) == day, d >= today {
                return d
            }
        }
        return .some(nil)
    }

    private static func match(_ s: String, _ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }
}
