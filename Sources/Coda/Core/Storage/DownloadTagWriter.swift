import AVFoundation
import Foundation

/// Writes the tags Coda already owns into a finished download, so other
/// players see the cover art and lyrics too.
///
/// Coda keeps cover art and lyrics in its own metadata store, separate
/// from the audio file, which is why a song downloaded by Coda shows
/// nothing in another player. This writer embeds those same bytes:
/// title / artist / album, the cached cover image, and the matched LRC
/// lyrics.
///
/// Formats (first version):
/// - MP3: a new ID3v2.3 tag (TIT2 / TPE1 / TALB / USLT / APIC). The old
///   ID3v2 header and ID3v1 tail are stripped first, so tagging twice
///   does not stack tags.
/// - FLAC: the VORBIS_COMMENT block is rebuilt (TITLE / ARTIST / ALBUM /
///   LYRICS) and a PICTURE block is added. Every other metadata block
///   and all audio frames are kept byte-for-byte.
/// - M4A: AVAssetExportSession with the passthrough preset rewrites the
///   container with new metadata and leaves the audio untouched.
/// - AAC / OGG / WAV: not written in this version; the song is skipped
///   with a log line and its file is left exactly as downloaded.
///
/// No third-party libraries: MP3 and FLAC are plain byte manipulation,
/// M4A goes through AVFoundation.
///
/// WARNING (unverified locally): there is no Mac / Swift toolchain in
/// the build environment, so this file has NOT been compiled or run.
/// Verify on a real device: download one MP3, one FLAC and one M4A,
/// then check each file in another player / tag reader (title, artist,
/// album, lyrics, cover), and confirm the song still plays in Coda
/// after Coda is killed and reopened.
enum DownloadTagWriter {

    struct TagInput: Sendable {
        let title: String
        let artist: String
        let album: String
        let lyrics: String?
        let coverData: Data?
        let coverMime: String
    }

    enum Outcome {
        case tagged(format: String)
        case skipped(reason: String)
        case failed(error: Error)
    }

    enum TagError: Error {
        case exportUnavailable
        case exportFailed
        case unsupportedFormat(String)
    }

    // MARK: - Entry point (called from DownloadManager)

    /// Tags one finished download, then makes Coda's index agree with
    /// the new bytes. Never throws: every failure comes back as
    /// `.failed`, every expected no-op as `.skipped`.
    static func tag(track: Track, assetID: String, store: OfflineStore,
                    metadata: OfflineMetadataStore, scope: String) async -> Outcome {
        do {
            return try await tagThrowing(track: track, assetID: assetID, store: store, metadata: metadata, scope: scope)
        } catch {
            return .failed(error: error)
        }
    }

    private static func tagThrowing(track: Track, assetID: String, store: OfflineStore,
                                    metadata: OfflineMetadataStore, scope: String) async throws -> Outcome {
        guard let record = try await store.record(id: assetID), record.state == .complete else {
            return .skipped(reason: "下载记录不存在或未完成")
        }
        // A checksum in the identity means the file's bytes are pinned:
        // rewriting them would break the MD5 check and Coda would
        // delete the song on its next lazy check. Only checksum-free
        // (custom-source) downloads are tagged.
        guard record.descriptor.identity.contentMD5.isEmpty else {
            return .skipped(reason: "带 MD5 校验的老下载，写标签会破坏校验")
        }
        let resources = try await store.playableCopies(accountScope: scope, trackID: track.id)
        guard let url = resources.first(where: { $0.descriptor.identity.id == assetID })?.url else {
            return .skipped(reason: "找不到音频文件")
        }
        let format = record.descriptor.identity.format
        guard [.mp3, .flac, .m4a].contains(format) else {
            return .skipped(reason: "\(format.rawValue) 格式暂不支持写标签")
        }
        let lyrics = await metadata.lyrics(trackID: track.id, scope: scope)?.response?.lrc?.lyric
            .flatMap { $0.isEmpty ? nil : $0 }
        var coverData: Data?
        var coverMime = ""
        if let picURL = track.album.picUrl.flatMap(URL.init(string:)),
           let data = await metadata.artwork(url: picURL, scope: scope), !data.isEmpty,
           let mime = mimeType(of: data) {
            coverData = data
            coverMime = mime
        }
        let input = TagInput(title: track.name, artist: track.artistNames, album: track.album.name,
                             lyrics: lyrics, coverData: coverData, coverMime: coverMime)
        guard !input.title.isEmpty || !input.artist.isEmpty || !input.album.isEmpty
                || input.lyrics != nil || input.coverData != nil else {
            return .skipped(reason: "没有可写的标签内容")
        }
        // The byte work runs off the main actor; the index update below
        // runs back on the store's actor.
        let newByteCount = try await Task.detached(priority: .utility) {
            try await writeTags(at: url, format: format, input: input)
        }.value
        guard let newByteCount else {
            return .skipped(reason: "文件内容没有变化")
        }
        let modificationDate = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try await store.updateDescriptorAfterTagging(id: assetID, byteCount: newByteCount, modificationDate: modificationDate)
        return .tagged(format: format.rawValue)
    }

    // MARK: - File rewriting

    /// Rewrites the file at `url` with the tags, replacing it
    /// atomically. Returns the new byte count, or nil when the file
    /// was left unchanged. Throws on any failure; the original file
    /// is left untouched.
    private static func writeTags(at url: URL, format: OfflineAudioFormat, input: TagInput) async throws -> Int64? {
        switch format {
        case .mp3, .flac:
            let original = try Data(contentsOf: url)
            let tagged = format == .mp3 ? writeMP3(data: original, input: input) : writeFLAC(data: original, input: input)
            guard tagged != original else { return nil }
            try replaceFile(at: url, with: tagged)
            return Int64(tagged.count)
        case .m4a:
            return try await writeM4A(url: url, input: input)
        case .aac, .ogg, .wav:
            throw TagError.unsupportedFormat(format.rawValue)
        }
    }

    /// Writes `data` over the file at `url` via a temp file in the
    /// same directory, then restores the file-protection attributes
    /// Coda sets on downloaded files.
    private static func replaceFile(at url: URL, with data: Data) throws {
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).tagtmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            try FileManager.default.replaceItem(at: url, withItemAt: tempURL, backupItemName: nil, resultingItemURL: nil)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
        try protect(url)
    }

    private static func protect(_ url: URL) throws {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutable.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }

    /// JPEG -> image/jpeg, PNG -> image/png, anything else -> nil
    /// (the cover is then skipped, not written with a wrong mime).
    private static func mimeType(of data: Data) -> String? {
        if data.count >= 3, data[0] == 0xFF, data[1] == 0xD8, data[2] == 0xFF { return "image/jpeg" }
        if data.count >= 8, data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47,
           data[4] == 0x0D, data[5] == 0x0A, data[6] == 0x1A, data[7] == 0x0A { return "image/png" }
        return nil
    }

    // MARK: - M4A (AVFoundation passthrough export)

    private static func writeM4A(url: URL, input: TagInput) async throws -> Int64? {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw TagError.exportUnavailable
        }
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        session.outputURL = tempURL
        session.outputFileType = .m4a
        session.metadata = metadataItems(input: input)
        session.shouldOptimizeForNetworkUse = false
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                if session.status == .completed {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: session.error ?? TagError.exportFailed)
                }
            }
        }
        do {
            try FileManager.default.replaceItem(at: url, withItemAt: tempURL, backupItemName: nil, resultingItemURL: nil)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
        try protect(url)
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize else { throw TagError.exportFailed }
        return Int64(size)
    }

    private static func metadataItems(input: TagInput) -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        func text(_ identifier: AVMetadataIdentifier, _ value: String) {
            guard !value.isEmpty else { return }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            items.append(item)
        }
        text(.commonIdentifierTitle, input.title)
        text(.commonIdentifierArtist, input.artist)
        text(.commonIdentifierAlbumName, input.album)
        if let lyrics = input.lyrics, !lyrics.isEmpty {
            let item = AVMutableMetadataItem()
            item.identifier = .iTunesMetadataLyrics
            item.value = lyrics as NSString
            // Raw value of kCMMetadataDataType_UTF8; not verified on device.
            item.dataType = "com.apple.metadata.datatype.UTF-8"
            items.append(item)
        }
        if let cover = input.coverData, !cover.isEmpty {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierArtwork
            item.value = cover as NSData
            // Raw values of kCMMetadataDataType_PNG / _JPEG; not verified on device.
            item.dataType = input.coverMime == "image/png"
                ? "com.apple.metadata.datatype.PNG" : "com.apple.metadata.datatype.JPEG"
            items.append(item)
        }
        return items
    }

    // MARK: - Byte helpers

    private static func u32BE(_ value: UInt32) -> Data {
        Data([UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
              UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private static func u32LE(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
              UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)])
    }

    /// ID3 synchsafe size: 4 bytes, 7 bits each.
    private static func synchsafe(_ value: Int) -> Data {
        Data([UInt8((value >> 21) & 0x7F), UInt8((value >> 14) & 0x7F),
              UInt8((value >> 7) & 0x7F), UInt8(value & 0x7F)])
    }

    private static func readSynchsafe(_ data: Data, offset: Int) -> Int {
        let b0 = Int(data[offset]) & 0x7F
        let b1 = Int(data[offset + 1]) & 0x7F
        let b2 = Int(data[offset + 2]) & 0x7F
        let b3 = Int(data[offset + 3]) & 0x7F
        return (b0 << 21) | (b1 << 14) | (b2 << 7) | b3
    }

    private static func readU32BE(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }

    private static func readU16BE(_ data: Data, offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    /// UTF-16LE with BOM, as ID3v2.3 encoding 3 requires.
    private static func utf16WithBOM(_ string: String) -> Data {
        var out = Data([0xFF, 0xFE])
        if let encoded = string.data(using: .utf16LittleEndian) {
            out.append(encoded)
        }
        return out
    }

    // MARK: - MP3 / ID3v2.3

    /// One ID3v2.3 frame: 4-byte ID + 4-byte big-endian size
    /// + 2-byte flags (0) + payload.
    private static func id3Frame(id: String, payload: Data) -> Data {
        var frame = Data()
        frame.append(Data(id.utf8))
        frame.append(u32BE(UInt32(payload.count)))
        frame.append(Data([0, 0]))
        frame.append(payload)
        return frame
    }

    /// Text frame, encoding 3 (UTF-16 with BOM), terminated 00 00.
    /// Encoding 3 — NOT ISO-8859-1, or Chinese turns to garbage.
    private static func textFrame(id: String, text: String) -> Data? {
        guard !text.isEmpty else { return nil }
        var payload = Data([3])
        payload.append(utf16WithBOM(text))
        payload.append(Data([0, 0]))
        return id3Frame(id: id, payload: payload)
    }

    /// USLT (unsynchronised lyrics): encoding 3, language "eng",
    /// empty content descriptor (UTF-16, terminated), then lyrics.
    private static func usltFrame(lyrics: String) -> Data? {
        guard !lyrics.isEmpty else { return nil }
        var payload = Data([3])
        payload.append(Data("eng".utf8))
        payload.append(Data([0xFF, 0xFE, 0, 0])) // empty descriptor
        payload.append(utf16WithBOM(lyrics))
        return id3Frame(id: "USLT", payload: payload)
    }

    /// APIC (attached picture): encoding 3, mime + 00, type 3
    /// (front cover), empty UTF-16 description, image bytes.
    private static func apicFrame(cover: Data, mime: String) -> Data? {
        guard !cover.isEmpty else { return nil }
        var payload = Data([3])
        payload.append(Data(mime.utf8))
        payload.append(Data([0]))
        payload.append(Data([3]))
        payload.append(Data([0xFF, 0xFE, 0, 0])) // empty description
        payload.append(cover)
        return id3Frame(id: "APIC", payload: payload)
    }

    private static func writeMP3(data: Data, input: TagInput) -> Data {
        var audio = data
        // Strip an existing ID3v2 header (10-byte header +
        // synchsafe size). The old tag's frames are dropped.
        if audio.count >= 10,
           audio[0] == 0x49, audio[1] == 0x44, audio[2] == 0x33 { // "ID3"
            let tagSize = readSynchsafe(audio, offset: 6)
            let total = 10 + tagSize
            if total <= audio.count {
                audio = audio.subdata(in: total..<audio.count)
            }
        }
        // Strip a trailing ID3v1 tag (128 bytes, starts with "TAG").
        if audio.count >= 128,
           audio[audio.count - 128] == 0x54, audio[audio.count - 127] == 0x41,
           audio[audio.count - 126] == 0x47 {
            audio = audio.subdata(in: 0..<(audio.count - 128))
        }

        var frames = Data()
        if let frame = textFrame(id: "TIT2", text: input.title) { frames.append(frame) }
        if let frame = textFrame(id: "TPE1", text: input.artist) { frames.append(frame) }
        if let frame = textFrame(id: "TALB", text: input.album) { frames.append(frame) }
        if let lyrics = input.lyrics, let frame = usltFrame(lyrics: lyrics) { frames.append(frame) }
        if let cover = input.coverData, let frame = apicFrame(cover: cover, mime: input.coverMime) {
            frames.append(frame)
        }

        var out = Data()
        out.append(Data("ID3".utf8))
        out.append(Data([3, 0, 0])) // version 2.3, flags 0
        out.append(synchsafe(frames.count))
        out.append(frames)
        out.append(audio)
        return out
    }

    // MARK: - FLAC

    /// Width/height of a JPEG or PNG, for the PICTURE block.
    /// Returns (0, 0) when the format is unknown; the picture
    /// still embeds fine, players just don't know its size upfront.
    private static func imageSize(of data: Data) -> (width: Int, height: Int) {
        // PNG: IHDR at bytes 16..23, big-endian.
        if data.count >= 24,
           data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 {
            return (Int(readU32BE(data, offset: 16)), Int(readU32BE(data, offset: 20)))
        }
        // JPEG: scan markers for a SOF0/1/2 frame.
        guard data.count > 4, data[0] == 0xFF, data[1] == 0xD8 else { return (0, 0) }
        var offset = 2
        while offset + 9 < data.count {
            guard data[offset] == 0xFF else { break }
            let marker = data[offset + 1]
            if marker == 0xD9 || marker == 0xDA { break } // EOI / SOS
            let length = Int(readU16BE(data, offset: offset + 2))
            if length < 2 || offset + 2 + length > data.count { break }
            if marker == 0xC0 || marker == 0xC1 || marker == 0xC2 {
                let height = Int(readU16BE(data, offset: offset + 5))
                let width = Int(readU16BE(data, offset: offset + 7))
                return (width, height)
            }
            offset += 2 + length
        }
        return (0, 0)
    }

    private static func vorbisCommentBlock(input: TagInput) -> Data {
        var body = Data()
        let vendor = Data("Coda".utf8)
        body.append(u32LE(UInt32(vendor.count)))
        body.append(vendor)
        var comments: [String] = []
        if !input.title.isEmpty { comments.append("TITLE=\(input.title)") }
        if !input.artist.isEmpty { comments.append("ARTIST=\(input.artist)") }
        if !input.album.isEmpty { comments.append("ALBUM=\(input.album)") }
        if let lyrics = input.lyrics, !lyrics.isEmpty { comments.append("LYRICS=\(lyrics)") }
        body.append(u32LE(UInt32(comments.count)))
        for comment in comments {
            let bytes = Data(comment.utf8)
            body.append(u32LE(UInt32(bytes.count)))
            body.append(bytes)
        }
        return body
    }

    private static func pictureBlock(cover: Data, mime: String) -> Data {
        let size = imageSize(of: cover)
        var body = Data()
        body.append(u32BE(3)) // picture type 3: front cover
        let mimeData = Data(mime.utf8)
        body.append(u32BE(UInt32(mimeData.count)))
        body.append(mimeData)
        body.append(u32BE(0)) // empty description
        body.append(u32BE(UInt32(size.width)))
        body.append(u32BE(UInt32(size.height)))
        body.append(u32BE(24)) // colour depth
        body.append(u32BE(0)) // colours (0 = unknown)
        body.append(u32BE(UInt32(cover.count)))
        body.append(cover)
        return body
    }

    private static func writeFLAC(data: Data, input: TagInput) -> Data {
        // Not a FLAC file at all: return the bytes unchanged and
        // let the caller treat it as "nothing changed".
        guard data.count >= 4,
              data[0] == 0x66, data[1] == 0x4C, data[2] == 0x61, data[3] == 0x43 else { // "fLaC"
            return data
        }
        // Parse existing metadata blocks: 1-byte header (last flag
        // + type) + 3-byte big-endian length + payload. Keep every
        // block except VORBIS_COMMENT (4) and PICTURE (6); the
        // audio frames start right after the last metadata block.
        struct Block { let type: Int; let payload: Data }
        var kept: [Block] = []
        var offset = 4
        var audioStart = data.count
        var foundLast = false
        while offset + 4 <= data.count {
            let header = data[offset]
            let type = Int(header & 0x7F)
            let isLast = (header & 0x80) != 0
            let length = (Int(data[offset + 1]) << 16) | (Int(data[offset + 2]) << 8) | Int(data[offset + 3])
            let payloadStart = offset + 4
            let payloadEnd = min(payloadStart + length, data.count)
            if type != 4 && type != 6 {
                kept.append(Block(type: type, payload: data.subdata(in: payloadStart..<payloadEnd)))
            }
            offset = payloadEnd
            if isLast {
                audioStart = offset
                foundLast = true
                break
            }
        }
        // If the block chain never terminated, give up cleanly:
        // return the original bytes unchanged.
        guard foundLast else { return data }

        var newBlocks: [Block] = kept
        newBlocks.append(Block(type: 4, payload: vorbisCommentBlock(input: input)))
        if let cover = input.coverData, !cover.isEmpty {
            newBlocks.append(Block(type: 6, payload: pictureBlock(cover: cover, mime: input.coverMime)))
        }

        var out = Data("fLaC".utf8)
        for (index, block) in newBlocks.enumerated() {
            let isLast = index == newBlocks.count - 1
            var header = UInt8(block.type & 0x7F)
            if isLast { header |= 0x80 }
            out.append(Data([header]))
            let length = block.payload.count
            out.append(Data([UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]))
            out.append(block.payload)
        }
        out.append(data.subdata(in: audioStart..<data.count))
        return out
    }
}
