import Foundation
import PrimuseKit

extension SourceManager {
    private static let linkedRescanActor = SubsonicLinkedStorageRescanScheduler()

    /// Attempts direct metadata, cover, and lyrics writeback via an SMB or WebDAV storage source
    /// linked to a Subsonic / Navidrome source (#649). Returns `nil` when no linked storage is configured,
    /// allowing callers to fall back to the default media-server writeback path.
    func writeViaLinkedStorageIfConfigured(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String? = nil
    ) async -> MediaServerWritebackResult? {
        guard let link = SubsonicLinkedStorageStore.config(for: updated.sourceID) else {
            return nil
        }
        let sources = (try? await sourcesProvider()) ?? []
        guard let serverSource = sources.first(where: { $0.id == updated.sourceID && !$0.isDeleted }),
              LinkedStoragePathMapper.supportedServerTypes.contains(serverSource.type) else {
            return nil
        }
        guard let storageSource = sources.first(where: { $0.id == link.storageSourceID && !$0.isDeleted }),
              LinkedStoragePathMapper.supportedStorageTypes.contains(storageSource.type) else {
            return MediaServerWritebackResult(errors: [String(localized: "subsonic_linked_storage_source_missing")])
        }
        if SourceWriteProtectionPolicy.isBlocked(storageSource) {
            return MediaServerWritebackResult(unsupported: [SourceFileMutationError.readOnly.localizedDescription])
        }
        guard let mappedPath = LinkedStoragePathMapper.map(
            serverPath: original.filePath,
            serverPrefix: link.serverPrefix,
            storagePrefix: link.storagePrefix
        ) else {
            return MediaServerWritebackResult(errors: [String(localized: "subsonic_linked_storage_path_unmapped")])
        }

        let storageConnector = connector(for: storageSource)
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
            let mode: TagMetadataPersistenceMode = AudioMetadataWritebackPolicy.embeddedFormats.contains(original.fileFormat)
                ? .embedded
                : .sidecarOnly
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
            let subsonicConnector = connector(for: serverSource)
            await Self.linkedRescanActor.scheduleRescan(sourceID: serverSource.id) {
                if let subsonic = subsonicConnector as? SubsonicSource {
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
