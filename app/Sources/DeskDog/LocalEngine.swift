import AppKit
import Foundation

/// Runs the free AI (Gemma) inside this Mac with the bundled llama-server. It listens only on this
/// Mac (127.0.0.1) with a random password, never on the network, and frees its memory when unused.
@MainActor
final class LocalEngine {
    enum EngineError: Error { case notInstalled, didNotStart, http(Int), badReply }

    static let modelFile = "gemma-4-E4B-it-Q4_0.gguf"
    private var process: Process?
    private var port = 0
    private let key = UUID().uuidString
    private var starting: Task<Void, Error>?

    static var serverPath: String? {
        let p = Bundle.main.resourceURL?.appendingPathComponent("llm/llama-server").path
        return p.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
    }

    /// Too big for the app itself (4.6 GB), so it is kept next to the other MoniPet data.
    /// The second place is the developer's copy.
    static var modelPath: String? {
        // Developer test only: behave as if the AI has not been downloaded.
        if ProcessInfo.processInfo.environment["DESKDOG_NO_MODEL"] == "1" { return nil }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return [support.appendingPathComponent("DeskDog/models/\(modelFile)").path,
                NSHomeDirectory() + "/deskdog/vendor/models/\(modelFile)"]
            .first { FileManager.default.fileExists(atPath: $0) }
    }

    static var installed: Bool { serverPath != nil && modelPath != nil }

    func stop() {
        starting?.cancel()
        process?.terminate()
        process = nil
    }

    func ensureRunning() async throws {
        if let p = process, p.isRunning, starting == nil { return }
        if let starting { return try await starting.value }
        let t = Task { try await self.launch() }
        starting = t
        defer { starting = nil }
        try await t.value
    }

    private func launch() async throws {
        guard let server = Self.serverPath, let model = Self.modelPath else { throw EngineError.notInstalled }
        Self.killLeftover()
        port = try Self.freePort()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: server)
        p.arguments = ["-m", model, "--host", "127.0.0.1", "--port", String(port), "-c", "8192", "-np", "1",
                       "-ngl", "99", "--reasoning", "off", "--no-ui", "--offline", "--no-slots",
                       "--cache-ram", "256", "--sleep-idle-seconds", "600"]
        var env = ProcessInfo.processInfo.environment
        env["LLAMA_API_KEY"] = key        // not on the command line, where other programs could read it
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let begun = Date()
        try p.run()
        process = p
        UserDefaults.standard.set(Int(p.processIdentifier), forKey: "localEnginePid")
        while Date().timeIntervalSince(begun) < 120 {
            guard p.isRunning else { break }
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
            r.timeoutInterval = 2
            if let (_, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200 {
                print(String(format: "[local] engine ready in %.1f s", Date().timeIntervalSince(begun)))
                return
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        p.terminate()
        process = nil
        throw EngineError.didNotStart
    }

    struct Message { let role: String; let content: String }

    func chat(_ messages: [Message], temperature: Double, maxTokens: Int) async throws -> String {
        try await ensureRunning()
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        r.httpMethod = "POST"
        r.timeoutInterval = 60
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
        r.httpBody = try JSONSerialization.data(withJSONObject: [
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "temperature": temperature, "max_tokens": maxTokens, "cache_prompt": true,
        ] as [String: Any])
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw EngineError.http(code) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (json["choices"] as? [[String: Any]])?.first,
              let text = (choice["message"] as? [String: Any])?["content"] as? String
        else { throw EngineError.badReply }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw EngineError.didNotStart }
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { s in
                bind(fd, s, len) == 0 && getsockname(fd, s, &len) == 0
            }
        }
        guard ok else { throw EngineError.didNotStart }
        return Int(UInt16(bigEndian: a.sin_port))
    }

    /// If the app crashed last time, its engine may still be holding memory.
    private static func killLeftover() {
        let pid = pid_t(UserDefaults.standard.integer(forKey: "localEnginePid"))
        guard pid > 1 else { return }
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0,
              ["/MoniPet.app", "/클로드.app"].contains(where: { String(cString: buf).hasSuffix($0 + "/Contents/Resources/llm/llama-server") }) else { return }
        kill(pid, SIGTERM)
        print("[local] stopped a leftover engine")
    }
}
