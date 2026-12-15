import Foundation

// MARK: - 115 网盘：授权服务（方案 A）
//
// 目标路径（fork 后放置）：
//   Sources/Coda/Core/Cloud115/Cloud115AuthService.swift
//
// 方案 A：用户个人自用，粘贴 refresh_token + 自动续期，不内置扫码流程。
//
// 流程：
//   1. 用户在浏览器用第三方工具扫码拿 refresh_token，粘贴进 App 设置；
//   2. refresh_token 存入 Keychain（不存明文偏好）；
//   3. 首次调用接口前，用 refresh_token 换 access_token（有效期约 1 小时）；
//   4. access_token 到期自动刷新，并保存新的 refresh_token（115 会轮换）；
//   5. 刷新失败（401）→ 提示重新粘贴。

/// 115 授权状态，供 UI 展示。
struct Cloud115AuthState: Equatable {
    var hasRefreshToken: Bool
    var userID: String
    var nickname: String
}

/// 115 授权服务（线程安全，token 读写走 Keychain）。
final class Cloud115AuthService: @unchecked Sendable {
    static let shared = Cloud115AuthService()

    private let lock = NSLock()
    private var accessToken: String?
    private var accessTokenExpiry: Date?
    private var refreshToken: String?

    private let client = Cloud115APIClient()

    // Keychain key（复用 Coda 的钥匙串服务命名）。
    private let service = CodaIdentity.keychainService("cloud115")

    private init() {
        // 从 Keychain 恢复 refresh_token。
        refreshToken = Self.readKeychain(service: service, account: "refresh_token")
    }

    // MARK: - 状态

    var isAuthorized: Bool { lock.withLock { refreshToken != nil } }

    var authState: Cloud115AuthState {
        lock.withLock {
            Cloud115AuthState(hasRefreshToken: refreshToken != nil, userID: "", nickname: "")
        }
    }

    // MARK: - 粘贴 / 清除

    /// 保存用户粘贴的 refresh_token。
    func setRefreshToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Self.writeKeychain(service: service, account: "refresh_token", value: trimmed)
        lock.withLock {
            refreshToken = trimmed
            accessToken = nil          // 旧 access_token 作废，强制重新换取
            accessTokenExpiry = nil
        }
    }

    func clear() {
        Self.deleteKeychain(service: service, account: "refresh_token")
        lock.withLock {
            refreshToken = nil
            accessToken = nil
            accessTokenExpiry = nil
        }
    }

    // MARK: - 获取有效 access_token（自动续期）

    /// 返回当前有效的 access_token；过期则自动刷新。失败抛 Cloud115Error。
    func validAccessToken() async throws -> String {
        if let cached = lock.withLock({ () -> String? in
            guard let t = accessToken, let exp = accessTokenExpiry, exp > Date() else { return nil }
            return t
        }) {
            return cached
        }
        return try await refresh()
    }

    /// 用 refresh_token 换新 access_token（并轮换 refresh_token）。
    func refresh() async throws -> String {
        let rt = lock.withLock { refreshToken }
        guard let rt, !rt.isEmpty else { throw Cloud115Error.notAuthorizedYet }

        // POST https://passportapi.115.com/open/refreshToken
        var req = URLRequest(url: URL(string: "https://passportapi.115.com/open/refreshToken")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = [URLQueryItem(name: "refresh_token", value: rt)]
        req.httpBody = body.query?.data(using: .utf8)

        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            throw Cloud115Error.network(error.localizedDescription)
        }
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw Cloud115Error.unauthorized
        }

        struct RefreshResp: Codable {
            let state: Bool?
            let code: Int?
            let data: RefreshData?
            struct RefreshData: Codable {
                let access_token: String?
                let refresh_token: String?
                let expires_in: Double?
            }
        }

        guard let parsed = try? JSONDecoder().decode(RefreshResp.self, from: data),
              let access = parsed.data?.access_token else {
            throw Cloud115Error.unauthorized
        }

        let newRefresh = parsed.data?.refresh_token ?? rt
        let expiresIn = parsed.data?.expires_in ?? 3600

        // 持久化新的 refresh_token（115 会轮换）。
        if newRefresh != rt {
            Self.writeKeychain(service: service, account: "refresh_token", value: newRefresh)
        }
        lock.withLock {
            accessToken = access
            accessTokenExpiry = Date().addingTimeInterval(expiresIn * 0.9) // 提前 10% 刷新
            refreshToken = newRefresh
        }
        return access
    }

    // MARK: - 用户信息（刷新后获取昵称）

    func userInfo() async throws -> Cloud115APIClient.Cloud115User {
        let token = try await validAccessToken()
        return try await client.userInfo(token: token)
    }

    // MARK: - Keychain 辅助

    private static func readKeychain(service: String, account: String) -> String? {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func writeKeychain(service: String, account: String, value: String) {
        let data = Data(value.utf8)
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs = [kSecValueData as String: data]
        let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    private static func deleteKeychain(service: String, account: String) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }
}
