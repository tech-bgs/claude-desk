import Foundation
import Security

/// Keeps API keys in the macOS Keychain (never in a file or the code).
enum KeyStore {
    enum Slot: String {
        case anthropic = "local.deskdog.anthropic"
        case elevenLabs = "local.deskdog.elevenlabs"
        case googleTTS = "local.deskdog.googletts"  // Google Cloud Text-to-Speech (Chirp 3 HD voices)
        case fal = "local.deskdog.fal"          // photo editing (fal.ai)
        case license = "local.deskdog.license"  // 구매 확인: 리틀리 주문번호 + "\n" + 메일
    }

    private static let account = "api-key"
    /// Keys already read this run, so the Keychain (and its password prompt) is asked only once.
    nonisolated(unsafe) private static var cache: [Slot: String] = [:]
    private static let cacheLock = NSLock()

    static func load(_ slot: Slot = .anthropic) -> String? {
        if let hit = cacheLock.withLock({ cache[slot] }) { return hit }
        let value = loadFromKeychain(slot)
        if let value { cacheLock.withLock { cache[slot] = value } }
        return value
    }

    private static func loadFromKeychain(_ slot: Slot) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: slot.rawValue,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ key: String, _ slot: Slot = .anthropic) -> Bool {
        delete(slot)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: slot.rawValue,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(key.utf8),
        ]
        let ok = SecItemAdd(query as CFDictionary, nil) == errSecSuccess
        if ok { cacheLock.withLock { cache[slot] = key } }
        return ok
    }

    static func delete(_ slot: Slot = .anthropic) {
        cacheLock.withLock { _ = cache.removeValue(forKey: slot) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: slot.rawValue,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
