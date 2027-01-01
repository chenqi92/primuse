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

    /// 关联存储上要写的那个文件。
    private struct LinkedStorageTarget {
        let server: MusicSource
        let serverConnector: any MusicSourceConnector
        let storage: MusicSource
        let storageConnector: any MusicSourceConnector
        let path: String

        func mapped(_ song: Song) -> Song {
            var song = song
            song.sourceID = storage.id
            song.filePath = path
            song.revision = nil
            return song
        }
    }

    private enum LinkedStorageResolution {
        case notLinked
        /// 没法写,里面写着原因。
        case refused(MediaServerWritebackResult)
        case ready(LinkedStorageTarget)
    }

    private func linkedStorageTarget(for song: Song) async -> LinkedStorageResolution {
        guard let link = SubsonicLinkedStorageStore.config(for: song.sourceID) else { return .notLinked }
        let sources = (try? await sourcesProvider()) ?? []
        guard let serverSource = sources.first(where: { $0.id == song.sourceID && !$0.isDeleted }),
              LinkedStoragePathMapper.supportedServerTypes.contains(serverSource.type),
              let storageSource = sources.first(where: { $0.id == link.storageSourceID && !$0.isDeleted }),
              LinkedStoragePathMapper.supportedStorageTypes.contains(storageSource.type) else {
            return .refused(.init(errors: [String(localized: "subsonic_linked_storage_source_missing")]))
        }
        guard Self.canWriteLinkedStorage(for: song, server: serverSource, link: link, storage: storageSource) else {
            return .refused(.init(unsupported: [SourceFileMutationError.readOnly.localizedDescription]))
        }
        let serverConnector = connector(for: serverSource)
        var fetchedPath: String?
        if SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: serverSource.type),
           let provider = serverConnector as? any ServerSongPathProvidingConnector {
            fetchedPath = try? await provider.fetchServerFilePath(for: song.filePath)
        }
        guard let mappedPath = LinkedStoragePathMapper.writePath(for: song, fetchedPath: fetchedPath, link: link) else {
            let reported = SongPathPresentationPolicy.resolvedServerFilePath(existing: song.serverFilePath, fetched: fetchedPath)
            return .refused(.init(errors: [Self.linkedPathFailure(reported: reported, link: link)]))
        }

        let storageConnector = connector(for: storageSource)
        do {
            try Task.checkCancellation()
            try await storageConnector.connect()
            try Task.checkCancellation()
        } catch {
            return .refused(.init(errors: [error.localizedDescription]))
        }
        guard SubsonicLinkedStorageStore.config(for: song.sourceID) == link,
              let latest = try? await sourcesProvider(),
              latest.contains(where: { $0.id == serverSource.id && !$0.isReadOnly && !$0.isDeleted && $0.type == serverSource.type }),
              latest.contains(where: { $0.id == storageSource.id && !$0.isReadOnly && !$0.isDeleted && $0.type == storageSource.type }) else {
            return .refused(.init(unsupported: [SourceFileMutationError.readOnly.localizedDescription]))
        }
        return .ready(LinkedStorageTarget(
            server: serverSource, serverConnector: serverConnector,
            storage: storageSource, storageConnector: storageConnector, path: mappedPath
        ))
    }

    /// 路径对不上时说清楚是哪一条、该去哪里改。服务器没给真实路径是另一回事,改前缀没有用。
    static func linkedPathFailure(reported: String?, link: SubsonicLinkedStorageConfig) -> String {
        guard let reported, SongPathPresentationPolicy.isAbsoluteServerPath(reported) else {
            return String(localized: "subsonic_linked_storage_no_real_path")
        }
        return String(format: String(localized: "subsonic_linked_storage_path_mismatch_format"), reported, link.serverPrefix)
    }

    /// Only an unlinked server may fall back to its native write API.
    func writeViaLinkedStorageIfConfigured(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String? = nil
    ) async -> MediaServerWritebackResult? {
        let target: LinkedStorageTarget
        switch await linkedStorageTarget(for: original) {
        case .notLinked: return nil
        case .refused(let result): return result
        case .ready(let resolved): target = resolved
        }
        guard original.sourceID == updated.sourceID, original.id == updated.id else {
            return MediaServerWritebackResult(errors: [String(localized: "subsonic_linked_storage_source_missing")])
        }
        let storageSource = target.storage
        let storageConnector = target.storageConnector
        let mappedOriginal = target.mapped(original)
        let mappedUpdated = target.mapped(updated)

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
            await scheduleLinkedRescan(target)
        } else if !result.errors.isEmpty,
                  await checkLinkedStorageFile(target.path, on: storageSource) == .missing {
            // 存储源报的多半是一句看不懂的协议错误;文件根本不在那里时直接说这个。
            let message = Self.linkedFileMissing(target.path, on: storageSource)
            result.errors = [message]
            result.fieldResults = result.fieldResults.map { field in
                guard case .failed = field.disposition else { return field }
                return TagMetadataFieldWritebackResult(field: field.field, disposition: .failed(message))
            }
        }
        return result
    }

    private func scheduleLinkedRescan(_ target: LinkedStorageTarget) async {
        let server = target.serverConnector
        await Self.linkedRescanActor.scheduleRescan(sourceID: target.server.id) {
            if let subsonic = server as? any ServerCatalogScanRequestingConnector {
                _ = try? await subsonic.requestServerCatalogScan()
            }
        }
    }

    /// 只改了备注、情绪、语言、作曲、BPM 时写进关联存储上的文件(要写的内容在 `EmbeddedExtendedTagScope` 里)。
    /// 没有关联存储时返回 false;写不了时抛出原因。
    func writeExtendedTagsViaLinkedStorage(comment: EmbeddedLyricsEdit, for song: Song) async throws -> Bool {
        let target: LinkedStorageTarget
        switch await linkedStorageTarget(for: song) {
        case .notLinked: return false
        case .refused(let result):
            throw SourceError.connectionFailed((result.errors + result.unsupported).joined(separator: "\n"))
        case .ready(let resolved): target = resolved
        }
        defer { deleteAudioCache(for: song) }
        let mapped = target.mapped(song)
        do {
            do {
                try await Self.writeExtendedTags(comment: comment, for: mapped, using: target.storageConnector)
            } catch EmbeddedMetadataCoordinatedWritebackError.conflict {
                // 曲库里的大小、时间是服务器报的,和存储上的对不上很平常:按文件现在的身份再写一次。
                let current = try await target.storageConnector.embeddedMetadataSnapshot(for: target.path)
                try await Self.writeExtendedTags(
                    comment: comment, for: current.applyingIdentity(to: mapped), using: target.storageConnector
                )
            }
        } catch {
            guard !OperationCancellationPolicy.isCancellation(error),
                  await checkLinkedStorageFile(target.path, on: target.storage) == .missing else { throw error }
            throw SourceError.connectionFailed(Self.linkedFileMissing(target.path, on: target.storage))
        }
        await scheduleLinkedRescan(target)
        return true
    }

    private static func writeExtendedTags(
        comment: EmbeddedLyricsEdit, for song: Song, using connector: any MusicSourceConnector
    ) async throws {
        if comment == .keep {
            _ = try await connector.writeEmbeddedMetadata(
                original: song, updated: song, coverData: nil, lyrics: .keep, writesTextTags: false
            )
        } else {
            _ = try await connector.writeEmbeddedComment(comment, for: song)
        }
    }

    private static func linkedFileMissing(_ path: String, on storage: MusicSource) -> String {
        String(format: String(localized: "subsonic_linked_storage_file_missing_format"), path, storage.name)
    }
}

/// 映射出来的文件在存储源上找不找得到。
enum LinkedStorageFileCheck: Equatable, Sendable {
    case found
    case missing
    case unavailable(String)
}

extension SourceManager {
    /// 关联存储页拿来举例、核对的一首真实歌曲的服务端路径。优先用曲库里已经有绝对路径的,没有就为第一首去问服务器。
    /// 服务器不给真实路径时为 nil。
    func linkedStorageSamplePath(for server: MusicSource, in library: MusicLibrary) async -> String? {
        let songs = await library.catalogScopedSongsOffTheMain(.source(server.id), limit: 50) ?? []
        if let path = songs.lazy.compactMap({ SongPathPresentationPolicy.providerPath($0.serverFilePath) })
            .first(where: SongPathPresentationPolicy.isAbsoluteServerPath) {
            return path
        }
        guard let song = songs.first(where: { !$0.isStreamDescriptor && !$0.isCueTrack }) else { return nil }
        let path = await refreshServerFilePath(for: song, in: library, source: server)
        return SongPathPresentationPolicy.isAbsoluteServerPath(path) ? path : nil
    }

    /// 列出文件所在的文件夹看它在不在。文件夹打不开时再列一次根目录:根目录列得出来,就是这个文件夹不存在。
    func checkLinkedStorageFile(_ path: String, on storage: MusicSource) async -> LinkedStorageFileCheck {
        let connector = connector(for: storage)
        let name = (path as NSString).lastPathComponent
        do {
            try await connector.connect()
            do {
                let items = try await connector.listFiles(at: (path as NSString).deletingLastPathComponent)
                return items.contains { !$0.isDirectory && Self.isSameFileName($0.name, name, on: storage.type) }
                    ? .found : .missing
            } catch where !OperationCancellationPolicy.isCancellation(error) {
                _ = try await connector.listFiles(at: "/")
                return .missing
            }
        } catch {
            return .unavailable(SourceErrorPresentation.userFacingDescription(error))
        }
    }

    /// SMB 不分大小写;两边的重音字母可能一个合成一个分解。
    private static func isSameFileName(_ lhs: String, _ rhs: String, on type: MusicSourceType) -> Bool {
        let (lhs, rhs) = (lhs.precomposedStringWithCanonicalMapping, rhs.precomposedStringWithCanonicalMapping)
        return lhs == rhs || (type == .smb && lhs.caseInsensitiveCompare(rhs) == .orderedSame)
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
