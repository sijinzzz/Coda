import Foundation

// MARK: - 本地音乐库：音源
//
// 目标路径（fork 后放置）：
//   Sources/Coda/Core/LocalLibrary/LocalAudioSource.swift
//
// 职责：把本地 Track 解析成指向沙盒内文件的 ResolvedAudioSource，
//       播放引擎据此走 FileAudioSource（InputStream 读文件 + seek）。
//
// 关键点：
//   - resolve 直接返回 file:// URL，无需网络、无需解密；
//   - 实现 AudioSource 协议，挂到 LocalLibraryPlatform.descriptor.audioSource。

/// 本地文件的音源实现。
/// 标注 `@unchecked Sendable`：持有 `LocalLibraryStore`（ObservableObject，非 Sendable），
/// 但该 store 的读写都在自身串行队列上，跨 actor 访问安全。
struct LocalAudioSource: AudioSource, @unchecked Sendable {
    let id: AudioSourceID = AudioSourceID(rawValue: "locallibrary")
    let library: LocalLibraryStore

    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { true }

    /// 本地库不跨平台换源：只有当 query 属于本地库时才返回结果。
    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        guard query.origin == .locallibrary else { return nil }

        // 用 query.target 反查本地记录（这里简化：直接按标题匹配，够个人用）。
        // 更稳妥的做法是通过 id 反查，但 AudioSourceQuery 不直接携带本地 id，
        // 故这里用 title+artist 精确匹配。
        guard let record = library.records.first(where: {
            $0.title == query.title && ($0.artist == query.artists.first ?? "" || query.artists.isEmpty)
        }) else { return nil }

        let url = library.fileURL(for: record)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        return AudioSourceStream(url: url, quality: nil, bitrate: nil, title: nil)
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [AudioQualityOption] {
        [] // 本地文件无多档音质
    }
}
