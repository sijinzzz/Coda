import Combine
import CryptoKit
import Foundation
import Security

/// A music platform, by its stable id. Any installed plugin can bring one;
/// the five ids below are the platforms Coda's data already names (their
/// songs, playlists and saved accounts keep these ids), not built-in ones.
/// Encodes as its id, as the enum it replaced did.
struct MusicProvider: RawRepresentable, Hashable, Codable, Identifiable, Sendable, CustomStringConvertible {
    let rawValue: String

    /// Nil for an id no platform could have: empty, or outside `[a-z0-9._-]`.
    init?(rawValue: String) {
        guard Self.isValid(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    private init(known rawValue: String) { self.rawValue = rawValue }

    static func isValid(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" || $0 == "."
        }
    }

    static let netease = MusicProvider(known: "netease")
    static let qq = MusicProvider(known: "qq")
    static let kugou = MusicProvider(known: "kugou")
    static let qishui = MusicProvider(known: "qishui")
    static let bodian = MusicProvider(known: "bodian")
    static let locallibrary = MusicProvider(known: "locallibrary")
    static let cloud115 = MusicProvider(known: "cloud115")

    /// Platforms Coda's stored data may name from before plugins.
    static let legacy: [MusicProvider] = [.netease, .qq, .kugou, .qishui, .bodian]

    /// Every platform currently registered, in registration order.
    static var allCases: [MusicProvider] { PlatformRegistry.providers }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let value = MusicProvider(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid platform id \(raw)"))
        }
        self = value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var id: String { rawValue }
    var description: String { rawValue }
    var supportsFavoriteChanges: Bool { supports(.favoriteChanges) }
    /// NetEase's playlistChanges covers track edits only; renaming is wired per platform.
    var supportsPlaylistRename: Bool { descriptor.renamesPlaylists && supports(.playlistChanges) }
}

/// Readable by networking code without depending on the UI's executor.
final class MusicProviderContext: @unchecked Sendable {
    static let shared = MusicProviderContext()
    private let lock = NSLock()
    private let defaults: UserDefaults
    private var provider: MusicProvider
    init(provider: MusicProvider? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.provider = provider ?? MusicProvider(rawValue: defaults.string(forKey: "music.provider") ?? "") ?? .netease
    }
    private var revision = UUID()
    /// Aggregated loading talks to several platforms at once. Work inside a scope
    /// reads its own platform as `current`; everything else keeps the active one.
    @TaskLocal static var scoped: MusicProvider?
    var current: MusicProvider { Self.scoped ?? lock.withLock { provider } }

    static func scope<T>(_ provider: MusicProvider, isolation: isolated (any Actor)? = #isolation,
                         _ operation: () async throws -> T) async rethrows -> T {
        try await $scoped.withValue(provider, operation: operation, isolation: isolation)
    }

    private var fmSource: MusicProvider?
    /// The platform whose personal FM is playing.
    var fmProvider: MusicProvider? {
        get { lock.withLock { fmSource } }
        set { lock.withLock { fmSource = newValue } }
    }
    /// The platform a request for `id` must use, or nil when it is already current.
    func route(for id: Int?) async -> MusicProvider? {
        guard let id,
              let owner = await PlatformCatalogStore.shared.provider(ofID: id), owner != current else { return nil }
        return owner
    }
    var authenticationKey: String? {
        let platform = current
        let session = platform.descriptor.sessionFingerprint.map { $0() ?? "guest" } ?? "platform"
        return "\(platform.rawValue):\(ticket):\(session)"
    }
    var ticket: UUID { lock.withLock { revision } }
    func activate(_ value: MusicProvider) {
        lock.withLock { provider = value; revision = UUID() }
        defaults.set(value.rawValue, forKey: "music.provider")
    }
    func requireNetease() throws {
        guard current == .netease else { throw MusicProviderError.unsupported }
    }
    func check(_ ticket: UUID) throws {
        try Task.checkCancellation()
        guard self.ticket == ticket else { throw CancellationError() }
    }
}

enum MusicProviderError: LocalizedError {
    case unsupported, missingTrack, storage(OSStatus)
    var errorDescription: String? {
        switch self {
        case .unsupported: return "当前音乐平台暂不支持此功能"
        case .missingTrack: return "歌曲来源信息已失效，请重新加载歌单或搜索"
        case .storage(let code): return "账号凭证保存失败（\(code)）"
        }
    }
}

/// Adapter persistence and saved account sessions live in this app's keychain.
/// No cookies or tokens are written to UserDefaults or logs.
final class ProviderCredentialDefaults {
    static let shared = ProviderCredentialDefaults()
    private let service = CodaIdentity.keychainService("music-accounts")
    private var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] }
    private(set) var lastError: OSStatus?
    // Providers repeatedly read their defaults during request signing. Ask for
    // each credential once per process, including after cancelled authorization.
    // Successful writes replace this cache so a new login takes effect at once.
    private let credentialLock = NSRecursiveLock()
    private var cachedCredentials: [String: Data] = [:]
    private var attemptedReads: Set<String> = []
    func data(forKey key: String) -> Data? {
        credentialLock.lock()
        defer { credentialLock.unlock() }
        if attemptedReads.contains(key) { return cachedCredentials[key] }
        var q = query
        q[kSecAttrAccount as String] = key
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        lastError = status == errSecSuccess ? nil : status
        let data = status == errSecSuccess ? result as? Data : nil
        attemptedReads.insert(key)
        cachedCredentials[key] = data
        return data
    }
    func dictionary(forKey key: String) -> [String: Any]? {
        guard let data = data(forKey: key) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    func string(forKey key: String) -> String? { data(forKey: key).flatMap { String(data: $0, encoding: .utf8) } }
    @discardableResult func set(_ value: Any, forKey key: String) -> Bool {
        credentialLock.lock()
        defer { credentialLock.unlock() }
        let data: Data?
        if let bytes = value as? Data { data = bytes }
        else if let text = value as? String { data = Data(text.utf8) }
        else { data = try? JSONSerialization.data(withJSONObject: value) }
        guard let data else { return false }
        // Launch re-saves sessions and accounts that did not change; a keychain
        // write is a blocking round trip to securityd on the main thread.
        if attemptedReads.contains(key), cachedCredentials[key] == data {
            lastError = nil
            return true
        }
        var q = query
        q[kSecAttrAccount as String] = key
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        lastError = status == errSecSuccess ? nil : status
        if status == errSecSuccess {
            attemptedReads.insert(key)
            cachedCredentials[key] = data
        }
        return status == errSecSuccess
    }
    func removeObject(forKey key: String) {
        credentialLock.lock()
        defer { credentialLock.unlock() }
        var q = query; q[kSecAttrAccount as String] = key
        let status = SecItemDelete(q as CFDictionary)
        lastError = status == errSecSuccess || status == errSecItemNotFound ? nil : status
        if status == errSecSuccess || status == errSecItemNotFound {
            attemptedReads.insert(key)
            cachedCredentials[key] = nil
        }
    }
}

extension Notification.Name {
    static let qqLoginDidUpdate = Notification.Name("coda.qqLoginDidUpdate")
    static let kugouLoginDidUpdate = Notification.Name("coda.kugouLoginDidUpdate")
}

extension Data {
    func md5Hex() -> String { Insecure.MD5.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}
func providerLocalized(_ chinese: String, _ english: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
}
