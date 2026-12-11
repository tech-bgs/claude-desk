import AppKit
import Foundation

/// While focusing, closes browser tabs on distracting sites (Chrome and Safari, via AppleScript).
/// Only looks at browsers that are already running, so it never launches one.
@MainActor
final class DistractionBlocker: ObservableObject {
    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "blockDuringFocus") }
    }
    @Published private(set) var closedCount = 0
    @Published private(set) var lastProblem = ""

    /// Sites closed during focus. Subdomains count too (m.youtube.com, www.instagram.com...).
    nonisolated static let blockedSites = ["youtube.com", "netflix.com", "instagram.com", "x.com", "twitter.com",
                               "tiktok.com", "twitch.tv", "facebook.com", "reddit.com"]
    /// Work pages that stay open even though their site is blocked.
    nonisolated static let allowedSites = ["studio.youtube.com"]

    private let browsers = [
        (bundle: "com.google.Chrome", name: "Google Chrome", tabWord: "tab"),
        (bundle: "com.apple.Safari", name: "Safari", tabWord: "tab"),
    ]
    private var timer: Timer?
    private var checking = false
    /// Called after a tab was closed (to show something on the board).
    var onBlocked: () -> Void = {}

    init() {
        enabled = UserDefaults.standard.object(forKey: "blockDuringFocus") as? Bool ?? true
    }

    func start(keepCount: Bool = false) {
        if !keepCount { closedCount = 0 }
        guard enabled else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
        check()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    nonisolated static func isBlocked(_ address: String) -> Bool {
        guard let host = URL(string: address)?.host?.lowercased() else { return false }
        let matches = { (site: String) in host == site || host.hasSuffix("." + site) }
        if allowedSites.contains(where: matches) { return false }
        return blockedSites.contains(where: matches)
    }

    private func check() {
        guard enabled, !checking else { return }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let targets = browsers.filter { running.contains($0.bundle) }.map(\.name)
        guard !targets.isEmpty else { return }
        checking = true
        Task.detached {
            var closed = 0
            var problem = ""
            for name in targets {
                // One line per tab: window index, tab index, address.
                let list = """
                    set out to ""
                    tell application "\(name)"
                      repeat with w from 1 to (count of windows)
                        repeat with t from 1 to (count of tabs of window w)
                          set out to out & (w as text) & "|" & (t as text) & "|" & (URL of tab t of window w) & linefeed
                        end repeat
                      end repeat
                    end tell
                    return out
                    """
                let (output, error) = Self.osascript(list)
                guard let output else {
                    print("[blocker] \(name) read failed: \(error)")
                    problem = "\(name) 탭을 못 읽었어요: \(error.prefix(120)). 시스템 설정 → 개인정보 보호 및 보안 → 자동화에서 클짱이의 \(name)이 켜져 있는지 봐 주세요."
                    continue
                }
                let hits = output.split(separator: "\n").compactMap { line -> (Int, Int)? in
                    let parts = line.split(separator: "|", maxSplits: 2).map(String.init)
                    guard parts.count == 3, let w = Int(parts[0]), let t = Int(parts[1]),
                          Self.isBlocked(parts[2]) else { return nil }
                    return (w, t)
                }
                // Close from the last tab backwards so earlier tab numbers stay valid.
                for (w, t) in hits.sorted(by: { ($0.0, $0.1) > ($1.0, $1.1) }) {
                    let (done, err) = Self.osascript("tell application \"\(name)\" to close tab \(t) of window \(w)")
                    if done != nil { closed += 1 } else { print("[blocker] \(name) close failed: \(err)") }
                }
            }
            await MainActor.run {
                self.checking = false
                self.lastProblem = problem
                if closed > 0 {
                    self.closedCount += closed
                    self.onBlocked()
                }
            }
        }
    }

    /// Runs a small AppleScript; returns its output, or nil plus the error text when it failed.
    nonisolated private static func osascript(_ source: String) -> (String?, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", source]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return (nil, error.localizedDescription) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return p.terminationStatus == 0 ? (String(decoding: data, as: UTF8.self), "") : (nil, errText)
    }
}
