import CoreSpotlight
import Foundation
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 平时的收录：只写变过的条目。
///
/// 系统索引里有什么，本机记着（清单加上 `SpotlightIndexLedger`），索引里留的记号对得上就不必把十几万条查回来比：歌只重读
/// 曲库流水里变过的，专辑、艺人流式过一遍只比名字，与记着的不同才写。以前改一首歌也要把整份曲库与系统索引逐条对一遍，
/// 四十万首的真机上近两分钟的处理器时间，退到后台的半分钟里又总做不完、下次从头再来。整份核对只留给第一次建、
/// 手动重建和系统要求重建。
extension SpotlightIndexService {
    /// 这一次要收录的内容，在主线程上取齐。
    struct ChangeRequest: Sendable {
        let inputs: SpotlightIndexInputs
        /// 歌单、优先收录的歌与各项设置；歌、专辑、艺人读曲库目录。
        let content: LibrarySnapshot
        let reader: LibraryCatalogReader
        /// 曲库里的歌多于能收录的上限。
        let exceedsSongLimit: Bool
        /// 设置页里点的「现在建立」：与系统索引整份核对。
        let isManual: Bool
    }

    typealias IndexEntry = (record: SpotlightIndexRecord, payload: IndexPayload)

    enum PayloadRetention: Sendable {
        case all
        case incrementalOnly
        case none
    }

    /// 与索引里的比过之后，要写、要拿掉的条目。
    struct ChangeRead: Sendable {
        /// 要写的条目，按写的先后。从头读（索引当作空的）时就是全部。
        let prepared: PreparedSnapshot
        // crash-pattern: allow song-id-collection-property 要从系统索引里拿掉的条目，不超过收录过的条数，写完就放
        let removed: [String]
        /// 应当收录的总数。
        let total: Int
        let cursor: LibraryCatalogChangeCursor?
        let playlists: [String: String]
        /// 收录的歌这一次是不是全部重读过。
        let readEverySong: Bool
        /// 完整扫描且开启封面时所有活着的缩略图文件名，供同步完成后回收孤儿文件。
        let referencedThumbnailFileNames: Set<String>?

        var count: Int { prepared.records.count + removed.count }
    }

    /// 写的途中怎么记账。
    struct Bookkeeping: Sendable {
        /// 全部写完之后的账。
        let finished: SpotlightIndexLedger
        /// 只改了几条：途中记在这份账里，清单不动。nil：清单整份重写。
        var underway: SpotlightIndexLedger?
    }

    /// 曲库目录正在整库重建分组，此刻的专辑、艺人不全。
    private struct RegroupingLibrary: Error {}

    /// 一次改这么多条以内，不重写清单。
    private nonisolated static let maximumLedgerBatch = 2_000

    nonisolated static func ledgerURL(besides manifestURL: URL) -> URL {
        manifestURL.deletingLastPathComponent().appendingPathComponent("index-ledger-v1.json")
    }

    /// 记不下来只是下一次多读一遍，不算这一次失败。nil：清单重写过，旧账不能再用。
    nonisolated static func save(_ ledger: SpotlightIndexLedger?, besides manifestURL: URL) {
        let url = ledgerURL(besides: manifestURL)
        do {
            if let ledger { try ledger.save(to: url) } else if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } catch { spotlightError("save ledger", error) }
    }

    nonisolated static func lossesURL(besides manifestURL: URL) -> URL {
        manifestURL.deletingLastPathComponent().appendingPathComponent("index-losses-v1.json")
    }

    /// 记号对得上的那份账。
    nonisolated static func currentLedger(besides manifestURL: URL, clientState: Data?) -> SpotlightIndexLedger? {
        SpotlightIndexLedger.load(from: ledgerURL(besides: manifestURL)).flatMap { $0.clientState == clientState ? $0 : nil }
    }

    /// 系统索引里此刻有的：清单加上之后零星改过的。`clientState` 是系统索引里留着的记号。
    nonisolated static func withLaterWrites(
        _ manifest: SpotlightIndexManifest, manifestURL: URL, clientState: Data?
    ) -> SpotlightIndexManifest {
        guard let ledger = currentLedger(besides: manifestURL, clientState: clientState) else { return manifest }
        return SpotlightIndexManifest(schemaVersion: manifest.schemaVersion, signaturesByIdentifier: ledger.contents(on: manifest),
                                      recoveryRevision: manifest.recoveryRevision)
    }

    /// 设置页核对完：本机以为写好了、系统那边其实没有或是旧的（`stale` 是曲库此刻要的与系统里不同的），记下来补写。
    nonisolated static func recordLosses(
        record: SpotlightIndexManifest?, found: [String: String], stale: Set<String>, besides manifestURL: URL
    ) {
        let record = record?.signaturesByIdentifier ?? [:]
        let losses = SpotlightIndexLosses.between(record: record, found: found)
            .union(stale.filter { record[$0].map { $0 != SpotlightIndexCheckpoint.unconfirmedSignature } ?? false })
        do { try SpotlightIndexLosses.save(losses, to: lossesURL(besides: manifestURL)) }
        catch { spotlightError("save losses", error) }
    }

    /// 要补写的、系统点名要重建的都已经在账上记成没确认写成：中断了也照账接着写，不必再从头标一遍。
    nonisolated static func settle(
        losses: Set<String>, recovery: SpotlightIndexRecoveryRequest?, journal: SpotlightIndexRecoveryJournal, besides manifestURL: URL
    ) {
        do {
            if !losses.isEmpty { try SpotlightIndexLosses.save([], to: lossesURL(besides: manifestURL)) }
            if let recovery { try journal.complete(revision: recovery.revision) }
        } catch { spotlightError("settle requests", error) }
    }

    /// 设置页开着、却还没有数（量的时候赶上在建，那一次又没做完）：重新量一次。
    func measureIfBlank() {
        guard isStatusVisible, status.coverage == nil, let library else { return }
        #if os(iOS)
        guard UIApplication.shared.applicationState != .background else { return }
        #endif
        refreshStatus(library: library)
    }

    /// 曲库正在整理，此刻量不准：设置页还开着就过一会儿再量。
    func measureAgainLater() async {
        status.finishMeasuring(nil, exceedsSongLimit: status.exceedsSongLimit)
        try? await Task.sleep(for: .seconds(3))
        if isStatusVisible, let library { refreshStatus(library: library) }
    }

    /// 这一次没做成，是因为曲库正在整理专辑与艺人（此刻的不全），过一会儿再来就行。
    func isLibrarySettling() async -> Bool {
        guard !Task.isCancelled, let library, library.isUsable, let reader = LibraryCatalogAccess.reader(for: library) else { return false }
        return await reader.spotlightContentKey() == nil
    }

    /// nil：曲库此刻答不了（没准备好、在导入，或分组重建做到一半），留到下一次。
    func changeRequest(library: MusicLibrary, isManual: Bool = false) async -> ChangeRequest? {
        self.library = library
        guard library.isUsable, let reader = LibraryCatalogAccess.reader(for: library),
              let catalog = await reader.spotlightContentKey(),
              let content = await Self.librarySnapshot(of: library) else { return nil }
        let settings = Self.contentSignature([
            "\(Self.schemaVersion).\(Self.selectionVersion).\(content.showsArtwork).\(Self.artworkRevision)",
            content.artistNameConfiguration.cacheSignature,
            String(localized: "spotlight_artist_subtitle"), String(localized: "spotlight_playlist_subtitle_format"),
        ])
        let priority = catalog.songCount > Self.maxIndexedSongs
            ? Self.contentSignature(Set(content.prioritySongIDs).sorted()) : ""
        return ChangeRequest(
            inputs: SpotlightIndexInputs(settings: settings, catalog: catalog.key, priority: priority),
            content: content, reader: reader, exceedsSongLimit: catalog.songCount > Self.maxIndexedSongs, isManual: isManual
        )
    }

    /// 只写变过的条目。nil：索引里有什么说不准（没建过、被清过、规则换了），或者该与系统索引整份核对一次了。
    nonisolated static func synchronizeChanges(
        _ request: ChangeRequest, losses: Set<String>, recovery: SpotlightIndexRecoveryRequest?, journal: SpotlightIndexRecoveryJournal,
        manifestURL: URL, thumbnailDirectoryURL: URL, status: SpotlightIndexStatus, connection: SpotlightIndexConnection
    ) async -> Bool? {
        guard canPerformIndexing else {
            await status.holdByDevice()
            return false
        }
        let answer = await fetchClientState(from: connection.index)
        if let error = answer.error {
            spotlightError("client-state fetch", error)
            return false
        }
        guard let clientState = answer.data else { return nil }
        let now = Date().timeIntervalSinceReferenceDate
        let ledger = currentLedger(besides: manifestURL, clientState: clientState)
        let owesReview = ledger?.owesReview(now: now) ?? true
        let isCurrent = !owesReview && losses.isEmpty && recovery == nil && ledger?.inputs == request.inputs
        let since = !owesReview && ledger?.inputs?.settings == request.inputs.settings ? ledger?.cursor : nil
        func staysInLedger(_ count: Int) -> Bool { count <= maximumLedgerBatch && ledger?.hasRoom(for: count) != false }

        var contents: [String: String] = [:]
        var changes = isCurrent ? ledger.map { playlistChanges(request, contents: $0.playlistContents, cursor: $0.cursor) } : nil
        if changes.map({ staysInLedger($0.count) }) != true {
            guard let manifest = loadManifest(from: manifestURL), manifest.schemaVersion == schemaVersion,
                  ledger != nil || Self.clientState(for: manifest) == clientState else { return nil }
            contents = ledger?.contents(on: manifest) ?? manifest.signaturesByIdentifier
            if let ledger, ledger.owesCheck(itemCount: contents.count, now: now) { return nil }
            // 系统那边丢了的、系统点名要重建的，都照没写成的算。要求全部重建而条目不多时，整份核对一次，连那边多出来的也清掉。
            if recovery?.allItems == true, contents.count <= SpotlightIndexLedger.maximumCheckedItems { return nil }
            recovery?.markUnconfirmed(in: &contents) { parse(uniqueIdentifier: $0) != nil }
            for identifier in losses where contents[identifier] != nil { contents[identifier] = SpotlightIndexCheckpoint.unconfirmedSignature }
            do {
                changes = try await readChanges(
                    request, contents: contents, since: since, payloadRetention: .incrementalOnly
                )
            } catch {
                note(readFailure: error)
                return false
            }
        }
        guard let changes, !Task.isCancelled else { return false }

        let finished = SpotlightIndexLedger(
            clientState: clientState, inputs: request.inputs, cursor: changes.cursor,
            songsReadAt: changes.readEverySong ? now : ledger?.songsReadAt ?? now, checkedAt: ledger?.checkedAt ?? now,
            playlists: changes.playlists
        )
        let read = contents.isEmpty ? "playlists" : "library"
        let listed = contents.isEmpty ? nil : changes.total
        func report() async {
            await status.reportUpToDate(total: listed, added: changes.playlists.count - (ledger?.playlists.count ?? 0),
                                        exceedsSongLimit: request.exceedsSongLimit)
        }
        guard changes.count > 0 else {
            var settled = ledger ?? finished
            settled.finish(as: finished)
            if settled != ledger { save(settled, besides: manifestURL) }
            settle(losses: losses, recovery: recovery, journal: journal, besides: manifestURL)
            if !request.content.showsArtwork || changes.readEverySong {
                _ = pruneOrphanedThumbnails(
                    in: thumbnailDirectoryURL,
                    showsArtwork: request.content.showsArtwork,
                    keeping: changes.referencedThumbnailFileNames
                )
            }
            await report()
            spotlightDiagnostic("nothing to write read=\(read) items=\(changes.total)")
            return true
        }
        let staged = staysInLedger(changes.count)
        spotlightDiagnostic("changes upsert=\(changes.prepared.records.count) delete=\(changes.removed.count) read=\(read) ledger=\(staged)")
        var wanted = staged ? [:] : contents
        for identifier in changes.removed { wanted[identifier] = nil }
        for record in changes.prepared.records { wanted[record.identifier] = record.signature }
        let plan = SpotlightIndexPlan(
            identifiersToUpsert: changes.prepared.records.map(\.identifier), identifiersToDelete: changes.removed,
            requiresFullRebuild: false, nextManifest: SpotlightIndexManifest(schemaVersion: schemaVersion, signaturesByIdentifier: wanted)
        )
        let previous = staged ? nil : SpotlightIndexManifest(schemaVersion: schemaVersion, signaturesByIdentifier: contents)
        var underway = staged ? ledger ?? SpotlightIndexLedger(clientState: clientState, checkedAt: now) : nil
        underway?.beginWriting(settings: request.inputs.settings)
        let written = await write(
            plan, payloads: changes.prepared.payloadsByIdentifier, over: previous, exceedsSongLimit: changes.prepared.exceedsSongLimit,
            bookkeeping: Bookkeeping(finished: finished, underway: underway), to: connection.index, manifestURL: manifestURL,
            thumbnailDirectoryURL: thumbnailDirectoryURL, status: status,
            whenRecorded: { settle(losses: losses, recovery: recovery, journal: journal, besides: manifestURL) },
            payloadResolver: changes.prepared.payloadsByIdentifier.isEmpty ? makeBatchPayloadResolver(request: request) : nil
        )
        if written {
            if !request.content.showsArtwork || changes.readEverySong {
                _ = pruneOrphanedThumbnails(
                    in: thumbnailDirectoryURL,
                    showsArtwork: request.content.showsArtwork,
                    keeping: changes.referencedThumbnailFileNames
                )
            }
            if staged { await report() }
        }
        return written
    }

    /// 从头建、与系统索引整份核对时用：只读轻量签名与缩略图集合，载荷按批懒加载，不在内存同时持有全量 Song/Album/Artist。
    nonisolated static func readEverything(_ request: ChangeRequest) async -> (prepared: PreparedSnapshot, ledger: SpotlightIndexLedger)? {
        do {
            let read = try await readChanges(request, contents: [:], since: nil, payloadRetention: .none)
            let now = Date().timeIntervalSinceReferenceDate
            return (read.prepared, SpotlightIndexLedger(
                clientState: Data(), inputs: request.inputs, cursor: read.cursor, songsReadAt: now, checkedAt: now, playlists: read.playlists
            ))
        } catch {
            note(readFailure: error)
            return nil
        }
    }

    private nonisolated static func note(readFailure error: any Error) {
        if error is RegroupingLibrary { spotlightDiagnostic("sync waits; the library is being regrouped") }
        else if !(error is CancellationError) { spotlightError("read library", error) }
    }

    // MARK: - 读

    /// 只看歌单（曲库的内容没变）。
    private nonisolated static func playlistChanges(
        _ request: ChangeRequest, contents: [String: String], cursor: LibraryCatalogChangeCursor?
    ) -> ChangeRead {
        var difference = SpotlightIndexDifference(contents: contents)
        var payloads: [String: IndexPayload] = [:]
        var playlists: [String: String] = [:]
        for playlist in request.content.playlists {
            let entry = playlistEntry(playlist)
            playlists[entry.record.identifier] = entry.record.signature
            if difference.want(entry.record) { payloads[entry.record.identifier] = entry.payload }
        }
        return ChangeRead(
            prepared: PreparedSnapshot(records: difference.changed, payloadsByIdentifier: payloads, exceedsSongLimit: false,
                                       showsArtwork: request.content.showsArtwork),
            removed: difference.removed, total: difference.total, cursor: cursor, playlists: playlists, readEverySong: false,
            referencedThumbnailFileNames: nil
        )
    }

    /// 要收录的内容与 `contents`（索引里此刻有的，条目 → 内容签名）比，读出不同的那些。
    ///
    /// 收哪些歌、有哪些专辑和艺人每次都从目录重新列一遍（只读名字，不取整首歌），所以删掉的、藏起的、停用了源的马上就能
    /// 看出来；歌的内容只重读 `cursor` 之后流水里记着变过的。`cursor` 为 nil，或者流水已经够不到那儿，收录的歌全部重读。
    /// `payloadRetention` 控制是否在本次读完时把载荷留在内存：`.incrementalOnly` 仅在游标命中增量（`touched != nil`）
    /// 时保留载荷，游标失效退回整库扫描或 `.none` 时仅产出签名与活缩略图集合，写入阶段按批懒加载。
    nonisolated static func readChanges(
        _ request: ChangeRequest, contents: [String: String], since cursor: LibraryCatalogChangeCursor?,
        payloadRetention: PayloadRetention = .all
    ) async throws -> ChangeRead {
        let content = request.content
        let artistSubtitle = String(localized: "spotlight_artist_subtitle")
        return try await request.reader.readCancellable(qos: .utility) { (catalog, cancellation) -> ChangeRead in
            // 流水的位置先取：读的途中又改过的，下一次再看。
            var position = try catalog.changeCursor()
            var touched: Set<String>?
            if let cursor, let batch = try catalog.changedSongIDs(since: cursor, limit: .max) {
                touched = Set(batch.songIDs)
                position = batch.cursor
            }
            let includePayloads: Bool = switch payloadRetention {
            case .all: true
            case .incrementalOnly: touched != nil
            case .none: false
            }
            let selection = try catalog.searchSelection(
                prioritySongIDs: content.prioritySongIDs, limit: maxIndexedSongs, check: cancellation.check
            )

            var difference = SpotlightIndexDifference(contents: contents)
            var payloads: [String: IndexPayload] = [:]
            let tracksLiveThumbnails = touched == nil && content.showsArtwork
            var liveThumbnails: Set<String>? = tracksLiveThumbnails ? [] : nil
            func noteThumbnail(_ payload: IndexPayload) {
                guard tracksLiveThumbnails else { return }
                switch payload {
                case .song(_, _, let cover?), .album(_, let cover?):
                    liveThumbnails?.insert(thumbnailFileName(for: cover))
                default:
                    break
                }
            }
            func want(_ record: SpotlightIndexRecord, _ payload: @autoclosure () -> IndexPayload) {
                let changed = difference.want(record)
                if tracksLiveThumbnails {
                    let built = payload()
                    noteThumbnail(built)
                    if includePayloads && changed { payloads[record.identifier] = built }
                } else if includePayloads && changed {
                    payloads[record.identifier] = payload()
                }
            }

            // 歌：没变过的留着，其余的要取出来。顺便记下每张专辑收录了哪一首（只有一首时）。
            var priority: [String] = []
            var rest: [String] = []
            var onlySong: [String: LibraryCatalogSearchSong] = [:]
            var sharedAlbums = Set<String>()
            for (offset, song) in selection.songs.enumerated() {
                if let albumID = song.albumID, onlySong.updateValue(song, forKey: albumID) != nil { sharedAlbums.insert(albumID) }
                if let touched, !touched.contains(song.id), difference.keep("song:" + song.id) { continue }
                if offset < selection.priorityCount { priority.append(song.id) } else { rest.append(song.id) }
            }
            // 开启封面时走一遍封面目录，避免歌曲与专辑逐条 stat 不存在的文件。
            let coverFileNames = content.showsArtwork ? availableCoverFileNames() : nil
            var coverIdentities: [String: String?] = [:]
            func readSongs(_ ids: [String]) throws {
                for start in stride(from: 0, to: ids.count, by: 500) {
                    try cancellation.check()
                    try autoreleasepool {
                        for song in try catalog.songs(ids: Array(ids[start..<min(ids.count, start + 500)]), scope: .visible) {
                            let entry = songEntry(song, content: content, availableFileNames: coverFileNames, identities: &coverIdentities)
                            want(entry.record, entry.payload)
                        }
                    }
                }
            }

            // 写的先后：先是大家常搜的歌，再是条数少的专辑、艺人、歌单，最后是其余的歌。
            try readSongs(priority)
            _ = try catalog.readingOneVersion { (read) -> Void in
                guard try !read.isRegrouping() else { throw RegroupingLibrary() }
                var seen = 0
                func checkNowAndThen() throws {
                    seen += 1
                    if seen.isMultiple(of: 512) { try cancellation.check() }
                }
                try read.forEachVisibleAlbum { album in
                    try checkNowAndThen()
                    if let song = onlySong[album.id], !sharedAlbums.contains(album.id), song.isPlayable,
                       repeatsOnlySong(albumTitle: album.title, songTitle: song.title), try read.visibleSongCount(of: album) == 1 { return }
                    let entry = albumEntry(
                        Album(id: album.id, title: album.title, artistName: album.artistName),
                        representativeSongID: album.representativeSongID,
                        representativeCoverRef: album.representativeCoverRef,
                        showsArtwork: content.showsArtwork,
                        availableFileNames: coverFileNames,
                        identities: &coverIdentities
                    )
                    want(entry.record, entry.payload)
                }
                try read.forEachVisibleArtist { id, name in
                    try checkNowAndThen()
                    let entry = artistEntry(Artist(id: id, name: name), subtitle: artistSubtitle)
                    want(entry.record, entry.payload)
                }
            }
            var playlists: [String: String] = [:]
            for playlist in content.playlists {
                let entry = playlistEntry(playlist)
                playlists[entry.record.identifier] = entry.record.signature
                want(entry.record, entry.payload)
            }
            try readSongs(rest)
            return ChangeRead(
                prepared: PreparedSnapshot(
                    records: difference.changed, payloadsByIdentifier: payloads,
                    exceedsSongLimit: selection.visibleCount > maxIndexedSongs, showsArtwork: content.showsArtwork,
                    referencedThumbnailFileNames: liveThumbnails
                ),
                removed: difference.removed, total: difference.total, cursor: position, playlists: playlists,
                readEverySong: touched == nil,
                referencedThumbnailFileNames: liveThumbnails
            )
        }
    }

    // MARK: - 一条一条的内容（两种读法共用）

    nonisolated static func songEntry(
        _ song: Song, content: LibrarySnapshot, availableFileNames: Set<String>?, identities: inout [String: String?]
    ) -> IndexEntry {
        let cover = content.showsArtwork ? coverSource(
            reference: song.coverArtFileName, songID: song.id, availableFileNames: availableFileNames, identities: &identities
        ) : nil
        let artist = song.displayArtistName(configuration: content.artistNameConfiguration)
        let signature = contentSignature([
            song.title, song.albumTitle, artist, content.artistNameConfiguration.cacheSignature, cover?.contentIdentifier,
        ])
        return (SpotlightIndexRecord(identifier: "song:" + song.id, signature: signature), .song(song, artistDisplayName: artist, cover: cover))
    }

    nonisolated static func artistEntry(_ artist: Artist, subtitle: String) -> IndexEntry {
        (SpotlightIndexRecord(identifier: "artist:" + artist.id, signature: contentSignature([artist.name, subtitle])), .artist(artist))
    }

    nonisolated static func playlistEntry(_ playlist: PlaylistSummary) -> IndexEntry {
        let subtitle = String(format: String(localized: "spotlight_playlist_subtitle_format"), playlist.songCount)
        return (SpotlightIndexRecord(identifier: "playlist:" + playlist.id, signature: contentSignature([playlist.name, subtitle])),
                .playlist(playlist))
    }

    /// 单曲专辑与它唯一的那首歌同名（不分大小写、全半角与首尾空白）：搜到歌就够了，不另列专辑。没有名字的专辑照列。
    nonisolated static func repeatsOnlySong(albumTitle: String, songTitle: String) -> Bool {
        let title = albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.compare(
            songTitle.trimmingCharacters(in: .whitespacesAndNewlines), options: [.caseInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        ) == .orderedSame
    }
}
