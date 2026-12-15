import Foundation
import AVFoundation

// MARK: - 本地音乐库：索引存储 + 扫描器
//
// 目标路径（fork 后放置）：
//   Sources/Coda/Core/LocalLibrary/LocalLibraryStore.swift
//
// 设计要点：
//   - 索引用 JSON 持久化（App Support/LocalLibrary/index.json），轻量、可读、易迁移；
//   - 音频文件本身放在 Documents/本地音乐/（Files App 可见），索引只存元数据 + 相对路径；
//   - 元数据解析用 AVURLAsset（读内嵌 title/artist/album/artwork/duration），失败降级为文件名。

/// 本地库目录约定。追加到 CodaPaths 的语义，但不改现有枚举。
enum LocalLibraryPaths {
    /// 用户可见的本地音乐目录（Documents/本地音乐）。
    static var mediaRoot: URL {
        #if os(iOS)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("本地音乐", isDirectory: true)
        #else
        return CodaDirectories.applicationSupport("LocalLibrary")
        #endif
    }

    /// 索引文件。
    static var indexFile: URL {
        CodaDirectories.applicationSupport("LocalLibrary").appendingPathComponent("index.json", isDirectory: false)
    }
}

/// 本地库索引的持久化与查询。
final class LocalLibraryStore: ObservableObject {
    @Published private(set) var records: [LocalTrackRecord] = []

    private let queue = DispatchQueue(label: "coda.local-library.store")
    private var loaded = false

    init() {
        loadIfNeeded()
    }

    /// 惰性加载索引（避免启动即读盘）。
    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: LocalLibraryPaths.indexFile),
              let decoded = try? JSONDecoder().decode([LocalTrackRecord].self, from: data) else {
            records = []
            return
        }
        records = decoded
    }

    /// 扫描 mediaRoot 下所有音频文件，更新索引，返回新增数量。
    func rescan() async -> Int {
        let scanned = await LocalLibraryScanner.scan(root: LocalLibraryPaths.mediaRoot)
        let before = Set(records.map(\.id))
        var added = 0
        for r in scanned where !before.contains(r.id) { added += 1 }
        queue.sync { records = scanned.sorted { $0.title.localizedCompare($1.title) == .orderedAscending } }
        save()
        return added
    }

    /// 新增一条记录（导入单个文件后调用）。
    func upsert(_ record: LocalTrackRecord) {
        queue.sync {
            records.removeAll { $0.id == record.id }
            records.append(record)
            records.sort { $0.title.localizedCompare($1.title) == .orderedAscending }
        }
        save()
    }

    /// 移除一条记录（文件被删除时）。
    func remove(id: Int) {
        queue.sync { records.removeAll { $0.id == id } }
        save()
    }

    func record(forRelativePath path: String) -> LocalTrackRecord? {
        records.first { $0.relativePath == path }
    }

    /// 绝对文件 URL（相对路径 → mediaRoot 下）。
    func fileURL(for record: LocalTrackRecord) -> URL {
        LocalLibraryPaths.mediaRoot.appendingPathComponent(record.relativePath)
    }

    private func save() {
        var snapshot: [LocalTrackRecord]
        queue.sync { snapshot = records }
        do {
            try FileManager.default.createDirectory(at: LocalLibraryPaths.indexFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: LocalLibraryPaths.indexFile, options: .atomic)
        } catch {
            // 索引写入失败不影响播放；记录日志。
            RunLog.error(.storage, "本地库索引写入失败: \(error)")
        }
    }
}

/// 扫描器：遍历目录、解析元数据、生成索引记录。
enum LocalLibraryScanner {
    /// 支持的音频扩展名。
    static let audioExtensions: Set<String> = ["mp3", "flac", "m4a", "wav", "aac", "aiff", "ape", "ogg"]

    static func scan(root: URL) async -> [LocalTrackRecord] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }

        let urls: [URL]
        if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
            var collected: [URL] = []
            for case let url as URL in enumerator {
                if audioExtensions.contains(url.pathExtension.lowercased()) {
                    collected.append(url)
                }
            }
            urls = collected
        } else {
            urls = []
        }

        var records: [LocalTrackRecord] = []
        for url in urls {
            if let record = await Self.parse(url, root: root) {
                records.append(record)
            }
        }
        return records
    }

    /// 解析单个文件，失败降级为文件名。
    static func parse(_ url: URL, root: URL) async -> LocalTrackRecord? {
        let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
        let fallbackTitle = url.deletingPathExtension().lastPathComponent

        var title = fallbackTitle
        var artist = ""
        var album = ""
        var durationMS = 0
        var fileSize: Int64 = 0

        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            fileSize = Int64(size)
        }

        // 用 AVURLAsset 读内嵌元数据（不阻塞主线程，用 async 方式）。
        let asset = AVURLAsset(url: url)
        do {
            let metas = try await asset.load(.commonMetadata)
            for item in metas {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    if let v = try await item.load(.stringValue), !v.isEmpty { title = v }
                case .commonKeyArtist:
                    if let v = try await item.load(.stringValue) { artist = v }
                case .commonKeyAlbumName:
                    if let v = try await item.load(.stringValue) { album = v }
                default: break
                }
            }
            let dur = try await asset.load(.duration)
            durationMS = Int(CMTimeGetSeconds(dur) * 1000)
        } catch {
            // 元数据读取失败，用文件名降级。
        }

        return LocalTrackRecord(
            id: LocalTrackRecord.stableID(forRelativePath: relative),
            relativePath: relative,
            title: title,
            artist: artist,
            album: album,
            durationMS: durationMS,
            fileSize: fileSize,
            artworkKey: nil
        )
    }
}
