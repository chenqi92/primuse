import PrimuseKit
import SwiftUI

/// 「撤销刮削」：把一次单曲刮削改过的标签、封面、歌词放回刮削之前，写进音乐源的也一起改回。
///
/// 和刮削保存排在同一条队里，用同一张进度卡片。只动现在还是刮削写进去那份的部分，刮削之后又改过的保持不变；
/// 音乐源里的文件动手之前先核对，不是刮削写的那份就不碰。本机先改回来，音乐源连不上时存档留着，再点一次接着写。
extension ScrapeWritebackCenter {
    struct UndoWrite {
        let song: Song
        let library: MusicLibrary
        let sourceManager: SourceManager
        let sourcesStore: SourcesStore
        let onApplied: @MainActor (Song) -> Void
    }

    func startUndo(_ write: UndoWrite, store: ScrapeUndoStore? = nil) {
        let store = store ?? ScrapeUndoStore.shared
        let record = store.records[write.song.id]
        var steps: [Step] = []
        if record?.lyrics != nil { steps.append(Step(kind: .lyrics, state: .waiting)) }
        if record?.cover != nil { steps.append(Step(kind: .cover, state: .waiting)) }
        if record?.tags.isEmpty != true { steps.append(Step(kind: .metadata, state: .waiting)) }
        if record?.wroteSource == true { steps.append(Step(kind: .source, state: .waiting)) }
        enqueue(Job(kind: .undo, song: write.song, steps: steps)) { [weak self] jobID in
            await self?.runUndo(jobID: jobID, write: write, store: store)
        }
    }

    private func runUndo(jobID: UUID, write: UndoWrite, store: ScrapeUndoStore) async {
        defer { finish(jobID) }
        guard !Task.isCancelled else { return }
        await store.prepare()
        let library = write.library
        let songID = write.song.id
        guard let record = store.records[songID], let opened = library.storedSong(id: songID) else {
            update(jobID) { $0.steps = [Step(kind: .metadata, state: .failed(String(localized: "scrape_undo_unavailable")))] }
            return
        }
        var unfinished = ScrapeUndoPolicy.Unfinished()

        if let lyrics = record.lyrics {
            setState(.running, for: .lyrics, in: jobID)
            let outcome = await LyricsWriteback.undoScrape(
                lyrics, for: opened, store: store, sourceManager: write.sourceManager,
                sourcesStore: write.sourcesStore, library: library
            )
            switch outcome {
            case .restored: setState(.done, for: .lyrics, in: jobID)
            case .kept: setState(.unchanged, for: .lyrics, in: jobID, detail: String(localized: "scrape_undo_state_kept"))
            case .leftInSource(let reason): setState(.partial(reason), for: .lyrics, in: jobID)
            case .failed(let reason):
                unfinished.lyrics = true
                setState(.failed(reason), for: .lyrics, in: jobID)
            }
        }

        library.flushPendingAssetReferencePatches()
        let current = library.storedSong(id: songID) ?? opened
        let plan = ScrapeUndoPolicy.plan(record, fields: current.scrapeFields, coverReference: current.coverArtFileName,
                                         editedAt: current.userMetadataEditedAt)
        let (restored, coverIsMissing) = await applyUndo(record, plan: plan, to: current, library: library, store: store)
        if record.cover != nil {
            if !plan.restoresCover {
                setState(.unchanged, for: .cover, in: jobID, detail: String(localized: "scrape_undo_state_kept"))
            } else if coverIsMissing {
                setState(.partial(String(localized: "scrape_undo_cover_missing")), for: .cover, in: jobID)
            } else {
                setState(.done, for: .cover, in: jobID)
            }
        }
        if plan.restoredTags.isEmpty, !plan.keptTags.isEmpty {
            setState(.unchanged, for: .metadata, in: jobID, detail: String(localized: "scrape_undo_state_kept"))
        } else {
            setState(.done, for: .metadata, in: jobID)
        }
        update(jobID) { $0.song = restored }
        write.onApplied(restored)

        if record.wroteSource {
            setState(.running, for: .source, in: jobID)
            let source = await undoInSource(record, plan: plan, write: write, store: store)
            unfinished.audioFile = source.unfinished.audioFile
            unfinished.coverFile = source.unfinished.coverFile
            unfinished.server = source.unfinished.server
            if !source.failures.isEmpty {
                setState(.failed(source.failures.joined(separator: "\n")), for: .source, in: jobID)
            } else if !source.notes.isEmpty {
                setState(.partial(source.notes.joined(separator: "\n")), for: .source, in: jobID)
            } else {
                setState(.done, for: .source, in: jobID)
            }
        }
        let final = library.storedSong(id: songID) ?? restored
        store.replace(
            ScrapeUndoPolicy.remaining(record, plan: plan, unfinished: unfinished,
                                       coverReference: final.coverArtFileName, editedAt: final.userMetadataEditedAt),
            forSongID: songID
        )
        plog("Scrape undo: song=\(songID.prefix(12)) tags=\(plan.restoredTags.count)/\(record.tags.count) cover=\(plan.restoresCover) unfinished=\(!unfinished.isEmpty)")
    }

    // MARK: - 资料库

    private func applyUndo(
        _ record: ScrapeUndoRecord, plan: ScrapeUndoPlan, to current: Song, library: MusicLibrary, store: ScrapeUndoStore
    ) async -> (song: Song, coverIsMissing: Bool) {
        guard !plan.restoredTags.isEmpty || plan.restoresCover else { return (current, false) }
        let songID = current.id
        var restored = current
        restored.applyScrapeFields(plan.fields)
        if plan.restoredTags.contains(.albumArtist) { restored.sourceAlbumArtistNames = record.sourceAlbumArtistNamesBefore }
        var coverIsMissing = false
        if plan.restoresCover, let cover = record.cover {
            let image = await store.data(named: cover.imageBefore)
            let outcome = await MetadataAssetStore.shared.restoreCoverBeforeScrape(cover, image: image, songID: songID)
            restored.coverArtFileName = outcome.reference
            coverIsMissing = outcome.isMissing
        }
        let edits = SongTagEditStore.shared
        switch plan.marker {
        case .restore(let marker):
            // 刮削之前没有手动改过：各设备上同步的这次改动一起作废。只撤掉标记的话，下次对账会把刮到的值又套回来。
            if marker == nil { edits.recordRestore(songIDs: [songID]) }
            restored.userMetadataEditedAt = marker
        case .edited:
            restored.userMetadataEditedAt = Date()
        }
        library.replaceSong(restored)
        for reference in [songID, current.coverArtFileName, restored.coverArtFileName].compactMap({ $0 }) {
            CachedArtworkView.invalidateCache(for: reference)
        }
        // 还有别的手动改动要留着时不能整条作废：原来那张本机的图当成用户选的传给别的设备。
        if restored.userMetadataEditedAt != nil, plan.restoresCover,
           let reference = restored.coverArtFileName, MetadataAssetStore.isLocalCoverFileName(reference) {
            edits.recordUserChosenCovers(songIDs: [songID])
        }
        return (library.storedSong(id: songID) ?? restored, coverIsMissing)
    }

    // MARK: - 音乐源

    private struct SourceUndo {
        var unfinished = ScrapeUndoPolicy.Unfinished()
        /// 这次没写成，可以再试。
        var failures: [String] = []
        /// 没动，再试也一样。
        var notes: [String] = []

        mutating func note(_ text: String) {
            if !notes.contains(text) { notes.append(text) }
        }
    }

    private func undoInSource(
        _ record: ScrapeUndoRecord, plan: ScrapeUndoPlan, write: UndoWrite, store: ScrapeUndoStore
    ) async -> SourceUndo {
        var result = SourceUndo()
        // 音频文件换过之后身份、有的网盘连路径都会变，封面文件要跟着新的那一行走，所以排在前面。
        await undoAudioFile(record, plan: plan, write: write, store: store, into: &result)
        await undoCoverFile(record, plan: plan, write: write, store: store, into: &result)
        await undoServer(record, plan: plan, write: write, store: store, into: &result)
        return result
    }

    /// 音频文件里的标签和内嵌封面：写回文件自己原来的值。
    private func undoAudioFile(
        _ record: ScrapeUndoRecord, plan: ScrapeUndoPlan, write: UndoWrite, store: ScrapeUndoStore, into result: inout SourceUndo
    ) async {
        guard let file = record.audioFile, let row = write.library.storedSong(id: record.songID) else { return }
        var cover: Data?
        if file.wroteCover, plan.restoresCover {
            cover = await store.data(named: file.coverBefore)
            // 文件里原来没有封面：写进去的这张没有去掉的办法。
            if cover == nil { result.note(String(localized: "scrape_undo_source_left")) }
        }
        var scraped = row.scrapeFields
        var before = row.scrapeFields
        for field in file.fields.intersection(plan.restoredTags) {
            ScrapeUndoPolicy.copy(field, from: record.written, to: &scraped)
            // 文件里原来没写歌名：资料库里的是按文件名取的，照它写回去，写不出空的歌名。
            if field == .title, file.tagsBefore.title.isEmpty { continue }
            ScrapeUndoPolicy.copy(field, from: file.tagsBefore, to: &before)
        }
        var original = row
        original.applyScrapeFields(scraped)
        var updated = row
        updated.applyScrapeFields(before)
        guard cover != nil || !TagMetadataWritebackField.changedFields(from: original, to: updated, includesCover: false).isEmpty else { return }
        guard await write.sourceManager.tagMetadataPersistenceMode(for: row) == .embedded else {
            result.note(String(localized: "scrape_undo_source_left"))
            return
        }
        do {
            let report = try await write.sourceManager.writeTagMetadata(original: original, updated: updated, coverData: cover)
            if report.remoteMutationOccurred, var latest = write.library.storedSong(id: record.songID) {
                latest.filePath = report.updatedSong.filePath
                latest.fileSize = report.updatedSong.fileSize
                latest.lastModified = report.updatedSong.lastModified
                latest.revision = report.updatedSong.revision
                write.library.replaceSong(latest)
            }
            if let message = report.issueMessage {
                result.failures.append(message)
                result.unfinished.audioFile = true
            }
        } catch {
            result.failures.append(SourceErrorPresentation.userFacingDescription(error))
            result.unfinished.audioFile = true
        }
    }

    /// 歌旁边的封面文件。留着不管的话，下次扫描会优先用它，刮错的封面又回来了。
    private func undoCoverFile(
        _ record: ScrapeUndoRecord, plan: ScrapeUndoPlan, write: UndoWrite, store: ScrapeUndoStore, into result: inout SourceUndo
    ) async {
        guard plan.restoresCover, let copy = record.cover?.file, !copy.isUntouched,
              let row = write.library.storedSong(id: record.songID) else { return }
        var stored: Data?
        if case .replaced(let name, _) = copy { stored = await store.data(named: name) }
        let previous = stored
        let sourceManager = write.sourceManager
        do {
            let outcome = try await AsyncOperationTimeout.run(seconds: Self.sidecarWriteTimeout()) {
                let connector = try await sourceManager.sidecarWriteConnector(for: row)
                return await SidecarWriteService.shared.undoCoverFile(copy, previous: previous, for: row, using: connector)
            }
            switch outcome {
            case .restored:
                if let path = MusicScraperService.sidecarReferencePath(for: row, suffix: "-cover.jpg") {
                    await sourceManager.invalidateReadCachesAfterSidecarWrite(for: row, paths: [path])
                }
            case .leftAlone:
                result.note(String(localized: "scrape_undo_source_changed"))
            case .failed(let message):
                result.failures.append(message)
                result.unfinished.coverFile = true
            }
        } catch {
            result.failures.append(SourceErrorPresentation.userFacingDescription(error))
            result.unfinished.coverFile = true
        }
    }

    /// 媒体服务器上的标签和封面。
    private func undoServer(
        _ record: ScrapeUndoRecord, plan: ScrapeUndoPlan, write: UndoWrite, store: ScrapeUndoStore, into result: inout SourceUndo
    ) async {
        guard let row = write.library.storedSong(id: record.songID) else { return }
        var cover: Data?
        if plan.restoresCover, record.cover?.wroteServer == true {
            cover = await store.data(named: record.cover?.imageBefore)
            if cover == nil { result.note(String(localized: "scrape_undo_source_left")) }
        }
        var scraped = row.scrapeFields
        if record.wroteServerTags {
            for field in plan.restoredTags { ScrapeUndoPolicy.copy(field, from: record.written, to: &scraped) }
        }
        var changed = row
        changed.applyScrapeFields(scraped)
        let original = changed
        let fields = TagMetadataWritebackField.changedFields(from: original, to: row, includesCover: cover != nil)
        guard !fields.isEmpty else { return }
        let sourceManager = write.sourceManager
        let request = ScrapeMediaServerWriteback(
            sourceType: await sourceManager.source(withID: row.sourceID)?.type, fields: fields, cover: cover
        )
        let failure = await request.write { payload in
            await sourceManager.writeScrapedMetadataToMediaServer(original: original, updated: row, coverData: payload, lyricsLines: nil)
        }
        if let failure {
            result.failures.append(failure)
            result.unfinished.server = true
        }
    }
}

// MARK: - 入口

/// 撤销之前问一句。会动到音乐源里的文件，所以说清楚哪些会变、哪些不会。
struct ScrapeUndoConfirmation: ViewModifier {
    @Binding var isPresented: Bool
    let song: Song
    let onStarted: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore

    func body(content: Content) -> some View {
        content.alert("scrape_undo", isPresented: $isPresented) {
            Button("cancel", role: .cancel) {}
            Button("scrape_undo", role: .destructive) {
                let player = player
                ScrapeWritebackCenter.shared.startUndo(.init(
                    song: song, library: library, sourceManager: sourceManager, sourcesStore: sourcesStore,
                    onApplied: { restored in
                        player.syncSongMetadata(restored)
                        if player.currentSong?.id == restored.id { player.forceRefreshNowPlayingArtwork() }
                    }
                ))
                onStarted()
            }
        } message: {
            Text("scrape_undo_confirm_message")
        }
    }
}

extension View {
    func scrapeUndoConfirmation(
        isPresented: Binding<Bool>, song: Song, onStarted: @escaping () -> Void = {}
    ) -> some View {
        modifier(ScrapeUndoConfirmation(isPresented: isPresented, song: song, onStarted: onStarted))
    }
}
