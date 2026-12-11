import CryptoKit
import Foundation

/// Downloads the free AI (4.6 GB) when the user presses the button. Carries on where it stopped
/// after a lost connection or a restart, and accepts the file only if its fingerprint is right.
@MainActor
final class ModelDownload: NSObject, ObservableObject {
    struct Source: Sendable {
        let url: URL
        let size: Int64
        let sha256: String
        let target: URL
    }

    enum State: Equatable {
        case idle
        case downloading
        case waiting          // connection lost; tries again by itself
        case checking
        case done
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var received: Int64 = 0

    /// Gemma 4 E4B (Google, Apache 2.0), a fixed version.
    nonisolated static let gemma = Source(
        url: URL(string: "https://huggingface.co/ggml-org/gemma-4-E4B-it-GGUF/resolve/8903cb408c7df39cde2ed15fac397e6d7be92951/gemma-4-E4B-it-Q4_0.gguf")!,
        size: 4_590_807_392,
        sha256: "a555b900214b477d8880e7832e0b8925e139b0159640036b09fe472b6f2097f2",
        target: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DeskDog/models/gemma-4-E4B-it-Q4_0.gguf"))

    /// The user pressed download and did not stop it: carry on when the app opens again.
    static var wanted: Bool { UserDefaults.standard.bool(forKey: wantedKey) }
    private static let wantedKey = "modelDownloadWanted"

    let source: Source
    private let retryDelay: TimeInterval
    private let maxRetries: Int
    private var work: Task<Void, Never>?
    private var part: URL { source.target.appendingPathExtension("part") }

    init(source: Source = ModelDownload.gemma, retryDelay: TimeInterval = 5, maxRetries: Int = 120) {
        self.source = source
        self.retryDelay = retryDelay
        self.maxRetries = maxRetries
        super.init()
        received = Self.size(of: part)
    }

    var fraction: Double { source.size > 0 ? min(1, Double(received) / Double(source.size)) : 0 }

    var active: Bool {
        switch state {
        case .downloading, .waiting, .checking: return true
        default: return false
        }
    }

    func start() {
        guard !active else { return }
        // Set at once, so a second click cannot start it twice.
        state = .downloading
        UserDefaults.standard.set(true, forKey: Self.wantedKey)
        work = Task { await run() }
    }

    /// Stops; what was received stays for next time.
    func pause() {
        UserDefaults.standard.set(false, forKey: Self.wantedKey)
        work?.cancel()
    }

    private func run() async {
        do {
            try FileManager.default.createDirectory(at: source.target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try checkSpace()
            var failures = 0
            while Self.size(of: part) < source.size {
                try Task.checkCancellation()
                let before = Self.size(of: part)
                do {
                    state = .downloading
                    try await fetch(from: before)
                } catch let e as Problem {
                    throw e
                } catch {
                    try Task.checkCancellation()
                    failures = Self.size(of: part) > before ? 1 : failures + 1
                    guard failures <= maxRetries else { throw Problem.lost }
                    state = .waiting
                    try await Task.sleep(for: .seconds(retryDelay))
                }
            }
            state = .checking
            let file = part
            let sum = try await Task.detached { try Self.sha256(of: file) }.value
            try Task.checkCancellation()
            guard Self.size(of: part) == source.size, sum == source.sha256 else {
                try? FileManager.default.removeItem(at: part)
                received = 0
                throw Problem.wrongFile
            }
            try? FileManager.default.removeItem(at: source.target)
            try FileManager.default.moveItem(at: part, to: source.target)
            state = .done
            print("[model] downloaded and checked")
        } catch let p as Problem {
            print("[model] \(p)")
            state = .failed(p.text)
        } catch is CancellationError {
            state = .idle
        } catch {
            print("[model] \(error)")
            state = .failed("받지 못했어요. 다시 눌러 주세요.")
        }
        if state != .done { received = Self.size(of: part) }
    }

    private enum Problem: Error {
        case noSpace, lost, wrongFile, server(Int)
        var text: String {
            switch self {
            case .noSpace: return "저장 공간이 부족해요. 8GB 넘게 비워 주세요."
            case .lost: return "인터넷이 계속 끊겨요. 나중에 다시 누르면 이어서 받아요."
            case .wrongFile: return "받은 파일이 잘못됐어요. 다시 받아 주세요."
            case .server(let c): return "파일을 주는 곳에 문제가 있어요(\(c)). 나중에 다시 해 주세요."
            }
        }
    }

    /// Room for the rest of the file, plus some for the Mac itself.
    private func checkSpace() throws {
        let v = try source.target.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let free = v.volumeAvailableCapacityForImportantUsage ?? 0
        if free < source.size - Self.size(of: part) + 3_000_000_000 { throw Problem.noSpace }
    }

    private func fetch(from offset: Int64) async throws {
        var r = URLRequest(url: source.url, cachePolicy: .reloadIgnoringLocalCacheData)
        r.timeoutInterval = 30
        if offset > 0 { r.setValue("bytes=\(offset)-", forHTTPHeaderField: "range") }
        let sink = Sink(file: part, offset: offset, limit: source.size)
        sink.onProgress = { [weak self] n in Task { @MainActor in self?.received = n } }
        let session = URLSession(configuration: .ephemeral, delegate: sink, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: r)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    sink.begin(c)
                    task.resume()
                }
            } onCancel: { task.cancel() }
        } catch let Sink.Refused.status(code) {
            // Busy or temporary: try again. Anything else will not get better by itself.
            if code == 429 || code >= 500 { throw URLError(.badServerResponse) }
            if code == 416 { try? FileManager.default.removeItem(at: part) ; throw URLError(.badServerResponse) }
            throw Problem.server(code)
        } catch Sink.Refused.disk {
            throw Problem.noSpace
        }
    }

    nonisolated private static func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    nonisolated private static func sha256(of url: URL) throws -> String {
        let f = try FileHandle(forReadingFrom: url)
        defer { try? f.close() }
        var h = SHA256()
        while let d = try autoreleasepool(invoking: { try f.read(upToCount: 8 << 20) }), !d.isEmpty { h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Writes what arrives straight to disk (never the whole file in memory).
private final class Sink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Refused: Error { case status(Int), disk }
    var onProgress: (Int64) -> Void = { _ in }
    private let file: URL
    private var offset: Int64
    private let limit: Int64
    private var handle: FileHandle?
    private var done: CheckedContinuation<Void, Error>?
    private var problem: Error?
    private var lastReport = Date.distantPast

    init(file: URL, offset: Int64, limit: Int64) {
        self.file = file
        self.offset = offset
        self.limit = limit
    }

    func begin(_ c: CheckedContinuation<Void, Error>) { done = c }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 || code == 206 else {
            problem = Refused.status(code)
            return completionHandler(.cancel)
        }
        do {
            if code == 200 { offset = 0 }     // the server ignored "carry on from": start over
            if !FileManager.default.fileExists(atPath: file.path) {
                FileManager.default.createFile(atPath: file.path, contents: nil)
            }
            let h = try FileHandle(forWritingTo: file)
            try h.truncate(atOffset: UInt64(offset))
            try h.seekToEnd()
            handle = h
            completionHandler(.allow)
        } catch {
            problem = Refused.disk
            completionHandler(.cancel)
        }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard problem == nil else { return }
        do { try handle?.write(contentsOf: data) } catch {
            problem = Refused.disk
            return dataTask.cancel()
        }
        offset += Int64(data.count)
        if offset > limit { dataTask.cancel() }      // more than the file can be; the check will refuse it
        if Date().timeIntervalSince(lastReport) > 0.3 {
            lastReport = Date()
            onProgress(offset)
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        onProgress(offset)
        let c = done
        done = nil
        if let e = problem ?? error { c?.resume(throwing: e) } else { c?.resume() }
    }
}
