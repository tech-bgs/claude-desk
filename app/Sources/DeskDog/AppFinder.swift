import Foundation

/// Finds the app (or website) the user means, from spoken Korean: Korean names, English names said
/// in Korean ("텔레그램" for Telegram) and slightly misheard words ("그럼" for 크롬).
enum AppFinder {
    enum Found: Equatable {
        case app(name: String, url: URL)     // name: how to say it
        case site(name: String, url: URL)
    }

    static let folders = ["/Applications", "/Applications/Utilities", "/System/Applications",
                          "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]

    struct App { let file: String; let url: URL; let names: [String] }

    /// Every app on this Mac with all the names it may be called.
    static func installed() -> [App] {
        var seen = Set<String>()
        return folders.flatMap { folder -> [App] in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).compactMap { f in
                guard f.hasSuffix(".app"), !f.hasPrefix("."), seen.insert(f).inserted else { return nil }
                let base = String(f.dropLast(4))
                let url = URL(fileURLWithPath: folder).appendingPathComponent(f)
                var names = [base, FileManager.default.displayName(atPath: url.path)] + koreanNames(url)
                names += spoken[base] ?? []
                return App(file: base, url: url, names: names)
            }
        }
    }

    /// `said` in order of trust: the name the AI picked out, then the whole sentence.
    static func find(_ said: [String], in apps: [App] = installed()) -> Found? {
        let words = said.map(strip).filter { !$0.isEmpty }
        // 1. Exactly a name of an app here.
        for w in words {
            if let a = apps.first(where: { $0.names.contains { key($0) == w } }) { return .app(name: display(a, w), url: a.url) }
        }
        // 2. A website everybody knows.
        for w in words {
            if let s = sites.first(where: { $0.names.contains(w) }) { return .site(name: s.names[0], url: URL(string: s.url)!) }
        }
        // A known app that is not on this Mac: do not open something that merely sounds alike.
        if words.contains(where: notHere) { return nil }
        // 3. Part of a name ("파이널" for 파이널컷, "엑셀" for Microsoft Excel).
        for w in words where w.count >= 2 {
            let hits = apps.filter { $0.names.contains { n in let k = key(n); return k.count >= 2 && (k.hasPrefix(w) || (w.count >= 3 && k.contains(w)) || (k.count >= 3 && w.hasPrefix(k))) } }
            if let a = hits.min(by: { $0.file.count < $1.file.count }) { return .app(name: display(a, w), url: a.url) }
        }
        // 4. Sounds alike.
        for w in words where w.count >= 2 {
            var best: (score: Double, found: Found)?
            func consider(_ score: Double, _ f: Found) { if score < (best?.score ?? 9) { best = (score, f) } }
            for a in apps { for n in a.names { consider(distance(w, key(n)), .app(name: display(a, n), url: a.url)) } }
            for s in sites { for n in s.names { consider(distance(w, n), .site(name: s.names[0], url: URL(string: s.url)!)) } }
            if let b = best, b.score <= 0.34 { return b.found }
        }
        return nil
    }

    /// A well-known app name (used after the installed apps were searched).
    static func notHere(_ word: String) -> Bool { spoken.values.contains { $0.contains { key($0) == word } } }

    // MARK: Names

    private static func display(_ a: App, _ heard: String) -> String {
        a.names.first { n in n.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) } } ?? a.file
    }

    private static func koreanNames(_ url: URL) -> [String] {
        let res = url.appendingPathComponent("Contents/Resources")
        let table = NSDictionary(contentsOf: res.appendingPathComponent("InfoPlist.loctable"))?["ko"] as? NSDictionary
        let strings = ["ko.lproj", "Korean.lproj"].compactMap {
            NSDictionary(contentsOf: res.appendingPathComponent("\($0)/InfoPlist.strings"))
        }
        return ([table].compactMap { $0 } + strings).flatMap { d in
            ["CFBundleDisplayName", "CFBundleName"].compactMap { d[$0] as? String }
        }
    }

    static func key(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// The bare name out of a sentence ("크롬 좀 열어 줘" -> "크롬").
    static func strip(_ s: String) -> String {
        var t = " " + s.precomposedStringWithCanonicalMapping.lowercased() + " "
        t = t.replacingOccurrences(of: "[^\\p{L}\\p{N} ]", with: " ", options: .regularExpression)
        for w in ["열어\\s*(줘|줄래|주세요|봐|라|보자)?", "켜\\s*(줘|줄래|주세요|봐|라|보자)?", "틀어\\s*(줘|줄래|주세요|봐|라)?",
                  "실행\\s*(해|시켜)?\\s*(줘|줄래|주세요|봐|라)?", "띄워\\s*(줘|줄래|주세요|봐|라)?", "꺼\\s*(줘|줄래|주세요|라)?",
                  "닫아\\s*(줘|줄래|주세요)?", "종료\\s*(해|시켜)?\\s*(줘|줄래|주세요|라)?", "들어가\\s*(줘|자|봐)?", "해\\s*줘"] {
            t = t.replacingOccurrences(of: "\\s\(w)\\s", with: " ", options: .regularExpression)
        }
        for w in ["헤이", "혹시", "지금", "좀", "한번", "그", "저", "앱", "어플", "프로그램", "사이트", "홈페이지"] {
            t = t.replacingOccurrences(of: " \(w)(을|를|에|으로|로)? ", with: " ", options: .regularExpression)
        }
        t = t.trimmingCharacters(in: .whitespaces)
        for end in ["어플", "앱"] where t.count > end.count + 1 && t.hasSuffix(end) { t = String(t.dropLast(end.count)) }
        return key(t)
    }

    // MARK: Sound

    /// 0 = the same, 1 = nothing alike. Korean is compared letter by letter (ㅋㅡㄹㅗㅁ); Korean
    /// against English by the consonants only.
    static func distance(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 1 }
        if hangul(a) == hangul(b) {
            let x = hangul(a) ? jamo(a) : Array(a.unicodeScalars).map(\.value), y = hangul(b) ? jamo(b) : Array(b.unicodeScalars).map(\.value)
            // Short words must not match by luck.
            guard abs(x.count - y.count) <= 2 else { return 1 }
            return Double(edits(x, y)) / Double(max(x.count, y.count))
        }
        let x = consonants(a), y = consonants(b)
        // Only close matches: consonants alone say little.
        guard x.count >= 4, y.count >= 4, edits(x, y) <= x.count / 5 else { return 1 }
        return Double(edits(x, y)) / Double(max(x.count, y.count)) * 1.1 + 0.05
    }

    private static func hangul(_ s: String) -> Bool { s.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) } }

    /// Syllables into letters; tense, aspirated and plain consonants sound alike, so do some vowels.
    private static func jamo(_ s: String) -> [UInt32] {
        let first: [UInt32] = [0, 0, 2, 3, 3, 5, 6, 7, 7, 9, 9, 11, 12, 12, 12, 0, 3, 7, 18]
        var out: [UInt32] = []
        for u in s.unicodeScalars {
            guard (0xAC00...0xD7A3).contains(u.value) else { out.append(u.value); continue }
            let i = u.value - 0xAC00
            let v = (i / 28) % 21
            out.append(first[Int(i / 588)])
            out.append(100 + (v == 5 ? 1 : v == 7 ? 3 : v))      // ㅔ=ㅐ, ㅖ=ㅒ
            if i % 28 != 0 { out.append(200 + i % 28) }
        }
        return out
    }

    private static func consonants(_ s: String) -> [UInt32] {
        var out: [Character] = []
        if hangul(s) {
            let f: [Character?] = ["k", "k", "n", "t", "t", "r", "m", "p", "p", "s", "s", nil, "j", "j", "j", "k", "t", "p", "h"]
            let l: [Int: Character] = [1: "k", 2: "k", 4: "n", 7: "t", 8: "r", 16: "m", 17: "p", 19: "s", 20: "s", 21: "n", 22: "j", 23: "j", 24: "k", 25: "t", 26: "p"]
            for u in s.unicodeScalars where (0xAC00...0xD7A3).contains(u.value) {
                let i = Int(u.value - 0xAC00)
                if let c = f[i / 588] { out.append(c) }
                if let c = l[i % 28] { out.append(c) }
            }
        } else {
            let m: [Character: Character] = ["b": "p", "v": "p", "f": "p", "p": "p", "c": "k", "g": "k", "k": "k", "q": "k", "d": "t", "t": "t",
                                             "l": "r", "r": "r", "m": "m", "n": "n", "s": "s", "x": "s", "z": "j", "j": "j", "h": "h"]
            for c in s.replacingOccurrences(of: "ph", with: "p").replacingOccurrences(of: "ch", with: "j") { if let k = m[c] { out.append(k) } }
        }
        var squeezed: [UInt32] = []
        for c in out { let v = c.unicodeScalars.first!.value; if squeezed.last != v { squeezed.append(v) } }
        return squeezed
    }

    private static func edits(_ a: [UInt32], _ b: [UInt32]) -> Int {
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var prev = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let cur = row[j + 1]
                row[j + 1] = min(min(row[j + 1], row[j]) + 1, prev + (x == y ? 0 : 1))
                prev = cur
            }
        }
        return row[b.count]
    }

    // MARK: How people say them

    private static let spoken: [String: [String]] = [
        "Google Chrome": ["크롬", "구글 크롬"], "Safari": ["사파리"], "KakaoTalk": ["카카오톡", "카톡"],
        "ChatGPT": ["챗지피티", "챗GPT", "지피티", "쳇지피티"], "Claude": ["클로드", "크로드"], "Telegram": ["텔레그램"],
        "Final Cut Pro": ["파이널컷", "파이널 컷 프로", "파컷"], "CapCut": ["캡컷"], "Vrew": ["브루", "뷰루"],
        "BambuStudio": ["뱀부 스튜디오", "밤부 스튜디오", "뱀부"], "Visual Studio Code": ["비주얼 스튜디오 코드", "브이에스 코드", "VS코드"],
        "Arduino IDE": ["아두이노"], "Audacity": ["오다시티", "오데시티"], "OBS": ["오비에스"], "zoom.us": ["줌", "zoom"],
        "Microsoft Excel": ["엑셀"], "Microsoft Word": ["워드"], "Microsoft PowerPoint": ["파워포인트", "피피티"],
        "Splice": ["스플라이스"], "Ableton Live 12 Suite": ["에이블톤", "에이블톤 라이브"], "Xcode": ["엑스코드"], "Moises": ["모이세스"],
        "Voicemod": ["보이스모드"], "Magnet": ["마그넷"], "IINA": ["이나", "아이나"], "Snipaste": ["스닙페이스트"],
        "CleanMyMac_5": ["클린마이맥"], "Synthesizer V Studio 2 Pro": ["신디사이저브이", "신스브이"], "Omnisphere": ["옴니스피어"], "UJAM": ["유잼"], "Waves Central": ["웨이브스", "웨이브스 센트럴"],
        "logioptionsplus": ["로지 옵션", "로지텍 옵션"], "M5Burner": ["엠파이브 버너"], "Maono Link": ["마오노 링크"], "Taby": ["태비"],
        "Slack": ["슬랙"], "Discord": ["디스코드"], "Notion": ["노션"], "Figma": ["피그마"], "Spotify": ["스포티파이"],
        "Adobe Photoshop 2026": ["포토샵"], "Adobe Premiere Pro 2026": ["프리미어", "프리미어 프로"], "Firefox": ["파이어폭스"], "Microsoft Edge": ["엣지"],
        "Notes": ["메모", "메모장"], "Calculator": ["계산기"], "Calendar": ["캘린더", "달력"], "Mail": ["메일"], "Photos": ["사진", "사진첩"],
        "Music": ["음악", "애플뮤직"], "Maps": ["지도"], "Messages": ["메시지", "문자"], "System Settings": ["설정", "시스템 설정", "환경설정"],
        "Reminders": ["미리 알림"], "Terminal": ["터미널"], "Preview": ["미리보기"], "TextEdit": ["텍스트 편집기"], "Weather": ["날씨"],
        "Clock": ["시계"], "VoiceMemos": ["음성 메모", "녹음기"], "QuickTime Player": ["퀵타임"], "Photo Booth": ["포토 부스"], "FaceTime": ["페이스타임"],
        "App Store": ["앱스토어"], "Contacts": ["연락처"], "Dictionary": ["사전"], "Stickies": ["스티커 메모", "스티커"], "Podcasts": ["팟캐스트"],
        "Books": ["책"], "News": ["뉴스"], "Stocks": ["주식"], "Home": ["홈"], "TV": ["티비", "애플티비"], "Freeform": ["프리폼"], "Shortcuts": ["단축어"],
        "Activity Monitor": ["활성 상태 보기", "활동 모니터"], "Disk Utility": ["디스크 유틸리티"], "Passwords": ["암호"], "Chess": ["체스"], "FindMy": ["나의 찾기"],
    ]

    private struct Site { let names: [String]; let url: String }
    private static let sites: [Site] = [
        Site(names: ["유튜브스튜디오"], url: "https://studio.youtube.com"), Site(names: ["유튜브", "유투브", "youtube"], url: "https://www.youtube.com"),
        Site(names: ["네이버", "naver"], url: "https://www.naver.com"), Site(names: ["구글", "google"], url: "https://www.google.com"),
        Site(names: ["인스타그램", "인스타", "instagram"], url: "https://www.instagram.com"), Site(names: ["지메일", "gmail"], url: "https://mail.google.com"),
        Site(names: ["넷플릭스", "netflix"], url: "https://www.netflix.com"), Site(names: ["쿠팡"], url: "https://www.coupang.com"),
        Site(names: ["페이스북", "facebook"], url: "https://www.facebook.com"), Site(names: ["틱톡", "tiktok"], url: "https://www.tiktok.com"),
        Site(names: ["다음"], url: "https://www.daum.net"), Site(names: ["깃허브", "github"], url: "https://github.com"),
        Site(names: ["구글드라이브", "드라이브"], url: "https://drive.google.com"), Site(names: ["네이버지도"], url: "https://map.naver.com"),
        Site(names: ["네이버메일"], url: "https://mail.naver.com"), Site(names: ["네이버블로그", "블로그"], url: "https://blog.naver.com"),
        Site(names: ["알리익스프레스", "알리"], url: "https://www.aliexpress.com"), Site(names: ["위키백과"], url: "https://ko.wikipedia.org"),
        Site(names: ["멜론"], url: "https://www.melon.com"), Site(names: ["디즈니플러스"], url: "https://www.disneyplus.com"),
    ]
}
