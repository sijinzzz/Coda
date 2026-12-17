import Combine
import Foundation
import Network
#if os(iOS)
import UIKit
#endif

@MainActor
final class DownloadProgress: ObservableObject {
    struct Value { let received: Int64; let expected: Int64 }
    @Published var values: [UUID: Value] = [:]

    func fraction(for job: DownloadJob) -> Double? {
        if [.verifying, .complete].contains(job.status) { return 1 }
        let value = values[job.id]
        let expected = max(value?.expected ?? 0, job.expectedBytes)
        guard expected > 0 else { return nil }
        return min(1, max(0, Double(value?.received ?? job.receivedBytes) / Double(expected)))
    }
}

/// One track's transfer fraction, split off `TrackDownloadState` so the byte
/// counter that ticks four times a second only redraws its own progress ring.
@MainActor
final class TrackProgressState: ObservableObject {
    @Published private(set) var fraction: Double?
    fileprivate func apply(_ value: Double?) { if value != fraction { fraction = value } }
}

/// One track's download state. Rows observe this instead of the whole manager,
/// so another track's progress event cannot re-evaluate every visible row.
@MainActor
final class TrackDownloadState: ObservableObject {
    struct Value: Equatable {
        var jobID: UUID?
        var status: DownloadStatus?
        var isDownloaded = false
        var isOffline = false
        var needsNetwork = false
    }
    let trackID: Int
    let progress = TrackProgressState()
    @Published private(set) var value = Value()

    var jobID: UUID? { value.jobID }
    /// The pending job's status, or nil when the track has no unfinished job.
    var status: DownloadStatus? { value.status }
    var isDownloaded: Bool { value.isDownloaded }
    var isOffline: Bool { value.isOffline }
    var needsNetwork: Bool { value.needsNetwork }

    fileprivate init(trackID: Int) { self.trackID = trackID }
    fileprivate func apply(_ new: Value) { if new != value { value = new } }
}

@MainActor
final class DownloadManager: ObservableObject {
    /// Downloads come only from the user's custom sources, so they belong to
    /// the device, not to a music account. This is the partition the offline
    /// store and its display data keep them in.
    nonisolated static let scope = "device"

    static let shared: DownloadManager = {
        let root = OfflineStore.shared.directory.appendingPathComponent("downloads", isDirectory: true)
        let manager = DownloadManager(store: .shared, metadata: .shared, persistence: DownloadCatalogStore(directory: root),
                                      transport: BackgroundDownloadTransport(inbox: root.appendingPathComponent("inbox")))
        manager.observeForeground()
        if !CodaPaths.isOfflineUITest { manager.monitorNetwork() }
        Task { await manager.start() }
        return manager
    }()

    typealias Resolver = (Track, String, String) async throws -> OfflineAudioResource
    typealias MetadataFetcher = (Track, String) async -> Void
    @Published private(set) var jobs: [DownloadJob] = []
    @Published private(set) var collections: [DownloadCollection] = []
    @Published private(set) var offlineTracks: [OfflineLibraryTrack] = [] {
        didSet { rebuildDownloadIndex() }
    }
    @Published private(set) var isReady = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var network = DownloadNetworkState.unknown
    private(set) var downloadedTracks: [OfflineLibraryTrack] = []
    private(set) var downloadedTrackIDs: Set<Int> = []
    private(set) var offlineTracksByID: [Int: OfflineLibraryTrack] = [:]
    /// Songs the platform's song cache can play without the network. Downloads
    /// know nothing about the cache, but a row offline needs one answer.
    private(set) var cachedTrackIDs: Set<Int> = []
    private(set) var jobsByTrackID: [Int: DownloadJob] = [:]
    private(set) var pendingJobsByTrackID: [Int: DownloadJob] = [:]
    func isDownloaded(trackID: Int) -> Bool { downloadedTrackIDs.contains(trackID) }
    var pendingJobs: [DownloadJob] {
        jobs.filter { !$0.owners.isEmpty && $0.status != .complete && $0.status != .cancelled }
    }

    var storageAssetIDs: Set<String> {
        Set(catalog.jobs.filter { !$0.owners.isEmpty }.flatMap { [$0.assetID, $0.descriptor?.identity.id].compactMap { $0 } })
    }

    func downloadedSongs(in collectionID: String? = nil) -> [Track] {
        guard let collectionID else { return downloadedTracks.map(\.track) }
        guard let collection = collections.first(where: { $0.id == collectionID }) else { return [] }
        let available = Set(downloadedTracks.map(\.id))
        var seen: Set<Int> = []
        return collection.tracks.filter { available.contains($0.id) && seen.insert($0.id).inserted }
    }

    /// Metadata already held by the phone, shared by all playback entry points.
    func localTracks(for context: PlayContext, likedTrackIDs: Set<Int> = []) -> [Track] {
        if let id = context.downloadCollectionID, let collection = collections.first(where: { $0.id == id }) {
            return collection.tracks
        }
        switch context.kind {
        case .playlist:
            return offlineTracks.map(\.track).filter { likedTrackIDs.contains($0.id) }
        case .album:
            return offlineTracks.map(\.track).filter { $0.album.id == context.id }.sorted { $0.trackNo < $1.trackNo }
        case .artist:
            return offlineTracks.map(\.track).filter { $0.artists.contains { $0.id == context.id } }
        case .cloud:
            return offlineTracks.map(\.track).filter(\.isCloud)
        case .recents:
            return offlineTracks.compactMap { item -> (Track, Date)? in
                guard let played = item.assets.compactMap(\.lastPlayed).max() else { return nil }
                return (item.track, played)
            }.sorted { $0.1 > $1.1 }.map(\.0)
        default:
            return []
        }
    }
    let progress = DownloadProgress()
    private let scope = DownloadManager.scope
    private let store: OfflineStore
    private let metadata: OfflineMetadataStore
    private let persistence: DownloadCatalogStore
    private let transport: any DownloadTransport
    private let resolver: Resolver
    private let metadataFetcher: MetadataFetcher
    private let metadataReader: (Int, String) async -> Track?
    private let cachedTracks: () async -> Set<Int>
    private let retrySleep: (Duration) async throws -> Void
    private var catalog = DownloadCatalog()
    private var networkRetries: [UUID: Int] = [:]
    private var networkRetryTasks: [UUID: Task<Void, Never>] = [:]
    private var workers: [UUID: (attempt: UUID, task: Task<Void, Never>)] = [:]
    private var displayWorkers: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var restoration: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var backgroundCompletion: (() -> Void)?
    private var backgroundEventsDelivered = false
    private var libraryScanID = UUID()
    /// Songs merged while the current scan runs; their entries are newer than
    /// the scan's snapshot, so the scan keeps them when it publishes.
    private var libraryMergedTrackIDs: Set<Int> = []
    private var batchOperations = 0
    private var preparationSuspended = false
    private var foregroundObserver: NSObjectProtocol?
    /// Weak so an entry dies with the last row showing it; the view that asked
    /// for it holds the only strong reference.
    private struct WeakTrackState { weak var state: TrackDownloadState? }
    private var trackStates: [Int: WeakTrackState] = [:]

    init(store: OfflineStore, metadata: OfflineMetadataStore, persistence: DownloadCatalogStore,
         transport: any DownloadTransport,
         resolver: Resolver? = nil,
         metadataFetcher: MetadataFetcher? = nil,
         metadataReader: ((Int, String) async -> Track?)? = nil,
         cachedTracks: @escaping () async -> Set<Int> = { await DownloadManager.platformCachedTrackIDs() },
         retrySleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.store = store
        self.metadata = metadata
        self.persistence = persistence
        self.transport = transport
        self.resolver = resolver ?? { try await CustomSourceDownload.resource(track: $0, level: $1, accountScope: $2) }
        checksCustomSource = resolver == nil
        self.metadataFetcher = metadataFetcher ?? { await metadata.fetchDisplayData(track: $0, scope: $1) }
        self.metadataReader = metadataReader ?? { await metadata.track(id: $0, scope: $1) }
        self.cachedTracks = cachedTracks
        self.retrySleep = retrySleep
    }

    func start() async {
        if let restoration { await restoration.value; return }
        guard !isReady else { return }
        let task = Task {
            await self.restore()
            self.restoration = nil
        }
        restoration = task
        if eventTask == nil {
            let events = transport.events
            eventTask = Task { [weak self] in
                for await event in events {
                    guard let self, !Task.isCancelled else { return }
                    await self.restoration?.value
                    if self.isReady { await self.handle(event) }
                    else if case .backgroundEventsFinished = event {
                        self.backgroundEventsDelivered = true
                        self.finishBackgroundEventsIfPossible()
                    }
                    // Completed receipts remain on disk until restoration can
                    // read the catalog. Drain transient progress in the meantime.
                }
            }
        }
        await task.value
    }

    private func restore() async {
        do {
            catalog = try await persistence.load()
            await adoptAccountDownloads()
            let discarded = catalog.jobs.filter { $0.owners.isEmpty && $0.status == .cancelled }
            catalog.jobs.removeAll { $0.owners.isEmpty && $0.status == .cancelled }
            for job in discarded { try? await persistence.saveResumeData(nil, jobID: job.id) }
            let received = await transport.restoreTasks()
            let existing = Set(received.keys)
            let receipts = try transport.completedDownloads()
            let receiptTokens = Set(receipts.map(\.token))
            let validTokens = Set(catalog.jobs.filter { !$0.owners.isEmpty }.compactMap(\.token))
            for token in existing.subtracting(validTokens) { transport.cancel(token: token) }
            for i in catalog.jobs.indices {
                guard !catalog.jobs[i].owners.isEmpty, catalog.jobs[i].status != .complete else { continue }
                let job = catalog.jobs[i]
                if ![.paused, .cancelled, .failed, .unavailable].contains(job.status),
                          !existing.contains(job.token ?? ""), !receiptTokens.contains(job.token ?? "") {
                    catalog.jobs[i].status = .queued
                    catalog.jobs[i].attempt = nil
                }
            }
            // Existing completed files recover a crash between importing audio
            // and saving a complete job. No second download is necessary.
            await reconcileCompletedAssets()
            await publishCompletedAssets()
            try? await store.removeUnretained(keeping: storageAssetIDs)
            for job in catalog.jobs {
                guard let token = job.token, let receivedBytes = received[token],
                      !receiptTokens.contains(token) else { continue }
                guard current(job), [.resolving, .downloading, .waitingNetwork, .verifying].contains(job.status),
                      let descriptor = job.descriptor else {
                    transport.cancel(token: token)
                    continue
                }
                do {
                    try await store.reserveDownload(token: token, bytes: max(0, descriptor.byteCount - receivedBytes))
                    guard current(job), let i = index(job.id) else {
                        transport.cancel(token: token)
                        await store.releaseDownloadReservation(token: token)
                        continue
                    }
                    catalog.jobs[i].receivedBytes = receivedBytes
                    catalog.jobs[i].expectedBytes = descriptor.byteCount
                } catch {
                    transport.cancel(token: token)
                    await fail(job: job, error: error)
                }
            }
            for receipt in receipts { await handle(.finished(receipt)) }
            try await persist()
            isReady = true
            errorMessage = nil
            publish()
            await refreshLibrary()
            setNetwork(network)
        } catch {
            errorMessage = String(localized: "无法读取下载记录，请重试")
        }
    }

    /// Earlier builds kept downloads per music account. Moves their files,
    /// display data and job records to the device's partition, once.
    private func adoptAccountDownloads() async {
        try? await metadata.adoptScopes(into: scope)
        guard (try? await store.metadataTrackIDs().keys.contains { $0 != scope }) == true
                || catalog.jobs.contains(where: { $0.descriptor.map { $0.identity.accountScope != scope } ?? false }) else { return }
        let moved = (try? await store.adoptScope(scope)) ?? [:]
        for i in catalog.jobs.indices {
            guard let old = catalog.jobs[i].descriptor, old.identity.accountScope != scope else { continue }
            let id = old.identity
            catalog.jobs[i].descriptor = OfflineAudioDescriptor(
                identity: .init(accountScope: scope, trackID: id.trackID, source: id.source, quality: id.quality,
                                format: id.format, contentMD5: id.contentMD5),
                byteCount: old.byteCount, duration: old.duration)
            if let assetID = catalog.jobs[i].assetID {
                catalog.jobs[i].assetID = moved[assetID] ?? catalog.jobs[i].descriptor?.identity.id
            }
        }
        var seen = Set<String>()
        catalog.collections.removeAll { !seen.insert($0.id).inserted }
        try? await persist()
    }

    func enqueue(track: Track, quality: String, allowsMetered: Bool, pin: CustomSourcePin? = nil) async {
        await enqueue(tracks: [track], owner: "single:\(track.id)", name: nil, quality: quality, allowsMetered: allowsMetered,
                      pin: pin)
    }

    @discardableResult
    func enqueue(tracks: [Track], owner: String, name: String?, quality: String, allowsMetered: Bool,
                 pin: CustomSourcePin? = nil) async -> Bool {
        RunLog.info(.download, tracks.count == 1
                    ? "添加下载 \(PlaybackDiagnostics.name(tracks[0]))，音质 \(quality)\(allowsMetered ? "，允许蜂窝网络" : "")"
                    : "添加下载 \(tracks.count) 首（\(owner.split(separator: ":").first ?? "")），音质 \(quality)\(allowsMetered ? "，允许蜂窝网络" : "")")
        guard await requiresCustomSource() else {
            errorMessage = CustomSourceDownload.Failure.noSource.localizedDescription
            return false
        }
        await start()
        guard isReady, !tracks.isEmpty else { return false }
        if let name {
            catalog.collections.removeAll { $0.id == owner }
            catalog.collections.append(.init(id: owner, name: name, tracks: tracks, savedAt: Date()))
        }
        var existingIndexByTrack: [Int: Int] = [:]
        existingIndexByTrack.reserveCapacity(catalog.jobs.count)
        for (idx, job) in catalog.jobs.enumerated() where job.quality == quality {
            if existingIndexByTrack[job.track.id] == nil { existingIndexByTrack[job.track.id] = idx }
        }
        var seen: Set<Int> = []
        var resumableIDs: Set<UUID> = []
        for track in tracks where seen.insert(track.id).inserted {
            if let i = existingIndexByTrack[track.id] {
                catalog.jobs[i].owners.insert(owner)
                if let pin, catalog.jobs[i].pin != pin, catalog.jobs[i].status != .complete {
                    // Another source was picked: the old address and its bytes no longer apply.
                    catalog.jobs[i].pin = pin
                    if catalog.jobs[i].status.canResume {
                        catalog.jobs[i].resetTransferState()
                        try? await persistence.saveResumeData(nil, jobID: catalog.jobs[i].id)
                    }
                }
                let job = catalog.jobs[i]
                // A new explicit request resumes a paused/waiting shared job.
                // Active requests can gain approval from another owner without
                // revoking the networks their existing owner already allowed.
                // A live transfer keeps its bytes: its request is only rebuilt
                // once the path turns metered (see setNetwork).
                if job.status.canResume {
                    resumableIDs.insert(job.id)
                } else if allowsMetered && !job.allowsMetered {
                    if job.status == .downloading { catalog.jobs[i].allowsMetered = true }
                    else { resumableIDs.insert(job.id) }
                }
            } else {
                var job = DownloadJob(track: track, quality: quality, owner: owner, allowsMetered: allowsMetered)
                job.pin = pin
                catalog.jobs.append(job)
            }
        }
        if name != nil {
            let obsolete = catalog.jobs.filter { $0.owners.contains(owner) && !seen.contains($0.track.id) }.map(\.id)
            for id in obsolete {
                guard let i = index(id) else { continue }
                catalog.jobs[i].owners.remove(owner)
                if catalog.jobs[i].owners.isEmpty { await cancel(id) }
            }
        }
        // Attach every owner before restarting shared jobs, so the scheduler
        // always sees the complete collection request.
        await resumeJobs(resumableIDs, allowsMetered: allowsMetered, restartingActive: true)
        publish()
        do { try await persist(); errorMessage = nil; schedule(); return true }
        catch { errorMessage = String(localized: "无法保存下载任务"); return false }
    }

    /// Tests inject their own resolver and need no imported source.
    private let checksCustomSource: Bool

    private func requiresCustomSource() async -> Bool {
        guard checksCustomSource else { return true }
        return await CustomAudioSource().isAvailable()
    }

    func pause(_ id: UUID) async {
        await pauseJobs([id])
    }

    func pauseAll() async { await pauseJobs(Set(pendingJobs.map(\.id))) }

    func pauseCollection(_ owner: String) async {
        await pauseJobs(Set(pendingJobs.filter { $0.owners.contains(owner) }.map(\.id)))
    }

    private func pauseJobs(_ ids: Set<UUID>) async {
        if !ids.isEmpty { RunLog.info(.download, "暂停下载 \(ids.count) 项") }
        var paused: [(job: DownloadJob, stamp: UUID)] = []
        for i in catalog.jobs.indices where ids.contains(catalog.jobs[i].id) {
            let job = catalog.jobs[i]
            guard [.queued, .resolving, .downloading, .waitingNetwork].contains(job.status) else { continue }
            let stamp = UUID()
            paused.append((job, stamp))
            cancelNetworkRetry(job.id)
            workers.removeValue(forKey: job.id)?.task.cancel()
            catalog.jobs[i].status = .paused
            catalog.jobs[i].attempt = stamp
        }
        guard !paused.isEmpty else { return }
        batchOperations += 1
        defer { batchOperations -= 1; schedule() }
        publish()
        try? await persist()
        for (job, stamp) in paused {
            guard let token = job.token else { continue }
            let data = await transport.pause(token: token)
            await store.releaseDownloadReservation(token: token)
            if let i = index(job.id), catalog.jobs[i].attempt == stamp, catalog.jobs[i].status == .paused {
                if let data { try? await persistence.saveResumeData(data, jobID: job.id) }
            }
        }
    }

    func resume(_ id: UUID, allowsMetered: Bool? = nil) async {
        await resumeJobs([id], allowsMetered: allowsMetered)
    }

    func resumeAll(failedOnly: Bool = false, allowsMetered: Bool? = nil) async {
        let jobs = pendingJobs.filter { !failedOnly || [.failed, .unavailable].contains($0.status) }
        await resumeJobs(Set(jobs.map(\.id)), allowsMetered: allowsMetered)
    }

    func resumeCollection(_ owner: String, allowsMetered: Bool? = nil) async {
        await resumeJobs(Set(pendingJobs.filter { $0.owners.contains(owner) }.map(\.id)), allowsMetered: allowsMetered)
    }

    private func resumeJobs(_ ids: Set<UUID>, allowsMetered: Bool? = nil, restartingActive: Bool = false) async {
        if !ids.isEmpty, !restartingActive { RunLog.info(.download, "继续下载 \(ids.count) 项") }
        var resumed: [DownloadJob] = []
        for i in catalog.jobs.indices where ids.contains(catalog.jobs[i].id) {
            let job = catalog.jobs[i]
            guard job.status.canResume || (restartingActive && [.queued, .resolving, .downloading].contains(job.status)) else { continue }
            // A job waiting for the network keeps its session task and its bytes;
            // changing its network policy in either direction must rebuild the
            // task, because the request and resume data carry the old limits.
            let policy = allowsMetered ?? job.allowsMetered
            if job.status == .waitingNetwork, job.attempt != nil, policy == job.liveTransferAllowsMetered {
                continue
            }
            resumed.append(job)
            cancelNetworkRetry(job.id)
            workers.removeValue(forKey: job.id)?.task.cancel()
            if job.status == .cancelled { catalog.jobs[i].resetTransferState() }
            catalog.jobs[i].attempt = nil
            catalog.jobs[i].status = .queued
            catalog.jobs[i].errorMessage = nil
            catalog.jobs[i].retries = 0
            if let allowsMetered { catalog.jobs[i].allowsMetered = allowsMetered }
            if catalog.jobs[i].owners.isEmpty { catalog.jobs[i].owners.insert("single:\(job.track.id)") }
            if let token = job.token { transport.cancel(token: token) }
        }
        guard !resumed.isEmpty else { return }
        batchOperations += 1
        defer { batchOperations -= 1; schedule() }
        publish()
        try? await persist()
        for job in resumed {
            if let token = job.token { await store.releaseDownloadReservation(token: token) }
            // Resume blobs contain the previous request's network restrictions.
            if (allowsMetered ?? job.allowsMetered) != job.liveTransferAllowsMetered {
                try? await persistence.saveResumeData(nil, jobID: job.id)
            }
        }
    }

    func cancel(_ id: UUID) async {
        await cancelJobs([id])
    }

    func cancelAll() async {
        await cancelJobs(Set(pendingJobs.map(\.id)))
    }

    func cancelCollection(_ owner: String) async {
        await cancelJobs(Set(pendingJobs.filter { $0.owners.contains(owner) }.map(\.id)), owner: owner)
    }

    @discardableResult
    private func cancelJobs(_ ids: Set<UUID>, owner: String? = nil, deletingTracks: Set<Int> = []) async -> Bool {
        if !deletingTracks.isEmpty {
            RunLog.info(.download, "删除已下载歌曲 \(deletingTracks.count) 首")
        } else if !ids.isEmpty {
            RunLog.info(.download, "取消下载 \(ids.count) 项")
        }
        var cancelled: [DownloadJob] = []
        var changed = false
        // Invalidate every selected attempt before yielding so completion and
        // retry callbacks cannot advance the queue while it is being cancelled.
        for i in catalog.jobs.indices where ids.contains(catalog.jobs[i].id) {
            let job = catalog.jobs[i]
            if let owner {
                guard catalog.jobs[i].owners.remove(owner) != nil else { continue }
                changed = true
                if !catalog.jobs[i].owners.isEmpty { continue }
            }
            changed = true
            cancelled.append(job)
            cancelNetworkRetry(job.id)
            workers.removeValue(forKey: job.id)?.task.cancel()
            displayWorkers.removeValue(forKey: job.id)?.task.cancel()
            catalog.jobs[i].resetTransferState()
            catalog.jobs[i].status = .cancelled
            catalog.jobs[i].owners = []
            if let token = job.token { transport.cancel(token: token) }
        }
        guard changed || !deletingTracks.isEmpty else { return true }
        batchOperations += 1
        defer { batchOperations -= 1; schedule() }
        let cancelledIDs = Set(cancelled.map(\.id))
        catalog.jobs.removeAll { cancelledIDs.contains($0.id) }
        progress.values = progress.values.filter { !cancelledIDs.contains($0.key) }
        if !deletingTracks.isEmpty { offlineTracks.removeAll { deletingTracks.contains($0.id) } }
        publish()
        try? await persist()
        for job in cancelled {
            if let token = job.token { await store.releaseDownloadReservation(token: token) }
            if deletingTracks.isEmpty {
                if let assetID = job.assetID { try? await store.removeRetention(id: assetID, owner: job.retentionOwner) }
                if job.status != .complete, let descriptor = job.descriptor { try? await store.remove(id: descriptor.identity.id) }
            }
            try? await persistence.saveResumeData(nil, jobID: job.id)
        }
        var succeeded = true
        if !deletingTracks.isEmpty {
            do { try await store.removeDownloads(trackIDs: deletingTracks, accountScope: scope) }
            catch { succeeded = false }
        }
        if !cancelled.isEmpty || !deletingTracks.isEmpty { await refreshLibrary() }
        await pruneCollections()
        return succeeded
    }

    /// A saved collection must not outlive its content: once none of its songs
    /// has a job of its own or audio on disk, its page would only ever be empty.
    private func pruneCollections() async {
        let owners = Set(catalog.jobs.flatMap(\.owners))
        let stale = Set(catalog.collections.filter {
            !owners.contains($0.id) && !$0.tracks.contains { downloadedTrackIDs.contains($0.id) }
        }.map(\.id))
        guard !stale.isEmpty else { return }
        catalog.collections.removeAll { stale.contains($0.id) }
        publish()
        try? await persist()
    }

    func removeDownloads(trackID: Int) async {
        await cancelJobs(Set(jobs.filter { $0.track.id == trackID && !$0.owners.isEmpty }.map(\.id)))
    }

    func deleteLocalAudio(trackID: Int) async {
        await deleteLocalAudio(trackIDs: [trackID])
    }

    @discardableResult
    func deleteLocalAudio(trackIDs: Set<Int>) async -> Bool {
        guard !trackIDs.isEmpty else { return true }
        let ids = Set(jobs.filter { trackIDs.contains($0.track.id) && !$0.owners.isEmpty }.map(\.id))
        return await cancelJobs(ids, deletingTracks: trackIDs)
    }

    func setNetwork(_ value: DownloadNetworkState) {
        network = value
        let metered = value.connected && (value.expensive || value.constrained)
        // Offline says nothing about which slider applies; keep the last one.
        if value.connected { SettingsManager.shared.updateNetwork(metered: metered) }
        // Transfers approved for cellular after their Wi-Fi-only request started
        // would stall here; rebuild them with the approved policy.
        let widened = Set(catalog.jobs.filter {
            metered && !$0.owners.isEmpty && $0.attempt != nil
                && [.downloading, .waitingNetwork].contains($0.status) && $0.allowsMetered && !$0.liveTransferAllowsMetered
        }.map(\.id))
        if !widened.isEmpty { Task { await resumeJobs(widened, restartingActive: true) } }
        for i in catalog.jobs.indices where !catalog.jobs[i].owners.isEmpty {
            if !value.permits(catalog.jobs[i]) { cancelNetworkRetry(catalog.jobs[i].id) }
            if !value.permits(catalog.jobs[i]), catalog.jobs[i].status == .resolving {
                workers.removeValue(forKey: catalog.jobs[i].id)?.task.cancel()
                catalog.jobs[i].attempt = nil
                catalog.jobs[i].status = .waitingNetwork
            }
            if !value.permits(catalog.jobs[i]), [.queued, .downloading].contains(catalog.jobs[i].status) {
                catalog.jobs[i].status = .waitingNetwork
            } else if value.permits(catalog.jobs[i]), catalog.jobs[i].status == .waitingNetwork,
                      networkRetryTasks[catalog.jobs[i].id] == nil {
                catalog.jobs[i].status = catalog.jobs[i].attempt == nil ? .queued : .downloading
            }
        }
        publish()
        if value.isKnown, !value.connected { Task { await refreshCachedTracks() } }
        if isReady { Task { try? await persist() } }
        if isReady {
            for job in catalog.jobs where job.status == .complete && job.metadataPending { fetchMetadata(job) }
        }
        schedule()
    }

    func shutdown() {
        isReady = false
        networkRetryTasks.values.forEach { $0.cancel() }
        networkRetryTasks.removeAll()
        eventTask?.cancel()
        workers.values.forEach { $0.task.cancel() }
        displayWorkers.values.forEach { $0.task.cancel() }
        monitor?.cancel()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    func preparationExpired(jobID: UUID, attempt: UUID) {
        guard let i = index(jobID), [.resolving, .downloading].contains(catalog.jobs[i].status),
              catalog.jobs[i].attempt == attempt, workers[jobID]?.attempt == attempt else { return }
        preparationSuspended = true
        let token = catalog.jobs[i].token
        workers.removeValue(forKey: jobID)?.task.cancel()
        catalog.jobs[i].attempt = nil
        catalog.jobs[i].status = network.permits(catalog.jobs[i]) ? .queued : .waitingNetwork
        publish()
        Task {
            if let token { await store.releaseDownloadReservation(token: token) }
            try? await persist()
        }
    }

    func resumeAfterForeground() {
        preparationSuspended = false
        if !isReady { Task { await start() }; return }
        setNetwork(network)
    }

    private func schedule() {
        guard isReady, batchOperations == 0, !preparationSuspended else { return }
        var running = catalog.jobs.filter { ($0.status.isWorking || ($0.status == .waitingNetwork && $0.attempt != nil && network.permits($0))) }.count
        let limit = network.expensive ? 1 : 2
        var changed = false
        for i in catalog.jobs.indices where running < limit {
            let job = catalog.jobs[i]
            guard !job.owners.isEmpty,
                  job.status == .queued else { continue }
            // Cached audio can be promoted even without a connection.
            catalog.jobs[i].status = .resolving
            let attempt = UUID()
            catalog.jobs[i].attempt = attempt
            let scheduled = catalog.jobs[i]
            running += 1
            changed = true
            workers[job.id] = (attempt, Task { await self.prepare(scheduled) })
        }
        if changed { publish() }
    }

    private func prepare(_ job: DownloadJob) async {
        defer {
            if workers[job.id]?.attempt == job.attempt { workers[job.id] = nil; schedule() }
        }
        guard let token = job.token else { return }
        #if os(iOS)
        let activity = DownloadPreparationActivity { [weak self] in
            if let attempt = job.attempt { self?.preparationExpired(jobID: job.id, attempt: attempt) }
        }
        defer { activity.end() }
        #endif
        guard current(job) else { return }
        do {
            try await persist()
            try await metadata.save(track: job.track, scope: scope)
            if let local = try await store.reusableDescriptor(accountScope: scope, trackID: job.track.id, quality: job.quality,
                                                              retainingFor: job.retentionOwner) {
                guard current(job) else {
                    try? await store.removeRetention(id: local.identity.id, owner: job.retentionOwner)
                    return
                }
                await complete(job: job, descriptor: local)
                return
            }
            guard current(job), let i = index(job.id) else { return }
            guard network.permits(catalog.jobs[i]) else {
                catalog.jobs[i].status = .waitingNetwork
                catalog.jobs[i].attempt = nil
                publish()
                try await persist()
                return
            }
            let resource: OfflineAudioResource
            if let pin = job.pin, checksCustomSource {
                resource = try await CustomSourceDownload.resource(track: job.track, pin: pin, accountScope: scope)
            } else {
                resource = try await resolver(job.track, job.quality, scope)
            }
            guard current(job), let i = index(job.id) else { return }
            guard network.permits(catalog.jobs[i]) else {
                catalog.jobs[i].status = .waitingNetwork
                catalog.jobs[i].attempt = nil
                publish()
                try await persist()
                return
            }
            if let local = try await store.reusableDescriptor(accountScope: scope, trackID: job.track.id,
                                                               quality: job.quality, retainingFor: job.retentionOwner) {
                guard current(job) else {
                    try? await store.removeRetention(id: local.identity.id, owner: job.retentionOwner)
                    return
                }
                await complete(job: job, descriptor: local)
                return
            }
            guard current(job) else { return }
            var resumeData = await persistence.resumeData(jobID: job.id)
            guard current(job), let i = index(job.id) else { return }
            let received = catalog.jobs[i].receivedBytes
            // Resume data embeds the old URL. A CDN switch starts over, so
            // discard it before reserving disk space for the full transfer.
            if resumeData != nil, catalog.jobs[i].descriptor != resource.descriptor
                || received < 0 || received > resource.descriptor.byteCount
                || NeteaseCDNHost.preferred(for: resource.url) != resource.url {
                resumeData = nil
                try await persistence.saveResumeData(nil, jobID: job.id)
            }
            guard current(job), let i = index(job.id) else { return }
            if resumeData == nil {
                catalog.jobs[i].receivedBytes = 0
                progress.values[job.id] = nil
            }
            // Valid resume bytes already occupy disk space; reserve only what
            // is still missing, alongside the other active transfers.
            let remainingBytes = resource.descriptor.byteCount - catalog.jobs[i].receivedBytes
            try await store.reserveDownload(token: token, bytes: remainingBytes)
            guard current(job), let i = index(job.id) else { await store.releaseDownloadReservation(token: token); return }
            catalog.jobs[i].descriptor = resource.descriptor
            catalog.jobs[i].expectedBytes = resource.descriptor.byteCount
            catalog.jobs[i].status = .downloading
            catalog.jobs[i].transferAllowsMetered = catalog.jobs[i].allowsMetered
            publish()
            try await persist()
            guard current(job), let i = index(job.id) else { await store.releaseDownloadReservation(token: token); return }
            transport.start(resource: resource, token: token, allowsMetered: catalog.jobs[i].liveTransferAllowsMetered, resumeData: resumeData)
            fetchMetadata(job)
        } catch {
            await fail(job: job, error: error)
        }
    }

    private func handle(_ event: DownloadTransportEvent) async {
        switch event {
        case let .progress(token, received, expected):
            guard let i = index(token: token) else { return }
            progress.values[catalog.jobs[i].id] = .init(received: received, expected: expected)
            catalog.jobs[i].receivedBytes = received
            if catalog.jobs[i].status == .waitingNetwork, network.permits(catalog.jobs[i]) {
                catalog.jobs[i].status = .downloading; publish()
            }
            // Only this track's ring, so a transfer cannot redraw the whole list.
            trackStates[catalog.jobs[i].track.id]?.state?.progress.apply(progress.fraction(for: catalog.jobs[i]))
            let total = max(expected, catalog.jobs[i].descriptor?.byteCount ?? catalog.jobs[i].expectedBytes)
            await store.updateDownloadReservation(token: token, remainingBytes: max(0, total - received))
        case let .waiting(token):
            guard let i = index(token: token), [.downloading, .waitingNetwork].contains(catalog.jobs[i].status) else { return }
            catalog.jobs[i].status = .waitingNetwork
            publish()
            try? await persist()
        case let .finished(receipt):
            guard let i = index(token: receipt.token),
                  !catalog.jobs[i].owners.isEmpty, let descriptor = catalog.jobs[i].descriptor else {
                transport.acknowledge(receipt)
                return
            }
            let job = catalog.jobs[i]
            if job.status == .complete { transport.acknowledge(receipt); return }
            // Custom sources label audio inconsistently; the full decode decides.
            let acceptsType = descriptor.identity.source == CustomSourceDownload.source
                || descriptor.identity.format.accepts(mimeType: receipt.mimeType)
            guard [200, 206].contains(receipt.statusCode), acceptsType else {
                transport.acknowledge(receipt)
                if [401, 403, 404, 416].contains(receipt.statusCode), job.retries < 1 {
                    try? await persistence.saveResumeData(nil, jobID: job.id)
                    guard current(job), let i = index(job.id) else { return }
                    catalog.jobs[i].retries += 1
                    catalog.jobs[i].attempt = nil
                    catalog.jobs[i].status = .queued
                    await store.releaseDownloadReservation(token: receipt.token)
                    publish(); try? await persist(); schedule()
                } else {
                    await fail(job: job, error: RejectedResponse(statusCode: receipt.statusCode, mimeType: receipt.mimeType))
                }
                return
            }
            catalog.jobs[i].status = .verifying
            catalog.jobs[i].receivedBytes = descriptor.byteCount
            catalog.jobs[i].expectedBytes = descriptor.byteCount
            progress.values[job.id] = .init(received: descriptor.byteCount, expected: descriptor.byteCount)
            publish()
            try? await persist()
            guard current(job) else { transport.acknowledge(receipt); return }
            do {
                try await store.importDownload(at: transport.inbox.appendingPathComponent(receipt.fileName), descriptor: descriptor,
                                               name: Self.fileName(for: job.track))
                if current(job) { await complete(job: job, descriptor: descriptor) }
                else { try? await store.remove(id: descriptor.identity.id) }
            } catch { await fail(job: job, error: error) }
            transport.acknowledge(receipt)
            await store.releaseDownloadReservation(token: receipt.token)
        case let .failed(token, domain, code, resumeData):
            guard let i = index(token: token), ![.complete, .paused, .cancelled].contains(catalog.jobs[i].status) else { return }
            let job = catalog.jobs[i]
            transport.cancel(token: token)
            await store.releaseDownloadReservation(token: token)
            guard current(job) else { return }
            if let resumeData { try? await persistence.saveResumeData(resumeData, jobID: job.id) }
            guard current(job) else { return }
            if ConnectivityFailure.matches(NSError(domain: domain, code: code)) {
                await fail(job: job, error: NSError(domain: domain, code: code))
            } else {
                let hadResumeData = await persistence.resumeData(jobID: job.id) != nil
                guard current(job) else { return }
                if hadResumeData, job.retries < 1 {
                    try? await persistence.saveResumeData(nil, jobID: job.id)
                    guard current(job), let i = index(job.id) else { return }
                    catalog.jobs[i].retries += 1
                    catalog.jobs[i].attempt = nil
                    catalog.jobs[i].status = .queued
                    publish(); try? await persist(); schedule()
                } else { await fail(job: job, error: NSError(domain: domain, code: code)) }
            }
        case .backgroundEventsFinished:
            // Register the next small batch with the system before handing
            // execution back to iOS; metadata work does not delay this handoff.
            let preparing = Array(workers.values)
            for worker in preparing { await worker.task.value }
            try? await persist()
            backgroundEventsDelivered = true
            finishBackgroundEventsIfPossible()
        }
    }

    private func complete(job: DownloadJob, descriptor: OfflineAudioDescriptor) async {
        guard current(job) else { return }
        do {
            try await store.retain(id: descriptor.identity.id, owner: job.retentionOwner)
            guard current(job), let i = index(job.id) else {
                try? await store.removeRetention(id: descriptor.identity.id, owner: job.retentionOwner)
                return
            }
            catalog.jobs[i].assetID = descriptor.identity.id
            catalog.jobs[i].descriptor = descriptor
            catalog.jobs[i].receivedBytes = descriptor.byteCount
            catalog.jobs[i].expectedBytes = descriptor.byteCount
            catalog.jobs[i].status = .complete
            RunLog.info(.download, "下载完成 \(PlaybackDiagnostics.name(job.track))，\(ByteCountFormatter.string(fromByteCount: descriptor.byteCount, countStyle: .file))")
            cancelNetworkRetry(job.id)
            catalog.jobs[i].errorMessage = nil
            publish()
            try await persist()
            guard current(job), let i = index(job.id) else { return }
            // Move only the overlapping collection/single-song intentions to
            // the new version after it is complete. Other collections keep
            // their existing download, and failed upgrades leave it intact.
            let oldIDs = catalog.jobs.filter {
                $0.id != job.id && $0.track.id == job.track.id
                    && !$0.owners.isDisjoint(with: catalog.jobs[i].owners)
            }.map(\.id)
            for oldID in oldIDs {
                guard current(job), let oldIndex = index(oldID), let newIndex = index(job.id) else { break }
                catalog.jobs[oldIndex].owners.subtract(catalog.jobs[newIndex].owners)
                if catalog.jobs[oldIndex].owners.isEmpty { await cancel(oldID) }
            }
            guard current(job) else { return }
            try await persist()
            try? await persistence.saveResumeData(nil, jobID: job.id)
            if let token = job.token { await store.releaseDownloadReservation(token: token) }
            await mergeLibraryEntry(trackID: job.track.id)
            guard current(job), let i = index(job.id) else { return }
            fetchMetadata(catalog.jobs[i])
            if workers[job.id]?.attempt == job.attempt { workers[job.id] = nil }
            schedule()
        } catch { await fail(job: job, error: error) }
    }

    private func fail(job: DownloadJob, error: Error) async {
        guard current(job) else { return }
        if let token = job.token { await store.releaseDownloadReservation(token: token) }
        guard current(job), let i = index(job.id) else { return }
        let delays: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]
        let retries = networkRetries[job.id, default: 0]
        let waitsForNetwork = ConnectivityFailure.matches(error)
            && (!network.permits(catalog.jobs[i]) || retries < delays.count)
        catalog.jobs[i].status = waitsForNetwork ? .waitingNetwork : ((error as? OfflineAudioError) == .unavailable ? .unavailable : .failed)
        catalog.jobs[i].errorMessage = waitsForNetwork ? nil : Self.message(for: error)
        if waitsForNetwork {
            RunLog.warning(.download, "下载 \(job.track.id) 等待网络（第 \(retries + 1) 次）：\(Self.message(for: error))")
        } else {
            RunLog.error(.download, "下载失败 \(PlaybackDiagnostics.name(job.track))：\(Self.message(for: error))")
        }
        catalog.jobs[i].attempt = nil
        if workers[job.id]?.attempt == job.attempt { workers[job.id] = nil }
        if waitsForNetwork, network.permits(catalog.jobs[i]) {
            networkRetries[job.id] = retries + 1
            networkRetryTasks[job.id] = Task { [weak self, retrySleep] in
                do { try await retrySleep(delays[retries]) } catch { return }
                guard let self, !Task.isCancelled, self.isReady,
                      let i = self.index(job.id),
                      !self.catalog.jobs[i].owners.isEmpty,
                      self.catalog.jobs[i].status == .waitingNetwork, self.catalog.jobs[i].attempt == nil else { return }
                self.networkRetryTasks[job.id] = nil
                guard self.network.permits(self.catalog.jobs[i]) else { return }
                self.catalog.jobs[i].status = .queued
                self.publish()
                try? await self.persist()
                self.schedule()
            }
        }
        publish()
        try? await persist()
        schedule()
    }

    private func cancelNetworkRetry(_ id: UUID) {
        networkRetryTasks.removeValue(forKey: id)?.cancel()
        networkRetries[id] = nil
    }

    /// The source answered the transfer with something other than audio.
    struct RejectedResponse: Error, Equatable {
        let statusCode: Int
        let mimeType: String?
    }

    /// Failures that do not explain themselves carry the underlying code, so
    /// a failure seen on a device can be traced without its logs.
    static func message(for error: Error) -> String {
        if let offline = error as? OfflineAudioError {
            switch offline {
            case .unavailable: return String(localized: "此歌曲或所选音质暂不可下载")
            case .insufficientSpace: return String(localized: "存储空间不足，请释放空间后重试")
            case .busy: return String(localized: "歌曲正在使用中，请稍后重试")
            case .checksumMismatch, .invalidAudio, .incomplete, .invalidResponse, .changedResource:
                return withCode(String(localized: "音频校验失败，请重试"), errorCode(error))
            default: return withCode(String(localized: "无法保存音频，请重试"), errorCode(error))
            }
        }
        if let rejected = error as? RejectedResponse {
            if let reason = httpReason(rejected.statusCode) {
                return withCode(String(localized: "音源拒绝了下载请求：\(reason)"), errorCode(rejected))
            }
            return withCode(String(localized: "音源拒绝了下载请求，请重试"), errorCode(rejected))
        }
        if let failure = error as? CustomSourceDownload.Failure { return failure.localizedDescription }
        if let miss = error as? AudioSourceMiss { return miss.localizedDescription }
        if error is CustomAudioSource.Failure || error is AudioSourceResolver.TimeoutError {
            return String(localized: "自定义音源未能提供此歌曲：\(error.localizedDescription)")
        }
        let code = (error as NSError).code
        if code == NSURLErrorCannotFindHost || code == NSURLErrorDNSLookupFailed {
            return withCode(String(localized: "无法解析音源地址，请检查网络后重试"), errorCode(error))
        }
        if let reason = urlReason(error as NSError) {
            return withCode(String(localized: "下载失败：\(reason)"), errorCode(error))
        }
        return withCode(String(localized: "下载失败，请检查网络或自定义音源后重试"), errorCode(error))
    }

    /// What a URL loading failure means to the user; the code still follows it.
    static func urlReason(_ error: NSError) -> String? {
        guard error.domain == NSURLErrorDomain else { return nil }
        switch error.code {
        case NSURLErrorTimedOut: return String(localized: "连接音源超时，请稍后重试")
        case NSURLErrorCannotConnectToHost: return String(localized: "无法连接音源服务器，请稍后重试")
        case NSURLErrorNetworkConnectionLost: return String(localized: "网络连接中断，请重试")
        case NSURLErrorNotConnectedToInternet: return String(localized: "设备未联网，请连接网络后重试")
        case NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed:
            return String(localized: "当前网络不允许下载，请检查蜂窝数据设置")
        case NSURLErrorBadURL, NSURLErrorUnsupportedURL:
            return String(localized: "音源返回的地址无效，请更换音源")
        case NSURLErrorBadServerResponse, NSURLErrorZeroByteResource, NSURLErrorCannotDecodeRawData,
             NSURLErrorCannotDecodeContentData, NSURLErrorCannotParseResponse:
            return String(localized: "音源返回了无效数据，请重试或更换音源")
        case NSURLErrorResourceUnavailable, NSURLErrorFileDoesNotExist:
            return String(localized: "音源文件已失效，请重试或更换音源")
        case NSURLErrorHTTPTooManyRedirects, NSURLErrorRedirectToNonExistentLocation:
            return String(localized: "音源地址跳转异常，请更换音源")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired, NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return String(localized: "与音源的安全连接失败，请检查网络或更换音源")
        case NSURLErrorBackgroundSessionRequiresSharedContainer, NSURLErrorBackgroundSessionInUseByAnotherProcess,
             NSURLErrorBackgroundSessionWasDisconnected:
            return String(localized: "系统后台下载服务不可用，请保持应用在前台后重试")
        case NSURLErrorCannotCreateFile, NSURLErrorCannotOpenFile, NSURLErrorCannotCloseFile,
             NSURLErrorCannotWriteToFile, NSURLErrorCannotRemoveFile, NSURLErrorCannotMoveFile:
            return String(localized: "系统无法保存下载文件，请检查存储空间后重试")
        case NSURLErrorDownloadDecodingFailedMidStream, NSURLErrorDownloadDecodingFailedToComplete:
            return String(localized: "下载的数据无法解码，请重试")
        case NSURLErrorDataLengthExceedsMaximum: return String(localized: "音频文件过大，无法下载")
        case NSURLErrorCallIsActive: return String(localized: "通话中无法下载，请稍后重试")
        default: return nil
        }
    }

    static func httpReason(_ status: Int) -> String? {
        switch status {
        case 401, 403: return String(localized: "无权访问，链接可能已过期，请重试")
        case 404, 410: return String(localized: "音源文件不存在，请更换音源")
        case 429: return String(localized: "请求过于频繁，请稍后重试")
        case 500..<600: return String(localized: "音源服务器出错，请稍后重试")
        case 200..<300: return String(localized: "返回的不是音频，请更换音源")
        default: return nil
        }
    }

    private static func withCode(_ message: String, _ code: String) -> String {
        String(localized: "\(message)（错误：\(code)）")
    }

    /// A short, language-neutral code: the case of Coda's own errors, or the
    /// domain and code of a system error with the one beneath it.
    static func errorCode(_ error: Error) -> String {
        switch error {
        case let offline as OfflineAudioError:
            if case .database = offline { return "database" }
            return String(describing: offline)
        case let rejected as RejectedResponse:
            let type = rejected.mimeType.map { " \($0)" } ?? ""
            return "HTTP \(rejected.statusCode)\(type)"
        case is CancellationError:
            return "cancelled"
        default:
            var parts: [String] = []
            var value: NSError? = error as NSError
            while let current = value, parts.count < 3 {
                parts.append("\(shortDomain(current.domain)) \(current.code)")
                value = current.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            return parts.joined(separator: " / ")
        }
    }

    private static func shortDomain(_ domain: String) -> String {
        switch domain {
        case NSURLErrorDomain: return "URL"
        case NSCocoaErrorDomain: return "Cocoa"
        case NSPOSIXErrorDomain: return "POSIX"
        case NSOSStatusErrorDomain: return "OSStatus"
        default: return domain
        }
    }

    /// `歌手 - 歌名`, the song's name in the Files app.
    static func fileName(for track: Track) -> String {
        let artists = track.artists.map(\.name).filter { !$0.isEmpty }.joined(separator: ", ")
        return artists.isEmpty ? track.name : "\(artists) - \(track.name)"
    }

    /// Songs downloaded by earlier builds move into the folder the Files app
    /// shows, once; the folder is made even before the first download so
    /// Coda appears there.
    private func publishCompletedAssets() async {
        guard let folder = store.publicDirectory else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var moved = 0
        for job in catalog.jobs where job.status == .complete {
            guard let assetID = job.assetID else { continue }
            do {
                if try await store.record(id: assetID)?.fileName == nil {
                    try await store.publish(id: assetID, name: Self.fileName(for: job.track))
                    if try await store.record(id: assetID)?.fileName != nil { moved += 1 }
                }
            } catch {
                RunLog.warning(.download, "无法将 \(PlaybackDiagnostics.name(job.track)) 移到“文件”中的下载文件夹：\(Self.errorCode(error))")
            }
        }
        if moved > 0 { RunLog.info(.download, "已将 \(moved) 首已下载歌曲移到“文件”中的下载文件夹") }
    }

    private func fetchMetadata(_ job: DownloadJob) {
        guard !job.owners.isEmpty, network.permits(job), displayWorkers[job.id] == nil else { return }
        let workerID = UUID()
        displayWorkers[job.id] = (workerID, Task {
            defer { if displayWorkers[job.id]?.id == workerID { displayWorkers[job.id] = nil } }
            guard !Task.isCancelled else { return }
            await metadataFetcher(job.track, scope)
            guard !Task.isCancelled, displayWorkers[job.id]?.id == workerID else { return }
            let available = await metadata.hasDisplayData(track: job.track, scope: scope)
            guard !Task.isCancelled, displayWorkers[job.id]?.id == workerID else { return }
            if let i = index(job.id) {
                catalog.jobs[i].metadataPending = !available
                publish(); try? await persist()
            }
            // The file is finished and its cover + lyrics are now on
            // disk: embed them so other players see them too. Only
            // finished jobs are tagged; a job still downloading here
            // (from prepare) is left alone. A tagging failure never
            // fails the download.
            if available, let i = index(job.id), catalog.jobs[i].status == .complete {
                await tagDownload(catalog.jobs[i])
            }
        })
    }

    /// Writes Coda's own tags into a finished download (title, artist,
    /// album, cover art, lyrics). Returns what happened; every failure
    /// is only logged, and the song keeps playing untagged.
    @discardableResult
    private func tagDownload(_ job: DownloadJob) async -> DownloadTagWriter.Outcome {
        guard let assetID = job.assetID ?? job.descriptor?.identity.id else { return .skipped(reason: "没有下载记录 ID") }
        let outcome = await DownloadTagWriter.tag(track: job.track, assetID: assetID, store: store, metadata: metadata, scope: scope)
        switch outcome {
        case .tagged(let format):
            RunLog.info(.download, "已给 \(PlaybackDiagnostics.name(job.track)) 写入标签（\(format)），其他播放器也能看到封面和歌词")
        case .skipped(let reason):
            RunLog.info(.download, "跳过写标签 \(PlaybackDiagnostics.name(job.track))：\(reason)")
        case .failed(let error):
            RunLog.error(.download, "写标签失败 \(PlaybackDiagnostics.name(job.track))：\(RunLog.describe(error))")
        }
        return outcome
    }

    /// Rewrites tags into every finished download, one song at a time.
    /// Used by the "为已下载歌曲补写标签" button for songs that were
    /// downloaded before tagging existed. Display data still missing
    /// is fetched first; already-kept data is not fetched again.
    func retagDownloads() async -> (tagged: Int, skipped: Int, failed: Int) {
        var tagged = 0, skipped = 0, failed = 0
        for job in catalog.jobs where job.status == .complete && !job.owners.isEmpty {
            await metadataFetcher(job.track, scope)
            switch await tagDownload(job) {
            case .tagged: tagged += 1
            case .skipped: skipped += 1
            case .failed: failed += 1
            }
        }
        RunLog.info(.download, "补写标签完成：已写 \(tagged) 首，跳过 \(skipped) 首，失败 \(failed) 首")
        return (tagged, skipped, failed)
    }

    private func reconcileCompletedAssets() async {
        let available = (try? await store.availableRecords(accountScope: scope)) ?? []
        let ids = Set(available.map(\.id))
        for job in catalog.jobs where !job.owners.isEmpty {
            guard let i = index(job.id), !catalog.jobs[i].owners.isEmpty,
                  let assetID = catalog.jobs[i].assetID ?? catalog.jobs[i].descriptor?.identity.id else { continue }
            if ids.contains(assetID) {
                catalog.jobs[i].assetID = assetID
                catalog.jobs[i].status = .complete
                try? await store.retain(id: assetID, owner: job.retentionOwner)
                if index(job.id) == nil { try? await store.removeRetention(id: assetID, owner: job.retentionOwner) }
            } else if catalog.jobs[i].status == .complete {
                catalog.jobs[i].status = .failed
                catalog.jobs[i].errorMessage = String(localized: "本地文件缺失，请重新下载")
            }
        }
    }

    func refreshLibrary() async {
        let requestID = UUID()
        libraryScanID = requestID
        libraryMergedTrackIDs = []
        let completedAtStart = Dictionary(uniqueKeysWithValues: catalog.jobs.filter {
            $0.status == .complete
        }.map { ($0.id, (assetID: $0.assetID, attempt: $0.attempt)) })
        let available: [OfflineAudioRecord]
        do { available = try await store.availableRecords(accountScope: scope) }
        catch { return }
        var result: [OfflineLibraryTrack] = []
        for (trackID, assets) in Dictionary(grouping: available, by: { $0.descriptor.identity.trackID }) {
            guard libraryScanID == requestID, !Task.isCancelled else { return }
            if let track = await metadataReader(trackID, scope)
                ?? catalog.jobs.first(where: { $0.track.id == trackID })?.track {
                result.append(.init(track: track, assets: assets))
            }
        }
        guard libraryScanID == requestID, !Task.isCancelled else { return }
        let merged = libraryMergedTrackIDs
        offlineTracks = (result.filter { !merged.contains($0.id) } + offlineTracks.filter { merged.contains($0.id) })
            .sorted(by: Self.precedes)
        let availableIDs = Set(available.map(\.id))
        var changed = false
        for i in catalog.jobs.indices where catalog.jobs[i].status == .complete {
            let job = catalog.jobs[i]
            // A scan can only invalidate the completed attempt it started with.
            // Downloads completed or retried during metadata reads are newer.
            if let id = job.assetID, let scanned = completedAtStart[job.id],
               scanned.assetID == id, scanned.attempt == job.attempt, !availableIDs.contains(id) {
                catalog.jobs[i].status = .failed
                catalog.jobs[i].attempt = nil
                catalog.jobs[i].errorMessage = String(localized: "本地文件缺失，请重新下载")
                changed = true
            }
            if catalog.jobs[i].metadataPending { fetchMetadata(catalog.jobs[i]) }
        }
        if changed { publish(); try? await persist() }
        // Downloads made before lyrics were kept with them look for them once.
        for job in catalog.jobs where job.status == .complete && !job.metadataPending && !job.owners.isEmpty {
            guard libraryScanID == requestID, !Task.isCancelled else { return }
            if !(await metadata.hasLyrics(trackID: job.track.id, scope: scope)) { fetchMetadata(job) }
        }
        await pruneCollections()
        await refreshCachedTracks()
        // Metadata outlives audio only for downloads on their way and for the
        // songs the cache holds.
        let pending = catalog.jobs.filter { !$0.owners.isEmpty && $0.status != .complete }.map(\.track.id)
        try? await metadata.pruneUnused(audio: store, protectedTracks: [scope: cachedTrackIDs.union(pending)])
    }

    func refreshCachedTracks() async {
        let ids = await cachedTracks()
        guard ids != cachedTrackIDs else { return }
        cachedTrackIDs = ids
        refreshTrackStates()
    }

    static func platformCachedTrackIDs() async -> Set<Int> {
        guard SettingsManager.shared.enableAudioCache else { return [] }
        return (try? await AudioCache.shared.cachedTrackIDs()) ?? []
    }

    nonisolated private static func precedes(_ lhs: OfflineLibraryTrack, _ rhs: OfflineLibraryTrack) -> Bool {
        lhs.track.name.localizedStandardCompare(rhs.track.name) == .orderedAscending
    }

    /// One finished song must not rescan the library: read that song's records
    /// and merge its entry where a full refresh would have sorted it. A scan
    /// running alongside keeps the merged entry, since its snapshot may predate
    /// this song's retention, and still publishes every other song. A scan that
    /// starts later makes the merge step aside; its own snapshot covers the song.
    private func mergeLibraryEntry(trackID: Int) async {
        let scanID = libraryScanID
        guard let records = try? await store.availableRecords(accountScope: scope, trackID: trackID) else { return }
        guard libraryScanID == scanID, !Task.isCancelled else { return }
        guard !records.isEmpty else {
            libraryMergedTrackIDs.insert(trackID)
            offlineTracks.removeAll { $0.id == trackID }
            return
        }
        let stored = await metadataReader(trackID, scope)
        guard libraryScanID == scanID, !Task.isCancelled else { return }
        guard let track = stored ?? catalog.jobs.first(where: { $0.track.id == trackID })?.track else { return }
        let entry = OfflineLibraryTrack(track: track, assets: records)
        var merged = offlineTracks.filter { $0.id != trackID }
        merged.insert(entry, at: merged.firstIndex { Self.precedes(entry, $0) } ?? merged.endIndex)
        libraryMergedTrackIDs.insert(trackID)
        offlineTracks = merged
    }

    func registerBackgroundCompletion(_ completion: @escaping () -> Void) {
        backgroundCompletion = completion
        finishBackgroundEventsIfPossible()
    }

    private func finishBackgroundEventsIfPossible() {
        guard backgroundEventsDelivered, let completion = backgroundCompletion else { return }
        backgroundCompletion = nil
        backgroundEventsDelivered = false
        completion()
    }

    private func observeForeground() {
        #if os(iOS)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeAfterForeground() }
        }
        #endif
    }

    private func monitorNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let value = DownloadNetworkState(connected: path.status == .satisfied, expensive: Self.isCellular(path),
                                             constrained: path.isConstrained)
            Task { @MainActor in self?.setNetwork(value) }
        }
        monitor.start(queue: DispatchQueue(label: "wow.caicai.coda.download-network"))
        self.monitor = monitor
    }

    /// Cellular or a personal hotspot. A VPN tunnel can hide both from
    /// `isExpensive`, so the physical interface it runs over decides too.
    nonisolated private static func isCellular(_ path: NWPath) -> Bool {
        if path.isExpensive || path.usesInterfaceType(.cellular) { return true }
        guard path.usesInterfaceType(.other) else { return false }
        let physical = path.availableInterfaces.first { $0.type != .other && $0.type != .loopback }
        return physical?.type == .cellular
    }

    private func current(_ job: DownloadJob) -> Bool {
        guard !Task.isCancelled, let i = index(job.id) else { return false }
        return catalog.jobs[i].attempt == job.attempt && !catalog.jobs[i].owners.isEmpty
    }
    private func index(_ id: UUID) -> Int? { catalog.jobs.firstIndex { $0.id == id } }
    private func index(token: String) -> Int? { catalog.jobs.firstIndex { $0.token == token } }
    private func publish() {
        jobs = catalog.jobs.sorted { $0.createdAt > $1.createdAt }
        jobsByTrackID = Dictionary(jobs.filter { !$0.owners.isEmpty }.map { ($0.track.id, $0) }, uniquingKeysWith: { first, _ in first })
        pendingJobsByTrackID = Dictionary(jobs.filter { !$0.owners.isEmpty && $0.status != .complete }.map { ($0.track.id, $0) }, uniquingKeysWith: { first, _ in first })
        rebuildDownloadIndex()
        collections = catalog.collections
    }
    private func rebuildDownloadIndex() {
        offlineTracksByID = Dictionary(offlineTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        downloadedTracks = offlineTracks.filter(\.isDownloaded)
        downloadedTrackIDs = Set(downloadedTracks.map(\.id))
        downloadedTrackIDs.formUnion(jobs.filter { $0.status == .complete && !$0.owners.isEmpty }.map { $0.track.id })
        refreshTrackStates()
    }

    /// The observable state a single track's rows watch. Created on demand and
    /// seeded right away, since the previous entry is gone once its rows are.
    func trackState(for trackID: Int) -> TrackDownloadState {
        if let existing = trackStates[trackID]?.state { return existing }
        let state = TrackDownloadState(trackID: trackID)
        trackStates[trackID] = WeakTrackState(state: state)
        refresh(state)
        return state
    }

    private func refreshTrackStates() {
        var dropped: [Int] = []
        for (trackID, box) in trackStates {
            if let state = box.state { refresh(state) } else { dropped.append(trackID) }
        }
        for trackID in dropped { trackStates.removeValue(forKey: trackID) }
    }

    private func refresh(_ state: TrackDownloadState) {
        let job = pendingJobsByTrackID[state.trackID]
        // A cached copy only stands in when the network is gone; online, the
        // song's own playability decides, as it does upstream.
        let cachedOffline = network.isKnown && !network.connected && cachedTrackIDs.contains(state.trackID)
        let isOffline = offlineTracksByID[state.trackID] != nil || cachedOffline
        state.apply(.init(jobID: job?.id, status: job?.status, isDownloaded: downloadedTrackIDs.contains(state.trackID),
                          isOffline: isOffline, needsNetwork: network.isKnown && !network.connected && !isOffline))
        state.progress.apply(job.flatMap { progress.fraction(for: $0) })
    }
    private func persist() async throws {
        catalog.revision += 1
        try await persistence.save(catalog)
    }
}

@MainActor
public enum OfflineDownloadEvents {
    public static func handleBackgroundSession(identifier: String, completion: @escaping () -> Void) {
        guard identifier == BackgroundDownloadTransport.identifier else { completion(); return }
        DownloadManager.shared.registerBackgroundCompletion(completion)
        Task { await DownloadManager.shared.start() }
    }
}

