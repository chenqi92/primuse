import Foundation
import PrimuseKit

extension ScrapeWritebackCenter {
    enum FileMetadataOutcome: Equatable, Sendable {
        case written
        /// The remote refused write access (403/405/501/read-only), so the cover
        /// stayed safely saved in Primuse instead of reporting a hard error.
        case localOnlyFallback(String)
        case failed(String)
    }

    private struct DetachedWriteResult: Sendable {
        let outcome: FileMetadataOutcome
        var recordedWrite = false
        var recordedRefusal = false
    }

    /// 封面写回音乐源旁的封面文件（选了嵌入时先嵌进音频文件）。
    ///
    /// 网络写入全在 detached 任务里跑，回到主线程的只有改资料库和刷新封面那几步。
    /// 旁路文件写入遵循 `MusicScraperService.sidecarWriteTimeoutKey`（默认 30 秒）；
    /// 源明确拒绝写入（`coverWriteDenied` / 只读拒绝）时降级为本机生效并记录拒写记忆，不报硬错误。
    static func writeFileMetadata(
        coverData: Data?,
        selectedTags: Set<ScrapeField>,
        tagTarget: LyricsWriteback.EditTarget,
        for song: Song,
        sourceManager sm: SourceManager,
        library lib: MusicLibrary,
        defaults: UserDefaults = .standard
    ) async -> FileMetadataOutcome {
        let songID = song.id
        let coverEmbeddingMode = await sm.coverEmbeddingMode(for: song)
        let sourceIsReadOnly = await sm.isReadOnlySource(id: song.sourceID)
        let timeout = sidecarWriteTimeout(defaults: defaults)
        let result = await Task.detached(priority: .utility) { () -> DetachedWriteResult in
            // 有的网盘替换后文件换了 ID，封面文件要跟着新文件走。
            var embeddedSnapshot: Song?
            var embedFailure: String?
            let embeddedCover = coverEmbeddingMode != .off ? coverData : nil
            if embeddedCover != nil || !selectedTags.isEmpty {
                var policy = EmbeddedAssetWritePolicy.replace
                policy.tagFields = selectedTags
                policy.overwritesTags = selectedTags
                policy.tagTarget = selectedTags.isEmpty ? nil : tagTarget
                let outcome = await MusicScraperService.embedScrapedAssets(
                    coverData: embeddedCover, lyricsText: nil, policy: policy,
                    for: song, sourceManager: sm, library: lib
                )
                embeddedSnapshot = outcome.updatedSong
                if outcome.writeDenied {
                    return DetachedWriteResult(
                        outcome: .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice),
                        recordedRefusal: !sourceIsReadOnly
                    )
                }
                if let failure = outcome.failure {
                    embedFailure = outcome.failureDetail ?? BatchScrapeSummaryText.reason(failure)
                }
            }
            guard let coverData else {
                return DetachedWriteResult(outcome: embedFailure.map(FileMetadataOutcome.failed) ?? .written)
            }
            let sidecarSnapshot = embeddedSnapshot ?? song
            let createsCoverFile = coverEmbeddingMode != .embedOnly
            plog("📝 Sidecar: writing back to source for '\(song.title)'")
            do {
                let writeResult = try await writeSidecarWithTimeout(
                    seconds: timeout,
                    sourceManager: sm,
                    song: sidecarSnapshot,
                    coverData: coverData,
                    lyricsLines: nil,
                    createsCoverFile: createsCoverFile
                )
                plog("📝 Sidecar: result cover=\(writeResult.coverWritten) lyrics=\(writeResult.lyricsWritten) denied=\(writeResult.coverWriteDenied)")
                if writeResult.coverWritten {
                    // 旁路文件已落盘，直接覆写本地缓存当可信副本。
                    await MetadataAssetStore.shared.cacheCover(coverData, forSongID: songID)
                }
                if !writeResult.errors.isEmpty {
                    plog("⚠️ Sidecar write errors: \(writeResult.errors)")
                }
                if let embedFailure {
                    return DetachedWriteResult(outcome: .failed(embedFailure), recordedWrite: writeResult.coverWritten)
                }
                if writeResult.coverWriteDenied {
                    return DetachedWriteResult(
                        outcome: .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice),
                        recordedWrite: writeResult.coverWritten,
                        recordedRefusal: !sourceIsReadOnly
                    )
                }
                if createsCoverFile, !writeResult.coverWritten {
                    let message = writeResult.coverError ?? writeResult.errors.first ?? String(localized: "scrape_song_failed")
                    return DetachedWriteResult(outcome: .failed(message))
                }
                return DetachedWriteResult(outcome: .written, recordedWrite: writeResult.coverWritten)
            } catch is CancellationError {
                plog("⚠️ Sidecar write timed out (\(timeout.finiteInt())s) for '\(song.title)' ── 本地缓存已是新的，只有音乐源上的封面文件没写成。")
                return DetachedWriteResult(outcome: .failed(String(localized: "scrape_progress_source_timeout")))
            } catch {
                if MetadataWriteFailurePolicy.allowsLocalSave(error) {
                    return DetachedWriteResult(
                        outcome: .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice),
                        recordedRefusal: !sourceIsReadOnly
                    )
                }
                plog("⚠️ Sidecar write failed for '\(song.title)': \(error.localizedDescription)")
                return DetachedWriteResult(outcome: .failed(error.localizedDescription))
            }
        }.value
        if result.recordedWrite {
            CachedArtworkView.invalidateCache(for: songID)
            SourceWriteRefusalMemory.recordWrite(sourceID: song.sourceID, defaults: defaults)
        }
        if result.recordedRefusal && !sourceIsReadOnly {
            SourceWriteRefusalMemory.recordRefusal(sourceID: song.sourceID, defaults: defaults)
        }
        return result.outcome
    }

    nonisolated static func sidecarWriteTimeout(defaults: UserDefaults = .standard) -> TimeInterval {
        let raw = defaults.object(forKey: MusicScraperService.sidecarWriteTimeoutKey) == nil
            ? 30.0
            : defaults.double(forKey: MusicScraperService.sidecarWriteTimeoutKey)
        return max(5, min(120, raw))
    }

    private nonisolated static func writeSidecarWithTimeout(
        seconds: TimeInterval,
        sourceManager: SourceManager,
        song: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        createsCoverFile: Bool
    ) async throws -> SidecarWriteService.WriteResult {
        try await withThrowingTaskGroup(of: SidecarWriteService.WriteResult.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                let connector = try await sourceManager.sidecarWriteConnector(for: song)
                let writeResult = await SidecarWriteService.shared.writeSidecars(
                    for: song,
                    using: connector,
                    coverData: coverData,
                    lyricsLines: lyricsLines,
                    createsCoverFile: createsCoverFile
                )
                await sourceManager.invalidateReadCachesAfterSidecarWrite(
                    for: song,
                    paths: writeResult.touchedRemotePaths
                )
                if writeResult.coverWritten || writeResult.lyricsWritten {
                    await sourceManager.invalidateDownloadCacheAfterSidecarWrite(for: song)
                }
                return writeResult
            }
            group.addTask {
                let nanoseconds = (seconds * 1_000_000_000).finiteUInt64(or: 30_000_000_000)
                try await Task.sleep(nanoseconds: nanoseconds)
                throw CancellationError()
            }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}
