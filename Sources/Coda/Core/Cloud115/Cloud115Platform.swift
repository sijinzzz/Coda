import Foundation

// MARK: - 115 网盘：平台实现 + 音源
//
// 目标路径（fork 后放置）：
//   Sources/Coda/Core/Cloud115/Cloud115Platform.swift
//
// 职责：
//   1. Cloud115Platform 实现 MusicPlatform，注册到 PlatformRegistry；
//   2. 提供"浏览网盘文件 / 递归导入音频"能力；
//   3. Cloud115AudioSource 实现 AudioSource，resolve 时调 downurl 拿直链，
//      交给播放引擎的 RemoteAudioSource 流式播放。

/// 115 网盘平台实现。
@MainActor
final class Cloud115Platform: MusicPlatform {
    nonisolated let descriptor: PlatformDescriptor

    let auth = Cloud115AuthService.shared
    let client = Cloud115APIClient()
    let audioSource: Cloud115AudioSource

    init() {
        audioSource = Cloud115AudioSource(auth: auth, client: client)
        descriptor = PlatformDescriptor(
            provider: .cloud115,
            name: "115 网盘",
            shortName: "115",
            palette: [0x2E6BE6, 0x1F5BD0, 0x4A8AF0, 0x6BA3FF],
            endpoints: [
                .cloud: PlatformEndpoint("cloud"),
                .cloudChanges: PlatformEndpoint("cloudChanges"),
                .playback: PlatformEndpoint("playback"),
            ],
            audioSource: audioSource
        )
    }

    // MARK: - PlatformSession（方案 A：无扫码登录，但满足协议）

    var hasSession: Bool { auth.isAuthorized }
    func sessionUserID(among saved: [MusicAccount]) -> String { "" }
    var activeUserID: String { "" }
    var sessionCredentials: [String: String] { [:] }
    var sessionProfile: PlatformProfile? { nil }

    func restoreSession(_ account: MusicAccount) throws {}
    func clearSession() throws { auth.clear() }
    func identify(credentials: [String: String], nickname: String, readsProfile: Bool) async throws -> PlatformProfile {
        throw MusicProviderError.unsupported
    }
    func acceptsImported(_ account: MusicAccount) -> Bool { false }
    func validity(of account: MusicAccount) async throws -> MusicAccountValidity {
        auth.isAuthorized ? .valid : .invalid
    }
    func membership(of account: MusicAccount) async throws -> (MusicMembership, PlatformProfile?) {
        throw MusicProviderError.unsupported
    }

    // MARK: - 115 特有：浏览 / 导入

    /// 列出某目录（cid）下的文件。
    func listFiles(cid: String) async throws -> [Cloud115File] {
        let token = try await auth.validAccessToken()
        return try await client.listFiles(cid: cid, token: token)
    }

    /// 递归列出某目录下所有音频，映射成 Track。
    func audioTracks(cid: String) async throws -> [Track] {
        let token = try await auth.validAccessToken()
        let files = try await client.listAllAudio(cid: cid, token: token)
        return files.map(Self.track(from:))
    }

    /// 搜索网盘音频，映射成 Track。
    func searchTracks(keyword: String) async throws -> [Track] {
        let token = try await auth.validAccessToken()
        let files = try await client.search(keyword: keyword, token: token)
        return files.filter(\.isAudio).map(Self.track(from:))
    }

    /// 把 115 文件映射成 Coda Track（fid 存进 pluginData，供 resolve 反查）。
    static func track(from file: Cloud115File) -> Track {
        let title = (file.name as NSString).deletingPathExtension
        let song = ProviderSong(
            id: Self.stableID(forFileId: file.fileId),
            name: title,
            artists: "",
            album: "",
            coverURL: nil,
            duration: 0,
            source: .cloud115
        )
        // 把 fid 存进 pluginData，供 Cloud115AudioSource.resolve 反查。
        let reference: PlatformTrackReference = .plugin(.cloud115, ["fid": .string(file.fileId)])
        let songWithFid = song.with(reference: reference)
        return Track(id: songWithFid.id, song: songWithFid, artists: [], album: AlbumRef(id: 0, name: "", picUrl: nil))
    }

    /// 115 文件 id 是字符串，映射成 Coda 的 Int id（负数域隔离）。
    static func stableID(forFileId fid: String) -> Int {
        var h = 5381
        for b in fid.utf8 { h = (h &* 33) &+ Int(b) }
        return -(h & 0x7fff_ffff)
    }
}

/// 115 网盘音源：resolve 时取直链，交给 RemoteAudioSource 播放。
/// 标注 `@unchecked Sendable`：持有 AuthService / APIClient（非 Sendable class），
/// 但两者内部用 NSLock 保证线程安全。
struct Cloud115AudioSource: AudioSource, @unchecked Sendable {
    let id: AudioSourceID = AudioSourceID(rawValue: "cloud115")
    let auth: Cloud115AuthService
    let client: Cloud115APIClient

    func isAvailable() async -> Bool { auth.isAuthorized }
    func isSignedIn() async -> Bool { auth.isAuthorized }

    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        guard query.origin == .cloud115 else { return nil }

        // 从 reference.pluginData 反查 115 文件 fid。
        guard let fid = query.reference?.pluginData?["fid"]?.string else { return nil }

        let token = try await auth.validAccessToken()
        let url = try await client.downURL(fileId: fid, token: token)
        return AudioSourceStream(url: url, quality: nil, bitrate: nil, title: nil)
    }

    func qualityOptions(_ query: AudioSourceQuery) async throws -> [AudioQualityOption] {
        [] // 网盘文件单档
    }
}
