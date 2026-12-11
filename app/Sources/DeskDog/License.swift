import Foundation

/// 설치 확인: 리틀리 주문번호 + 결제한 메일, 2026-12-10 (was a Polar license key until Polar was blocked).
///
/// The buyer pays on 리틀리 (litt.ly/tech_bgs) and gets an order number by KakaoTalk 알림톡 (not in the mail). They put
/// the order number and the mail they paid with in 설정 once. Our checker (Google Apps Script
/// "클짱이 설치 확인", source in license-server/Code.gs) looks the order up in the 리틀리 order sheet and
/// binds it to the connected board (USB serial number = the board's MAC): one order = one board.
/// The same board on a new Mac just activates again. A cancelled (refunded) order is refused.
///
/// Who may talk without an order:
///  * everyone, while `sellingOn` is false;
///  * people who already used the free version (a Claude key was saved before the first version
///    with this check ran) — they are kept free ("grandfathered").
/// A network error never stops a bought order: the last good check is trusted for 30 days.
@MainActor
final class License: ObservableObject {
    static let shared = License()

    /// false = nobody is asked for an order (selling off).
    /// Public source: off. Built from this code, 클짱이 never asks for an order number.
    static let sellingOn = false
    static let api = URL(string: "https://example.invalid/order-check")!  // not public
    static let buyURL = URL(string: "https://litt.ly/tech_bgs")!
    static let otherBoardText = "처음 등록한 보드가 아니에요. 주문 1건은 보드 1대에서만 써요. 원래 보드를 연결하거나, 새 보드면 새로 주문해 주세요."

    enum State: Equatable {
        case free            // selling off, or grandfathered
        case ok              // bought, checked
        case missing         // no order yet
        case checking
        case problem(String) // wrong order, other board, refunded, ...
    }

    @Published private(set) var state: State = .missing

    private let d = UserDefaults.standard
    private enum K {
        static let migrated = "license.migrated"
        static let grandfathered = "license.grandfathered"
        static let activation = "license.activated"   // true after the checker said ok for this board
        static let board = "license.boardID"
        static let checked = "license.checkedAt"
    }

    private init() {
        if d.object(forKey: K.migrated) == nil {
            d.set(true, forKey: K.migrated)
            if KeyStore.load(.anthropic) != nil { d.set(true, forKey: K.grandfathered) }
        }
        state = currentState()
    }

    /// May 클짱이 answer right now? Also notices when a different board is plugged in.
    var allowed: Bool {
        if state == .free { return true }
        guard hasActivation else { return false }
        if let now = Self.boardID(), let mine = d.string(forKey: K.board), now != mine {
            state = .problem(Self.otherBoardText)
            return false
        }
        if state == .problem(Self.otherBoardText) { state = .ok }
        switch state {
        case .ok, .checking: return true
        default: return false
        }
    }

    var hasCode: Bool { saved() != nil }
    private var hasActivation: Bool { d.bool(forKey: K.activation) }

    private func currentState() -> State {
        if !Self.sellingOn || d.bool(forKey: K.grandfathered) { return .free }
        guard hasCode, hasActivation else { return .missing }
        return .ok // re-checked in the background by refresh()
    }

    /// Order number + mail are kept together in the Keychain ("order\nemail").
    private func saved() -> (order: String, email: String)? {
        guard let s = KeyStore.load(.license) else { return nil }
        let parts = s.components(separatedBy: "\n")
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return (parts[0], parts[1])
    }

    /// Re-check once a week (quietly; a network error keeps it working for 30 days).
    func refresh() {
        guard state == .ok, let s = saved(), let board = d.string(forKey: K.board) else { return }
        if let t = d.object(forKey: K.checked) as? Date, Date().timeIntervalSince(t) < 7 * 86400 { return }
        Task {
            switch await Self.call("validate", order: s.order, email: s.email, board: board) {
            case .ok:
                d.set(Date(), forKey: K.checked)
            case .refused(_, let why):
                d.set(false, forKey: K.activation)
                state = .problem(why)
            case .offline:
                if let t = d.object(forKey: K.checked) as? Date, Date().timeIntervalSince(t) > 30 * 86400 {
                    state = .problem("30일 넘게 주문을 확인하지 못했어요. 인터넷을 연결해 주세요.")
                }
            }
        }
    }

    /// The user put the order number and mail in 설정.
    func enter(order rawOrder: String, email rawEmail: String) {
        let order = rawOrder.filter(\.isNumber)
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !order.isEmpty, email.contains("@") else {
            state = .problem("주문번호(숫자)와 결제할 때 넣은 메일을 둘 다 넣어 주세요.")
            return
        }
        guard let board = Self.boardID() else {
            state = .problem("보드를 USB로 연결한 다음 넣어 주세요. 주문 1건은 보드 1대에 묶여요.")
            return
        }
        state = .checking
        Task {
            switch await Self.call("activate", order: order, email: email, board: board) {
            case .ok:
                KeyStore.save(order + "\n" + email, .license)
                d.set(true, forKey: K.activation)
                d.set(board, forKey: K.board)
                d.set(Date(), forKey: K.checked)
                state = .ok
            case .refused(_, let why):
                state = .problem(why)
            case .offline:
                state = .problem("주문을 확인하지 못했어요. 인터넷 연결을 보고 잠시 뒤 다시 넣어 주세요.")
            }
        }
    }

    func remove() {
        KeyStore.delete(.license)
        d.removeObject(forKey: K.activation)
        d.removeObject(forKey: K.board)
        d.removeObject(forKey: K.checked)
        state = currentState()
    }

    // MARK: Checker (Google Apps Script web app)

    enum Answer: Equatable { case ok, refused(code: String, why: String), offline }

    /// POST {"action", "order", "email", "board"} as text/plain (Apps Script answers through a redirect).
    nonisolated static func call(_ action: String, order: String, email: String, board: String) async -> Answer {
        var req = URLRequest(url: api, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("text/plain;charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["action": action, "order": order,
                                                                   "email": email, "board": board])
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .offline }
        if json["ok"] as? Bool == true { return .ok }
        let code = json["code"] as? String ?? ""
        if ["offline", "busy", "bad"].contains(code) { return .offline }
        return .refused(code: code, why: json["why"] as? String ?? "주문을 확인하지 못했어요. 문의해 주세요.")
    }

    // MARK: Board id

    /// USB serial number of the connected Espressif board (vendor 0x303a). On this board it is the MAC.
    nonisolated static func boardID() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        p.arguments = ["-p", "IOUSB", "-l", "-w0"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        for block in text.components(separatedBy: "+-o ") where block.contains("\"idVendor\" = 12346") {
            for line in block.split(separator: "\n") where line.contains("\"USB Serial Number\" = \"") {
                let parts = line.components(separatedBy: "\"")
                if parts.count >= 4, !parts[3].isEmpty { return parts[3] }
            }
        }
        return nil
    }
}
