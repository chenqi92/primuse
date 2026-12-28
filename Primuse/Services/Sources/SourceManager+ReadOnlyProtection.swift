import Darwin
import Foundation
import PrimuseKit

extension SourceManager {
    func isReadOnlySource(id sourceID: String) async -> Bool {
        guard let source = await source(withID: sourceID) else { return false }
        return SourceWriteProtectionPolicy.isBlocked(source)
    }

    func readOnlySourceIDs() async -> Set<String> {
        let sources = (try? await sourcesProvider()) ?? []
        return Set(sources.lazy.filter(\.isReadOnly).map(\.id))
    }

    nonisolated static func readOnlyDeletionResult(for song: Song) -> SongFileDeletionResult {
        var result = SongFileDeletionResult()
        result.failedPaths.append(.init(path: song.filePath, error: SourceFileMutationError.readOnly))
        result.refusalScope = .source
        return result
    }

    /// 删一首;它的文件夹或整个源已经拒绝过的,不再去试。
    nonisolated static func deleteUnlessRefused(
        _ song: Song, connector: any MusicSourceConnector, deleteSidecars: Bool, refusals: inout SourceDeletionRefusals
    ) async -> SongFileDeletionOutcome {
        if let refused = refusals.outcome(for: song) { return refused }
        let result = await performSourceFileDeletion(
            for: song, connector: connector, deleteSidecars: deleteSidecars, connectFirst: false
        )
        refusals.note(result, for: song)
        return SongFileDeletionOutcome(song: song, result: result)
    }

    func writeScrapedMetadataToMediaServer(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String? = nil
    ) async -> MediaServerWritebackResult {
        if await isReadOnlySource(id: updated.sourceID) {
            return MediaServerWritebackResult(unsupported: [SourceFileMutationError.readOnly.localizedDescription])
        }
        if let linked = await writeViaLinkedStorageIfConfigured(
            original: original,
            updated: updated,
            coverData: coverData,
            lyricsLines: lyricsLines,
            lyricsContent: lyricsContent
        ) {
            return linked
        }
        do {
            let connector = try await connectorForSong(updated)
            guard let writer = connector as? any MediaServerWritebackConnector else {
                return MediaServerWritebackResult(
                    unsupported: ["This media server connector does not support metadata writeback"]
                )
            }
            let sourceType = (try? await sourcesProvider())?.first(where: { $0.id == updated.sourceID })?.type
            let changedFields = TagMetadataWritebackField.changedFields(
                from: original, to: updated, includesCover: coverData?.isEmpty == false
            )
            let writesFnMusicFile = sourceType == .fnMusic
                && !changedFields.intersection(TagMetadataWritebackField.metadataFields.union([.cover])).isEmpty
            defer {
                // A lost response can follow a successful server-side tag edit.
                if writesFnMusicFile { deleteAudioCache(for: original) }
            }
            return await writer.writeScrapedMetadata(
                original: original,
                updated: updated,
                coverData: coverData,
                lyricsLines: lyricsLines,
                lyricsContent: lyricsContent
            )
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
    }

    func removeLyricsFromMediaServer(for song: Song) async -> MediaServerWritebackResult {
        if await isReadOnlySource(id: song.sourceID) {
            return MediaServerWritebackResult(unsupported: [SourceFileMutationError.readOnly.localizedDescription])
        }
        do {
            let connector = try await connectorForSong(song)
            guard let writer = connector as? any MediaServerWritebackConnector else {
                return MediaServerWritebackResult(
                    unsupported: ["This media server connector does not support lyrics removal"]
                )
            }
            return await writer.removeLyrics(for: song)
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
    }
}
