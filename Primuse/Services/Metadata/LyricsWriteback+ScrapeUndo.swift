import Foundation
import PrimuseKit

/// 撤销刮削：音乐源里的歌词（歌词文件、服务器、音频文件里的那份）放回刮削之前，走的还是编辑器保存那条路。
extension LyricsWriteback {
    static func sourceBefore(for song: Song, sourceManager: SourceManager) async -> ScrapeUndoCapture.SourceBefore {
        sourceBefore(await currentSourceSnapshot(for: song, sourceManager: sourceManager))
    }

    static func sourceBefore(_ snapshot: EditableSourceSnapshot) -> ScrapeUndoCapture.SourceBefore {
        switch snapshot {
        case .absent: return .absent
        case .content(let text): return .content(Data(text.utf8))
        case .unknown: return .unknown
        }
    }

    enum ScrapeUndoOutcome: Equatable {
        case restored
        /// 刮削之后又换过歌词：没有动。
        case kept
        /// Primuse 里改回来了，音乐源里的那份没动；说明原因。
        case leftInSource(String)
        /// 没改成，缓存和音乐源都还是刮到的那份，可以再试。
        case failed(String)
    }

    static func undoScrape(
        _ record: ScrapeUndoRecord.Lyrics,
        for song: Song,
        store: ScrapeUndoStore,
        sourceManager: SourceManager,
        sourcesStore: SourcesStore,
        library: MusicLibrary
    ) async -> ScrapeUndoOutcome {
        let assets = MetadataAssetStore.shared
        let scraped = await assets.cachedLyrics(forSongID: song.id) ?? []
        let fingerprint = scraped.isEmpty ? nil : LyricsDocumentFingerprint(lines: scraped).rawValue
        guard fingerprint == record.fingerprintAfter else { return .kept }
        let previous = await store.lyrics(named: record.documentBefore)
        guard record.documentBefore == nil || previous != nil else {
            return .failed(String(localized: "scrape_undo_unavailable"))
        }
        var note: String?
        switch await undoInSource(record, scraped: scraped, previous: previous, for: song, store: store,
                                  sourceManager: sourceManager, sourcesStore: sourcesStore, library: library) {
        case .restored, .kept: break
        case .leftInSource(let reason): note = reason
        case .failed(let reason): return .failed(reason)
        }
        guard await assets.restoreLyricsBeforeScrape(record, lines: previous, songID: song.id) else {
            return .failed(String(localized: "scrape_tally_failure_lyrics"))
        }
        library.flushPendingAssetReferencePatches()
        if var row = library.storedSong(id: song.id), row.lyricsFileName != record.referenceBefore {
            row.lyricsFileName = record.referenceBefore
            library.replaceSong(row)
        }
        NotificationCenter.default.post(name: .primuseLyricsDidChange, object: song.id)
        plog("📝 scraped lyrics undone songID=\(song.id.prefix(8)) previous=\(previous?.count ?? 0) leftInSource=\(note != nil)")
        return note.map { .leftInSource($0) } ?? .restored
    }

    private static func undoInSource(
        _ record: ScrapeUndoRecord.Lyrics,
        scraped: [LyricLine],
        previous: [LyricLine]?,
        for song: Song,
        store: ScrapeUndoStore,
        sourceManager: SourceManager,
        sourcesStore: SourcesStore,
        library: MusicLibrary
    ) async -> ScrapeUndoOutcome {
        guard !record.source.isUntouched else { return .restored }
        let left = ScrapeUndoOutcome.leftInSource(String(localized: "scrape_undo_source_left"))
        let embedsNow = await sourceManager.lyricsEmbeddingMode(for: song) != .off
        var text = ""
        var lines: [LyricLine]?
        if record.embedded || embedsNow {
            // 音频文件里也有：清空会把文件里的原文全删掉，所以只有原来那份还在时才写回去。
            guard let previous, !previous.isEmpty else { return left }
            text = LyricsContentParser.serialize(previous)
            lines = previous
        } else {
            switch record.source {
            case .untouched: return .restored
            case .unknown: return left
            case .created: break
            case .replaced(let name, _):
                guard let data = await store.data(named: name),
                      let original = String(data: data, encoding: .utf8), !original.isEmpty else { return left }
                if LyricsContentParser.validateEditableText(original).isValid {
                    text = original
                } else if let previous, !previous.isEmpty {
                    text = LyricsContentParser.serialize(previous)
                    lines = previous
                } else {
                    return left
                }
            }
        }

        let payload: EditablePayload
        let mode: Mode
        do {
            (payload, mode) = try await AsyncOperationTimeout.run(seconds: 30) {
                let payload = await LyricsWriteback.loadEditablePayload(for: song, sourceManager: sourceManager)
                try Task.checkCancellation()
                let mode = await LyricsWriteback.resolveMode(for: song, sourceManager: sourceManager, sourcesStore: sourcesStore)
                try Task.checkCancellation()
                return (payload, mode)
            }
        } catch {
            return .failed(failureDescription(error))
        }
        switch mode {
        case .sidecar, .mediaServer: break
        case .unavailable(let reason), .temporarilyUnavailable(let reason): return .failed(reason)
        case .checking, .localOnly: return left
        }
        switch payload.sourceSnapshot {
        case .absent:
            // 那份歌词文件已经不在了。
            if !record.embedded, !embedsNow { return .restored }
        case .unknown:
            // 只嵌进音频文件时旁边本来就没有歌词文件可核对；别的情况是没读到，连上再试。
            if !record.embedded, !embedsNow { return .failed(String(localized: "song_details_source_unavailable")) }
        case .content(let current):
            let saved = await MetadataAssetStore.shared.userLyricsChoice(forSongID: song.id)?.savedSourceFingerprint
            let isOurs = MetadataAssetStore.lyricsFingerprint(LyricsContentParser.parse(current)) == saved
                || LyricsContentParser.areContentsSemanticallyEquivalent(current, LyricsContentParser.serialize(scraped))
            guard isOurs else { return .leftInSource(String(localized: "scrape_undo_source_changed")) }
        }
        let outcome = await save(
            text: text, for: song, mode: mode, allowRemoval: text.isEmpty, structuredLines: lines,
            sourceSnapshot: payload.sourceSnapshot, cacheSnapshot: payload.cacheSnapshot,
            sourceManager: sourceManager, library: library
        )
        if let message = outcome.errorMessage { return .failed(message) }
        if let message = outcome.embeddedCopyError { return .leftInSource(message) }
        // 音乐源不让写，只存在了本机。
        return outcome.persistence == .localOnly ? left : .restored
    }
}
