import AppKit
import Foundation
import SwiftUI

/// Keeps 클짱이 up to date from the public GitHub releases (tech-bgs/claude-desk).
/// Once a day it asks GitHub for the latest release; when it is newer than this app it shows
/// "새 버전이 있어요" with what changed. "지금 업데이트" downloads the DMG, swaps the app in place
/// and opens the new one. If the app folder cannot be written, it opens the download page instead.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    nonisolated private static let latestURL = URL(string: "https://api.github.com/repos/tech-bgs/claude-desk/releases/latest")!
    nonisolated private static let pageURL = URL(string: "https://github.com/tech-bgs/claude-desk/releases/latest")!
    private static let lastCheckKey = "updateLastCheck"
    private static let skipKey = "updateSkipVersion"

    /// What the settings page shows under "업데이트".
    @Published private(set) var status = ""
    @Published private(set) var busy = false

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    struct Release {
        let version: String
        let notes: String
        let dmg: URL
    }

    private var timer: Timer?

    /// Checks 20 s after launch, then every 6 hours (at most once a day really asks GitHub).
    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            Task { await self?.check(manual: false) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { await self?.check(manual: false) }
        }
    }

    /// manual = the user pressed "업데이트 확인": always asks, and says so when nothing is new.
    func check(manual: Bool) async {
        guard !busy else { return }
        let defaults = UserDefaults.standard
        if !manual, let last = defaults.object(forKey: Self.lastCheckKey) as? Date,
            Date().timeIntervalSince(last) < 20 * 3600
        {
            return
        }
        busy = true
        if manual { status = "확인하는 중…" }
        defer { busy = false }
        guard let release = await Self.fetchLatest() else {
            print("[update] could not read the latest release")
            if manual { status = "확인하지 못했어요. 인터넷을 확인해 주세요." }
            return
        }
        defaults.set(Date(), forKey: Self.lastCheckKey)
        print("[update] latest \(release.version), this app \(Self.currentVersion)")
        guard Self.isNewer(release.version, than: Self.currentVersion) else {
            if manual { status = "최신 버전이에요 (\(Self.currentVersion))." }
            return
        }
        if !manual, defaults.string(forKey: Self.skipKey) == release.version { return }
        status = "새 버전 \(release.version)이 있어요."
        ask(release)
    }

    private func ask(_ release: Release) {
        let alert = NSAlert()
        alert.messageText = "클짱이 새 버전 \(release.version)이 나왔어요"
        var info = "지금 쓰는 버전: \(Self.currentVersion)"
        if !release.notes.isEmpty { info += "\n\n바뀐 점\n\(release.notes)" }
        info += "\n\n업데이트하면 클짱이가 잠깐 꺼졌다가 다시 켜져요. 키와 설정은 그대로예요."
        alert.informativeText = info
        alert.addButton(withTitle: "지금 업데이트")
        alert.addButton(withTitle: "나중에")
        alert.addButton(withTitle: "이 버전 건너뛰기")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task { await install(release) }
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(release.version, forKey: Self.skipKey)
            status = ""
        default:
            break
        }
    }

    // MARK: Board

    nonisolated private static let boardLatestURL = URL(string: "https://tech-bgs.github.io/klzzangi/install/board.json")!
    nonisolated private static let boardPageURL = URL(string: "https://tech-bgs.github.io/klzzangi/install/")!
    private static let boardSkipKey = "boardUpdateSkip"
    private static let boardAskedKey = "boardUpdateAsked"
    /// Called by the app to quit before the install page needs the USB port.
    var quitForBoardInstall: () -> Void = { NSApp.terminate(nil) }
    @Published private(set) var boardStatus = ""

    struct BoardRelease {
        let firmware: String
        let assets: String
        let notes: String
        var label: String { "\(firmware) / \(assets)" }
    }

    /// The board said which program and faces it runs. If the site has newer ones, say so
    /// (at most once a day, and not for a version the user chose to skip).
    func boardConnected(_ info: BoardLink.Info, manual: Bool = false) async {
        guard let latest = await Self.fetchBoardLatest() else {
            if manual { boardStatus = "확인하지 못했어요. 인터넷을 확인해 주세요." }
            return
        }
        let newer = Self.isNewer(latest.firmware, than: info.firmware)
            || Self.isNewer(latest.assets, than: info.assets)
        print("[update] board \(info.firmware)/\(info.assets), latest \(latest.label)")
        guard newer else {
            boardStatus = manual ? "보드도 최신이에요." : ""
            return
        }
        boardStatus = "보드 프로그램 새 버전이 있어요."
        let defaults = UserDefaults.standard
        if !manual {
            if defaults.string(forKey: Self.boardSkipKey) == latest.label { return }
            if let last = defaults.object(forKey: Self.boardAskedKey) as? Date,
                Date().timeIntervalSince(last) < 20 * 3600
            {
                return
            }
        }
        defaults.set(Date(), forKey: Self.boardAskedKey)
        askBoard(latest)
    }

    private func askBoard(_ latest: BoardRelease) {
        let alert = NSAlert()
        alert.messageText = "보드 프로그램 새 버전이 나왔어요"
        var info = ""
        if !latest.notes.isEmpty { info += "바뀐 점\n\(latest.notes)\n\n" }
        info += "보드는 설치 페이지에서 업데이트해요.\n\"설치 페이지 열기\"를 누르면 클짱이가 잠깐 꺼지고 설치 페이지가 열려요. 보드를 USB로 연결한 채로 설치 버튼을 누르고, 끝나면 클짱이를 다시 켜 주세요."
        alert.informativeText = info
        alert.addButton(withTitle: "설치 페이지 열기")
        alert.addButton(withTitle: "나중에")
        alert.addButton(withTitle: "이 버전 건너뛰기")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(Self.boardPageURL)
            // The install page needs the USB port that 클짱이 is holding.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.quitForBoardInstall() }
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(latest.label, forKey: Self.boardSkipKey)
            boardStatus = ""
        default:
            break
        }
    }

    /// install/board.json on the site: {"firmware_version":"1.4.0","assets_version":"0.4.1","notes":["..."]}
    nonisolated static func fetchBoardLatest() async -> BoardRelease? {
        var request = URLRequest(url: boardLatestURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let firmware = json["firmware_version"] as? String,
            let assets = json["assets_version"] as? String
        else { return nil }
        let notes = (json["notes"] as? [String] ?? []).map { "- \($0)" }.joined(separator: "\n")
        return BoardRelease(firmware: firmware, assets: assets, notes: notes)
    }

    // MARK: Install

    private func install(_ release: Release) async {
        let appPath = Bundle.main.bundlePath
        let parent = (appPath as NSString).deletingLastPathComponent
        guard appPath.hasSuffix(".app"), FileManager.default.isWritableFile(atPath: parent) else {
            print("[update] cannot write \(parent): opening the download page")
            NSWorkspace.shared.open(Self.pageURL)
            return
        }
        busy = true
        status = "새 버전을 받는 중…"
        do {
            let newApp = try await Self.downloadApp(from: release.dmg)
            status = "다시 켜는 중…"
            try Self.swapAndRelaunch(newApp: newApp, appPath: appPath)
            NSApp.terminate(nil)
        } catch {
            print("[update] failed: \(error)")
            busy = false
            status = "업데이트하지 못했어요. 홈페이지에서 직접 받아 주세요."
            NSWorkspace.shared.open(Self.pageURL)
        }
    }

    struct UpdateError: Error, CustomStringConvertible {
        let description: String
    }

    /// Downloads the DMG, copies the .app out of it into a temporary folder, returns its path.
    nonisolated private static func downloadApp(from dmg: URL) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(from: dmg)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError(description: "download status \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-update-\(UUID().uuidString)")
        let mount = work.appendingPathComponent("mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let dmgFile = work.appendingPathComponent("update.dmg")
        try FileManager.default.moveItem(at: file, to: dmgFile)
        try run("/usr/bin/hdiutil", ["attach", dmgFile.path, "-nobrowse", "-readonly", "-noautoopen",
                                     "-mountpoint", mount.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        let items = try FileManager.default.contentsOfDirectory(atPath: mount.path)
        guard let name = items.first(where: { $0.hasSuffix(".app") }) else {
            throw UpdateError(description: "no app in the DMG")
        }
        let source = mount.appendingPathComponent(name)
        // Only accept the same app (same bundle id).
        let newID = Bundle(url: source)?.bundleIdentifier
        guard newID != nil, newID == Bundle.main.bundleIdentifier else {
            throw UpdateError(description: "different app in the DMG: \(newID ?? "none")")
        }
        let copy = work.appendingPathComponent("new").appendingPathComponent(name)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try run("/usr/bin/ditto", [source.path, copy.path])
        return copy
    }

    /// After this app quits, a small shell script swaps the app folder and opens the new one.
    /// The old app is kept in the Trash until the new one is in place.
    nonisolated private static func swapAndRelaunch(newApp: URL, appPath: String) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let old = appPath + ".old-\(pid)"
        let script = """
        while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.3; done
        /bin/mv "$APP" "$OLD" || exit 1
        if /usr/bin/ditto "$NEW" "$APP"; then
          /usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null
          /bin/rm -rf "$OLD"
        else
          /bin/rm -rf "$APP"; /bin/mv "$OLD" "$APP"
        fi
        /bin/rm -rf "$WORK"
        /usr/bin/open "$APP"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        let work = newApp.deletingLastPathComponent().deletingLastPathComponent().path
        p.environment = ["APP": appPath, "OLD": old, "NEW": newApp.path, "WORK": work]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }

    @discardableResult
    nonisolated private static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else {
            throw UpdateError(description: "\(tool) failed: \(text)")
        }
        return text
    }

    // MARK: GitHub

    nonisolated static func fetchLatest() async -> Release? {
        var request = URLRequest(url: latestURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ClaudeDesk-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tag = json["tag_name"] as? String,
            let assets = json["assets"] as? [[String: Any]],
            let dmgString = assets.compactMap({ $0["browser_download_url"] as? String })
                .first(where: { $0.lowercased().hasSuffix(".dmg") }),
            let dmg = URL(string: dmgString)
        else { return nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return Release(version: version, notes: changes(in: json["body"] as? String ?? ""), dmg: dmg)
    }

    /// The "바뀐 점" part of the release text (up to the next heading), else nothing.
    nonisolated static func changes(in body: String) -> String {
        var lines: [String] = []
        var inside = false
        for raw in body.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let isHeading = line.hasPrefix("#") || (line.hasPrefix("**") && line.hasSuffix("**"))
            if isHeading {
                if inside { break }
                inside = line.contains("바뀐 점")
                continue
            }
            if inside, !line.isEmpty { lines.append(line.replacingOccurrences(of: "**", with: "")) }
        }
        return lines.prefix(12).joined(separator: "\n")
    }

    /// "0.5.10" > "0.5.9": compares number by number.
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}

/// Settings: "업데이트" — this version, a check button, what happened.
struct UpdateSection: View {
    @ObservedObject var updater = Updater.shared
    @ObservedObject var board: BoardLink

    var body: some View {
        HStack {
            Text("버전 \(Updater.currentVersion)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("업데이트 확인") {
                Task {
                    await updater.check(manual: true)
                    if let info = board.info { await updater.boardConnected(info, manual: true) }
                }
            }
                .disabled(updater.busy)
        }
        if !updater.status.isEmpty {
            Text(updater.status).font(.caption2).foregroundStyle(.secondary)
        }
        if let info = board.info {
            Text("보드 \(info.firmware) · 얼굴 \(info.assets)").font(.caption2).foregroundStyle(.secondary)
        }
        if !updater.boardStatus.isEmpty {
            Text(updater.boardStatus).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
