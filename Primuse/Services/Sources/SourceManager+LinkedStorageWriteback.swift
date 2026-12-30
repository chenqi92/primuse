import Foundation
import PrimuseKit

extension SourceManager {
    private static let linkedRescanActor = SubsonicLinkedStorageRescanScheduler()

    func tagMetadataPersistenceMode(for song: Song) async -> TagMetadataPersistenceMode {
        await tagMetadataPersistenceModes(for: [song])[song.id] ?? .localOnly
    }

    func tagMetadataPersistenceModes(for songs: [Song]) async -> [String: TagMetadataPersistenceMode] {
        let sources = (try? await sourcesProvider()) ?? []
        let byID = Dictionary(sources.filter { !$0.isDeleted }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let links = SubsonicLinkedStorageStore.allConfigs()
        var modes: [String: TagMetadataPersistenceMode] = [:]
        for song in songs {
            guard let source = byID[song.sourceID] else {
                modes[song.id] = .localOnly
                continue
            }
            if LinkedStoragePathMapper.supportedServerTypes.contains(source.type), let link = links[source.id] {
                modes[song.id] = Self.canWriteLinkedStorage(for: song, server: source, link: link, storage: byID[link.storageSourceID])
                    ? .serverAPI : .localOnly
            } else {
                modes[song.id] = Self.tagMetadataPersistenceMode(for: song, sourceType: source.type, isReadOnly: source.isReadOnly)
            }
        }
        return modes
    }

    static func canWriteLinkedStorage(for song: Song, server: MusicSource, sources: [MusicSource]) -> Bool {
        guard LinkedStoragePathMapper.supportedServerTypes.contains(server.type),
              let link = SubsonicLinkedStorageStore.config(for: server.id) else { return false }
        return canWriteLinkedStorage(for: song, server: server, link: link,
                                     storage: sources.first { $0.id == link.storageSourceID })
    }

    private static func canWriteLinkedStorage(
        for song: Song, server: MusicSource, link: SubsonicLinkedStorageConfig, storage: MusicSource?
    ) -> Bool {
        guard let storage, !storage.isDeleted, !server.isDeleted, link.subsonicSourceID == server.id,
              LinkedStoragePathMapper.supportedStorageTypes.contains(storage.type) else { return false }
        return !server.isReadOnly && !storage.isReadOnly && !song.isCueTrack && !song.isStreamDescriptor
    }

    /// Only an unlinked server may fall back to its native write API.
    func writeViaLinkedStorageIfConfigured(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String? = nil
    ) async -> MediaServerWritebackResult? {
        guard let link = SubsonicLinkedStorageStore.config(for: original.sourceID) else {
            return nil
        }
        let sources = (try? await sourcesProvider()) ?? []
        guard original.sourceID == updated.sourceID, original.id == updated.id,
              let serverSource = sources.first(where: { $0.id == original.sourceID && !$0.isDeleted }),
              LinkedStoragePathMapper.supportedServerTypes.contains(serverSource.type),
              let storageSource = sources.first(where: { $0.id == link.storageSourceID && !$0.isDeleted }),
              LinkedStoragePathMapper.supportedStorageTypes.contains(storageSource.type) else {
            return MediaServerWritebackResult(errors: [String(localized: "subsonic_linked_storage_source_missing")])
        }
        guard Self.canWriteLinkedStorage(for: original, server: serverSource, link: link, storage: storageSource) else {
            return MediaServerWritebackResult(unsupported: [SourceFileMutationError.readOnly.localizedDescription])
        }
        let serverConnector = connector(for: serverSource)
        var fetchedPath: String?
        if SongPathPresentationPolicy.needsServerFilePathRefresh(for: original, sourceType: serverSource.type),
           let provider = serverConnector as? any ServerSongPathProvidingConnector {
            fetchedPath = try? await provider.fetchServerFilePath(for: original.filePath)
        }
        guard let mappedPath = LinkedStoragePathMapper.writePath(for: original, fetchedPath: fetchedPath, link: link) else {
            return MediaServerWritebackResult(errors: [String(localized: "subsonic_linked_storage_path_unmapped")])
        }

        let storageConnector = connector(for: storageSource)
        do {
            try Task.checkCancellation()
            try await storageConnector.connect()
            try Task.checkCancellation()
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
        guard SubsonicLinkedStorageStore.config(for: original.sourceID) == link,
              let latest = try? await sourcesProvider(),
              latest.contains(where: { $0.id == serverSource.id && !$0.isReadOnly && !$0.isDeleted && $0.type == serverSource.type }),
              latest.contains(where: { $0.id == storageSource.id && !$0.isReadOnly && !$0.isDeleted && $0.type == storageSource.type }) else {
            return MediaServerWritebackResult(unsupported: [SourceFileMutationError.readOnly.localizedDescription])
        }
        var mappedOriginal = original
        mappedOriginal.sourceID = storageSource.id
        mappedOriginal.filePath = mappedPath
        mappedOriginal.revision = nil

        var mappedUpdated = updated
        mappedUpdated.sourceID = storageSource.id
        mappedUpdated.filePath = mappedPath
        mappedUpdated.revision = nil

        var result = MediaServerWritebackResult()
        let changed = TagMetadataWritebackField.changedFields(
            from: original,
            to: updated,
            includesCover: coverData?.isEmpty == false
        )

        if !changed.isEmpty {
            let mode = Self.tagMetadataPersistenceMode(for: mappedOriginal, sourceType: storageSource.type)
            let report = await TagMetadataWritebackCoordinator.write(
                mode: mode,
                connector: storageConnector,
                original: mappedOriginal,
                updated: mappedUpdated,
                coverData: coverData
            )
            result.fieldResults = report.fields
            for fieldResult in report.fields {
                switch fieldResult.disposition {
                case .written:
                    if fieldResult.field == .cover {
                        result.coverWritten = true
                    } else {
                        result.metadataWritten = true
                    }
                case .failed(let message):
                    result.errors.append(message)
                case .unsupported(let message):
                    result.unsupported.append(message)
                case .unchanged, .localOnly:
                    break
                }
            }
        }

        if let lyricsLines, !lyricsLines.isEmpty {
            let sidecar = await SidecarWriteService.shared.writeSidecars(
                for: mappedUpdated,
                using: storageConnector,
                coverData: nil,
                lyricsLines: lyricsLines
            )
            if sidecar.lyricsWritten {
                result.lyricsWritten = true
            } else if let error = sidecar.errors.first {
                result.errors.append(error)
            }
        }

        if result.metadataWritten || result.coverWritten || result.lyricsWritten {
            await Self.linkedRescanActor.scheduleRescan(sourceID: serverSource.id) {
                if let subsonic = serverConnector as? any ServerCatalogScanRequestingConnector {
                    _ = try? await subsonic.requestServerCatalogScan()
                }
            }
        }
        return result
    }
}

/// Coalesces rapid batch-edit rescan requests so Navidrome receives one fast `startScan(fullScan=false)`
/// instead of one per track.
private actor SubsonicLinkedStorageRescanScheduler {
    private var pendingTasks: [String: Task<Void, Never>] = [:]

    func scheduleRescan(sourceID: String, action: @escaping @Sendable () async -> Void) {
        pendingTasks[sourceID]?.cancel()
        pendingTasks[sourceID] = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await action()
        }
    }
}
