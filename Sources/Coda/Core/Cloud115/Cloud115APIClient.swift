import Foundation

// MARK: - 115 网盘：API 客户端
//
// 目标路径（fork 后放置）：
//   Sources/Coda/Core/Cloud115/Cloud115APIClient.swift
//
// 封装 115 开放平台接口（proapi.115.com / passportapi.115.com）。
// 已核对的接口常量（见 115 官方开放文档）：
//   - 刷新 token    POST https://passportapi.115.com/open/refreshToken
//   - 用户信息      GET  https://proapi.115.com/open/user/info
//   - 列目录        GET  https://proapi.115.com/open/ufile/files
//   - 搜索文件      GET  https://proapi.115.com/open/ufile/search
//   - 取下载直链    GET  https://proapi.115.com/open/ufile/downurl
//
// 设计要点：
//   - 所有请求带 Authorization: Bearer <access_token>；
//   - 401 时抛 Cloud115Error.unauthorized，由 AuthService 刷新后重试；
//   - 直链短时效，不缓存。

enum Cloud115Error: LocalizedError {
    case unauthorized
    case invalidResponse
    case notAuthorizedYet
    case network(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: "115 授权已失效，请重新粘贴 refresh_token"
        case .invalidResponse: "115 返回数据异常"
        case .notAuthorizedYet: "尚未授权 115 网盘"
        case .network(let m): "网络错误：\(m)"
        }
    }
}

/// 115 文件/目录项。
struct Cloud115File: Codable, Hashable, Identifiable {
    let fileId: String   // fid
    let name: String
    let categoryId: Int? // 文件类别
    let isDir: Bool
    let size: Int64?
    let updateTime: TimeInterval?
    let parentId: String // cid

    var id: String { fileId }
    var isAudio: Bool {
        guard !isDir else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return Cloud115APIClient.audioExtensions.contains(ext)
    }
}

/// 115 网络客户端（无状态，token 由 AuthService 注入）。
/// `@unchecked Sendable`：URLSession 本身线程安全，实例无共享可变状态。
final class Cloud115APIClient: @unchecked Sendable {
    static let audioExtensions: Set<String> = ["mp3", "flac", "m4a", "wav", "aac", "aiff", "ape", "ogg"]

    private let base = URL(string: "https://proapi.115.com")!
    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.httpAdditionalHeaders = ["User-Agent": "Coda/1.0"]
        session = URLSession(configuration: cfg)
    }

    // MARK: - 通用请求

    /// 115 接口统一响应包裹：state/code/data/error。
    private struct Envelope<T: Decodable>: Decodable {
        let state: Bool?
        let code: Int?
        let data: T?
        let error: String?
    }

    private func request<T: Decodable>(_ path: String, query: [String: String] = [:], token: String, method: String = "GET") async throws -> T {
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw Cloud115Error.network(error.localizedDescription)
        }
        guard let http = resp as? HTTPURLResponse else { throw Cloud115Error.invalidResponse }
        if http.statusCode == 401 { throw Cloud115Error.unauthorized }

        let decoder = JSONDecoder()
        if let env = try? decoder.decode(Envelope<T>.self, from: data) {
            if env.error != nil { throw Cloud115Error.invalidResponse }
            if let d = env.data { return d }
        }
        // 有些接口直接返回 data（无包裹），尝试直接解码
        if let direct = try? decoder.decode(T.self, from: data) { return direct }
        throw Cloud115Error.invalidResponse
    }

    // MARK: - 用户信息

    struct Cloud115User: Codable { let userId: String; let nickname: String; let avatar: String? }

    func userInfo(token: String) async throws -> Cloud115User {
        try await request("open/user/info", token: token)
    }

    // MARK: - 列目录 / 搜索

    struct Cloud115FileList: Codable { let count: Int?; let offset: Int?; let pageSize: Int?; let data: [Cloud115File]? }

    /// 列目录。cid=0 为根目录。支持分页。
    func listFiles(cid: String, token: String, offset: Int = 0, limit: Int = 500) async throws -> [Cloud115File] {
        let res: Cloud115FileList = try await request("open/ufile/files", query: [
            "cid": cid, "offset": String(offset), "limit": String(limit), "show_dir": "1"
        ], token: token)
        return res.data ?? []
    }

    /// 递归列出某目录下所有音频文件（用于"导入网盘音乐"）。
    func listAllAudio(cid: String, token: String) async throws -> [Cloud115File] {
        var result: [Cloud115File] = []
        var stack = [cid]
        while let current = stack.popLast() {
            let files = try await listFiles(cid: current, token: token)
            for f in files {
                if f.isDir { stack.append(f.fileId) }
                else if f.isAudio { result.append(f) }
            }
        }
        return result
    }

    func search(keyword: String, token: String) async throws -> [Cloud115File] {
        let res: Cloud115FileList = try await request("open/ufile/search", query: [
            "search_value": keyword, "show_dir": "1"
        ], token: token)
        return res.data ?? []
    }

    // MARK: - 下载直链

    struct Cloud115DownURL: Codable { let url: String? }

    func downURL(fileId: String, token: String) async throws -> URL {
        let res: Cloud115DownURL = try await request("open/ufile/downurl", query: ["fid": fileId], token: token)
        guard let s = res.url, let u = URL(string: s) else { throw Cloud115Error.invalidResponse }
        return u
    }
}
