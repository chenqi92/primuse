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
        result.stopsSource = true
        return result
    }

    /// Whether a deletion error applies to the entire source (read-only mount,
    /// missing OAuth write scope, media-server deletion disabled, or auth
    /// failure) rather than a single locked/missing file. Stopping the loop and
    /// suppressing per-item batch expansion prevents N redundant refused calls.
    nonisolated static func isSourceWideDeletionRefusal(_ error: any Error, depth: Int = 0) -> Bool {
        guard !OperationCancellationPolicy.isCancellation(error) else { return false }
        switch error {
        case SourceFileMutationError.readOnly,
             CloudDriveError.permissionDenied,
             is MusicServerDeletionError,
             SourceError.authenticationFailed,
             SourceError.credentialUnavailable,
             CloudDriveError.notAuthenticated,
             CloudDriveError.tokenExpired,
             CloudDriveError.tokenRefreshFailed,
             SynologyError.notLoggedIn:
            return true
        case EmbeddedMetadataCoordinatedWritebackError.accessDenied(_, _, .readOnly):
            return true
        case SynologyError.fileOperationError(let code, _) where code == 411:
            return true
        default:
            break
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EROFS) { return true }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteVolumeReadOnlyError { return true }
        if depth < 8, let underlying = ns.userInfo[NSUnderlyingErrorKey] as? any Error {
            return isSourceWideDeletionRefusal(underlying, depth: depth + 1)
        }
        return false
    }

    nonisolated static func fillRemainingDeletionOutcomes(
        _ songs: ArraySlice<Song>,
        with failure: SongFileDeletionResult.Failure,
        into outcomeBySongID: inout [String: SongFileDeletionOutcome],
        completedCount: inout Int
    ) {
        for song in songs {
            var result = SongFileDeletionResult()
            result.failedPaths.append(.init(path: song.filePath, message: failure.message, reason: failure.reason))
            result.stopsSource = true
            outcomeBySongID[song.id] = SongFileDeletionOutcome(song: song, result: result)
            completedCount += 1
        }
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
            defer { if writesFnMusicFile { deleteAudioCache(for: original) } }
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
