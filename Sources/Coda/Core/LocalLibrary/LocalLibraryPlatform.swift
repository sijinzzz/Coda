import Foundation
import AVFoundation
import Combine

// MARK: - 本地音乐库（iPhone 本地文件）
//
// 目标路径（fork 后放置）：
//   Sources/Coda/Core/LocalLibrary/LocalLibraryPlatform.swift
//
// 职责：
//   1. 作为 Coda 的一个"虚拟平台"（MusicPlatform），提供本地音乐文件的浏览能力；
//   2. 复用 Coda 的 FileAudioSource 播放本地文件；
//   3. 不接入账号体系（本地文件无需登录），但为满足 MusicPlatform 协议，实现一个空会话。
//
// 关键复用点：
//   - MusicProvider.locallibrary —— 平台标识（在 MusicProvider.swift 内定义，全小写）
//   - FileAudioSource —— 本地文件播放（InputStream 读文件 + seek）
//   - Track / ProviderSong / AlbumRef / ArtistRef —— 统一歌曲模型

/// 本地音乐文件的一条索引记录（持久化到 JSON，非数据库，简单够用）。
struct LocalTrackRecord: Codable, Hashable, Identifiable {
    /// 稳定 id：用文件相对路径的稳定哈希，避免绝对路径变化导致 id 漂移。
    let id: Int
    /// 相对 CodaPaths 本地音乐目录的相对路径（跨启动稳定）。
    let relativePath: String
    let title: String
    let artist: String
    let album: String
    let durationMS: Int
    let fileSize: Int64
    /// 封面：内嵌 artwork 提取后存到 ImageCache 的 key（可空）。
    var artworkKey: String?

    /// 本地库 id 用负数域，与平台正数 id 隔离。
    static func stableID(forRelativePath path: String) -> Int {
        var h = 5381
        for b in path.utf8 { h = (h &* 33) &+ Int(b) }
        return -(h & 0x7fff_ffff)
    }
}

/// 本地音乐库的平台实现。
@MainActor
final class LocalLibraryPlatform: MusicPlatform {
    nonisolated let descriptor: PlatformDescriptor

    let library: LocalLibraryStore
    /// 本地文件音源，挂到 descriptor 让播放引擎自动解析。
    let audioSource: LocalAudioSource

    init() {
        let store = LocalLibraryStore()
        library = store
        audioSource = LocalAudioSource(library: store)
        descriptor = PlatformDescriptor(
            provider: .locallibrary,
            name: "本地音乐",
            shortName: "本地",
            palette: [0x4A90D9, 0x357ABD, 0x5BA3E6, 0x6DB3F2],
            endpoints: [.playback: PlatformEndpoint("playback")],
            audioSource: audioSource
        )
    }

    // MARK: - PlatformSession（本地库无会话，全部返回空实现）

    var hasSession: Bool { false }
    func sessionUserID(among saved: [MusicAccount]) -> String { "" }
    var activeUserID: String { "" }
    var sessionCredentials: [String: String] { [:] }
    var sessionProfile: PlatformProfile? { nil }

    func restoreSession(_ account: MusicAccount) throws {}
    func clearSession() throws {}
    func identify(credentials: [String: String], nickname: String, readsProfile: Bool) async throws -> PlatformProfile {
        throw MusicProviderError.unsupported
    }
    func acceptsImported(_ account: MusicAccount) -> Bool { false }
    func validity(of account: MusicAccount) async throws -> MusicAccountValidity { throw MusicProviderError.unsupported }
    func membership(of account: MusicAccount) async throws -> (MusicMembership, PlatformProfile?) {
        throw MusicProviderError.unsupported
    }

    // MARK: - 本地库特有：浏览接口

    /// 所有已导入的本地歌曲，映射成统一 Track。
    func allTracks() -> [Track] { library.records.map(LocalLibraryPlatform.track(from:)) }

    /// 按专辑聚合（简单字符串去重），供浏览页分组。
    func albums() -> [AlbumRef] {
        let names = Set(library.records.map(\.album)).filter { !$0.isEmpty }
        return names.map { AlbumRef(id: LocalTrackRecord.stableID(forRelativePath: "album:\($0)"), name: $0, picUrl: nil) }
    }

    /// 按艺术家聚合。
    func artists() -> [ArtistRef] {
        let names = Set(library.records.map(\.artist)).filter { !$0.isEmpty }
        return names.map { ArtistRef(id: LocalTrackRecord.stableID(forRelativePath: "artist:\($0)"), name: $0) }
    }

    /// 把一条本地索引映射成 Coda 的 Track。
    static func track(from record: LocalTrackRecord) -> Track {
        let source = MusicProvider.locallibrary
        let song = ProviderSong(
            id: record.id,
            name: record.title,
            artists: record.artist,
            album: record.album,
            coverURL: record.artworkKey.flatMap { URL(string: "local-artwork://\($0)") },
            duration: TimeInterval(record.durationMS) / 1000,
            source: source
        )
        let artists = record.artist.isEmpty ? [] : record.artist.split(separator: "/").map {
            ArtistRef(id: LocalTrackRecord.stableID(forRelativePath: "artist:\($0.trimmingCharacters(in: .whitespaces))"), name: String($0.trimmingCharacters(in: .whitespaces)))
        }
        return Track(id: record.id, song: song, artists: artists, album: AlbumRef(id: 0, name: record.album, picUrl: nil))
    }
}
