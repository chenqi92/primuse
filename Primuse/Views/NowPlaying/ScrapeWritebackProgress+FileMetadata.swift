import Foundation
import PrimuseKit

extension ScrapeWritebackCenter {
    enum FileMetadataOutcome: Equatable, Sendable {
        case written
        /// 音乐源不让写(没有权限、只读):改动留在 Primuse 里,不算出错。
        case localOnlyFallback(String)
        case failed(String)
    }

    private struct FileWrite: Sendable {
        var outcome = FileMetadataOutcome.written
        var wroteCoverFile = false
        /// 这次音乐源让不让改文件,批量编辑标签前据此提醒;没试到的为 nil。
        var sourceAllowsWriting: Bool?
    }

    /// 封面写回音乐源旁的封面文件（选了嵌入时先嵌进音频文件）。
    ///
    /// 网络写入全在 detached 任务里跑，回到主线程的只有改资料库和刷新封面那几步：NAS 写到一半挂住时
    /// 主线程不被占着。旁路文件写入套「写回超时」设置的时长（默认 30 秒）；嵌入要整首下载、改写、替换，
    /// 不套超时，开始了就做完。
    static func writeFileMetadata(
        coverData: Data?,
        selectedTags: Set<ScrapeField>,
        tagTarget: LyricsWriteback.EditTarget,
        for song: Song,
        sourceManager sm: SourceManager,
        library lib: MusicLibrary,
        defaults: UserDefaults = .standard,
        undo: ScrapeUndoCapture? = nil
    ) async -> FileMetadataOutcome {
        let songID = song.id
        let coverEmbeddingMode = await sm.coverEmbeddingMode(for: song)
        let timeout = sidecarWriteTimeout(defaults: defaults)
        let write = await Task.detached(priority: .utility) { () -> FileWrite in
            var write = FileWrite()
            // 有的网盘替换后文件换了 ID，封面文件要跟着新文件走。
            var embeddedSnapshot: Song?
            var embedProblem: FileMetadataOutcome?
            let embeddedCover = coverEmbeddingMode != .off ? coverData : nil
            if embeddedCover != nil || !selectedTags.isEmpty {
                var policy = EmbeddedAssetWritePolicy.replace
                policy.tagFields = selectedTags
                policy.overwritesTags = selectedTags
                policy.tagTarget = selectedTags.isEmpty ? nil : tagTarget
                let outcome = await MusicScraperService.embedScrapedAssets(
                    coverData: embeddedCover, lyricsText: nil, policy: policy,
                    for: song, sourceManager: sm, library: lib, undo: undo
                )
                embeddedSnapshot = outcome.updatedSong
                if outcome.writeDenied {
                    embedProblem = .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice)
                    write.sourceAllowsWriting = false
                } else if let failure = outcome.failure {
                    embedProblem = .failed(outcome.failureDetail ?? BatchScrapeSummaryText.reason(failure))
                } else if !outcome.unchanged {
                    write.sourceAllowsWriting = true
                }
            }
            guard let coverData else {
                write.outcome = embedProblem ?? .written
                return write
            }
            // 音频文件不让改，不等于旁边不能放封面文件：照样试一次。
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
                    createsCoverFile: createsCoverFile,
                    undo: undo
                )
                plog("📝 Sidecar: result cover=\(writeResult.coverWritten) lyrics=\(writeResult.lyricsWritten) denied=\(writeResult.coverWriteDenied)")
                if writeResult.coverWritten {
                    // 旁路文件已落盘，直接覆写本地缓存当可信副本；先清再写会留出空窗，期间界面回源
                    // 可能拿到 HTTP 缓存里的旧封面。封面引用照旧指着用户挑的那张（本机存的同一张图）：
                    // 换成音乐源上的文件路径会丢掉「用户选的」，路径上的旧缓存还会把封面显示回去。
                    await MetadataAssetStore.shared.cacheCover(coverData, forSongID: songID)
                    write.wroteCoverFile = true
                }
                if !writeResult.errors.isEmpty {
                    plog("⚠️ Sidecar write errors: \(writeResult.errors)")
                }
                if let embedProblem {
                    write.outcome = embedProblem
                } else if writeResult.coverWriteDenied {
                    write.outcome = .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice)
                    write.sourceAllowsWriting = write.sourceAllowsWriting ?? false
                } else if createsCoverFile, !writeResult.coverWritten {
                    write.outcome = .failed(writeResult.coverError ?? writeResult.errors.first ?? String(localized: "scrape_song_failed"))
                }
            } catch is CancellationError {
                plog("⚠️ Sidecar write timed out (\(timeout.finiteInt())s) for '\(song.title)' ── 本地缓存已是新的，只有音乐源上的封面文件没写成。")
                write.outcome = embedProblem ?? .failed(String(localized: "scrape_progress_source_timeout"))
            } catch {
                plog("⚠️ Sidecar write failed for '\(song.title)': \(error.localizedDescription)")
                if let embedProblem {
                    write.outcome = embedProblem
                } else if MetadataWriteFailurePolicy.allowsLocalSave(error) {
                    write.outcome = .localOnlyFallback(MetadataWriteFailurePolicy.localSaveNotice)
                    write.sourceAllowsWriting = write.sourceAllowsWriting ?? false
                } else {
                    write.outcome = .failed(error.localizedDescription)
                }
            }
            return write
        }.value
        if write.wroteCoverFile { CachedArtworkView.invalidateCache(for: songID) }
        if write.sourceAllowsWriting == true {
            SourceWriteRefusalMemory.recordWrite(sourceID: song.sourceID, defaults: defaults)
        } else if write.sourceAllowsWriting == false, !(await sm.isReadOnlySource(id: song.sourceID)) {
            SourceWriteRefusalMemory.recordRefusal(sourceID: song.sourceID, defaults: defaults)
        }
        return write.outcome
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
        createsCoverFile: Bool,
        undo: ScrapeUndoCapture?
    ) async throws -> SidecarWriteService.WriteResult {
        try await withThrowingTaskGroup(of: SidecarWriteService.WriteResult.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                // 旁路写回用独立 connector，不复用正在播放或离线缓存的云盘 connector。
                let connector = try await sourceManager.sidecarWriteConnector(for: song)
                let writeResult = await SidecarWriteService.shared.writeSidecars(
                    for: song,
                    using: connector,
                    coverData: coverData,
                    lyricsLines: lyricsLines,
                    createsCoverFile: createsCoverFile,
                    undo: undo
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
            // 先完成的那个说了算：写完了就取消计时；时间先到就取消写入并抛给外层。
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}
