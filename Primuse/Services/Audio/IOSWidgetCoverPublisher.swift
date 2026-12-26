#if os(iOS)
import Foundation
import PrimuseKit

struct IOSWidgetCoverJob: Sendable {
    let sequence: UInt64
    let song: Song
    let coverKey: String
    let fileName: String
    let pixelSize: Int
    let keepsWholeCover: Bool
    let appleMusicArtworkData: Data?
    let recentAlbumEntry: RecentAlbumEntry?
    let previousAlbumCoverContent: String?
}

struct IOSWidgetCoverResult: Sendable {
    let sequence: UInt64
    let songID: String
    let coverKey: String
    let coverName: String?
    let albumEntryID: String?
    let albumCoverContent: String?
    let recentAlbumsChanged: Bool
}

/// Serial, latest-wins off-main cover writer for iOS widgets.
///
/// Decodes cover data, renders spoken-word blurred fills on CPU (`WidgetBookCoverRenderer`),
/// writes `widget_cover.png` and `widget_album_*.jpg` atomically (temp file + POSIX `rename`),
/// and prunes stale `widget_album_*` files evicted from `RecentAlbumsStore`.
actor IOSWidgetCoverPublisher {
    static let shared = IOSWidgetCoverPublisher()

    private enum PendingWork {
        case clear
        case sync(IOSWidgetCoverJob, @MainActor @Sendable (IOSWidgetCoverResult) -> Void)
    }

    private var pending: PendingWork?
    private var latestSequence: UInt64 = 0
    private var workerTask: Task<Void, Never>?

    private let executeSync: @Sendable (IOSWidgetCoverJob) -> IOSWidgetCoverResult
    private let executeClear: @Sendable () -> Void

    init(
        executeSync: @escaping @Sendable (IOSWidgetCoverJob) -> IOSWidgetCoverResult = {
            IOSWidgetCoverPublisher.performSync($0)
        },
        executeClear: @escaping @Sendable () -> Void = {
            IOSWidgetCoverPublisher.performClear()
        }
    ) {
        self.executeSync = executeSync
        self.executeClear = executeClear
    }

    @MainActor private static var sequenceCounter: UInt64 = 0

    @MainActor
    static func nextSequence() -> UInt64 {
        sequenceCounter &+= 1
        return sequenceCounter
    }

    func enqueueClear(sequence: UInt64) {
        guard sequence >= latestSequence else { return }
        latestSequence = sequence
        pending = .clear
        startWorkerIfNeeded()
    }

    func enqueueSync(
        _ job: IOSWidgetCoverJob,
        onComplete: @escaping @MainActor @Sendable (IOSWidgetCoverResult) -> Void
    ) {
        guard job.sequence >= latestSequence else { return }
        latestSequence = job.sequence
        pending = .sync(job, onComplete)
        startWorkerIfNeeded()
    }

    func waitForIdle() async {
        await workerTask?.value
    }

    private func startWorkerIfNeeded() {
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while let work = pending {
            pending = nil
            switch work {
            case .clear:
                let clear = executeClear
                await Task.detached(priority: .utility) {
                    clear()
                }.value
            case .sync(let job, let onComplete):
                let run = executeSync
                let result = await Task.detached(priority: .utility) {
                    run(job)
                }.value
                if result.sequence >= latestSequence {
                    await onComplete(result)
                }
            }
        }
        workerTask = nil
    }

    nonisolated static func performClear(
        in containerURL: URL? = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        )
    ) {
        guard let containerURL else { return }
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: containerURL.appendingPathComponent("widget_cover.png"))
        _ = RecentAlbumsStore.pruneStaleCoverFiles(keeping: [], in: containerURL)
    }

    nonisolated static func performSync(
        _ job: IOSWidgetCoverJob,
        in containerURL: URL? = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ),
        readCoverData: (Song) -> Data? = { song in
            MetadataAssetStore.shared.displayCoverData(songID: song.id, reference: song.coverArtFileName, sourceID: song.sourceID)
        },
        readCoverIdentity: (Song) -> String? = { song in
            WidgetBookCoverRenderer.coverContent(for: song)
        },
        recordAlbum: (RecentAlbumEntry) -> Bool = { RecentAlbumsStore.record($0) },
        loadAlbums: () -> [RecentAlbumEntry] = { RecentAlbumsStore.load() }
    ) -> IOSWidgetCoverResult {
        guard let containerURL else {
            return IOSWidgetCoverResult(
                sequence: job.sequence,
                songID: job.song.id,
                coverKey: job.coverKey,
                coverName: nil,
                albumEntryID: nil,
                albumCoverContent: nil,
                recentAlbumsChanged: false
            )
        }

        let coverIdentity = readCoverIdentity(job.song)
            ?? (job.appleMusicArtworkData == nil ? nil : "appleMusic:\(job.song.filePath)")
        let rawData = readCoverData(job.song) ?? job.appleMusicArtworkData
        let usableData = rawData.flatMap { ArtworkImageCompatibility.hasRedundantJPEGSampling($0) ? nil : $0 }

        var writtenCoverName: String?
        let destinationURL = containerURL.appendingPathComponent(job.fileName)
        if let usableData,
           let jpegData = WidgetPlaybackCoverCache.shared.jpeg(
               from: usableData,
               pixelSize: job.pixelSize,
               keepsWholeCover: job.keepsWholeCover
           ),
           (try? RecentAlbumsStore.writeAtomically(jpegData, to: destinationURL)) != nil {
            writtenCoverName = job.fileName
            pdiag("[WidgetCover] write song=\(job.song.id) content=\(coverIdentity ?? "-") ok=true")
        } else {
            pdiag("[WidgetCover] write song=\(job.song.id) content=\(coverIdentity ?? "-") ok=false")
            try? FileManager.default.removeItem(at: destinationURL)
        }

        var updatedAlbumEntryID: String?
        var updatedAlbumCoverContent: String?
        var recentAlbumsChanged = false
        if let albumEntry = job.recentAlbumEntry {
            if let albumCoverName = albumEntry.coverImageName {
                let albumURL = containerURL.appendingPathComponent(albumCoverName)
                let needsAlbumWrite = !FileManager.default.fileExists(atPath: albumURL.path)
                    || job.previousAlbumCoverContent != coverIdentity
                if needsAlbumWrite,
                   let usableData,
                   let albumJPEG = WidgetPlaybackCoverCache.shared.jpeg(
                       from: usableData,
                       pixelSize: 200,
                       keepsWholeCover: false
                   ),
                   (try? RecentAlbumsStore.writeAtomically(albumJPEG, to: albumURL)) != nil {
                    updatedAlbumEntryID = albumEntry.id
                    updatedAlbumCoverContent = coverIdentity
                }
            }
            if recordAlbum(albumEntry) {
                recentAlbumsChanged = true
            }
            let kept = Set(loadAlbums().compactMap(\.coverImageName))
            _ = RecentAlbumsStore.pruneStaleCoverFiles(keeping: kept, in: containerURL)
        }

        return IOSWidgetCoverResult(
            sequence: job.sequence,
            songID: job.song.id,
            coverKey: job.coverKey,
            coverName: writtenCoverName,
            albumEntryID: updatedAlbumEntryID,
            albumCoverContent: updatedAlbumCoverContent,
            recentAlbumsChanged: recentAlbumsChanged
        )
    }
}
#endif
