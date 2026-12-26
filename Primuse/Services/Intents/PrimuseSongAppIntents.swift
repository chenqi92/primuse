#if os(iOS)
import AppIntents
import Foundation
import ImageIO
import os
import PrimuseKit
import UniformTypeIdentifiers

@MainActor
final class SiriSongSuggestionCache {
    struct Inputs: Equatable, Sendable {
        let libraryRevision: UInt64
        let replacementToken: UUID
        let visibleRevision: Int
        let priorityIDs: [String]
        let limit: Int
    }

    typealias Select = @Sendable ([Song], [String], Int) async -> [Song]
    private let select: Select
    private var cached: (inputs: Inputs, songs: [Song])?
    private var pending: (inputs: Inputs, token: UUID, task: Task<[Song]?, Never>)?

    init(select: @escaping Select = { SiriSongCatalog.shortcuts(from: $0, priorityIDs: $1, limit: $2) }) {
        self.select = select
    }

    func songs(for inputs: Inputs, from songs: [Song]) async -> [Song]? {
        let select = select
        return await self.songs(for: inputs) { await select(songs, inputs.priorityIDs, inputs.limit) }
    }

    /// 同 `songs(for:from:)`,但挑选由调用方给(曲库目录上流式挑,不交整库数组)。同一份输入只挑一次,
    /// 共用、作废的规则不变;`selecting` 在主线程外执行。它返回 nil 表示这一次曲库答不了:不记进缓存
    /// (查不到不是「一首都没有」),等着这一次的调用方都拿到 nil。
    func songs(for inputs: Inputs, selecting: @escaping @Sendable () async -> [Song]?) async -> [Song]? {
        guard !Task.isCancelled else { return nil }
        if let cached, cached.inputs == inputs { return cached.songs }
        if pending?.inputs != inputs {
            pending?.task.cancel()
            cached = nil
            pending = (inputs, UUID(), Task.detached(priority: .utility) {
                let job = HeavyJobLedger.begin("siri.songs")
                defer { HeavyJobLedger.end(job) }
                return await selecting()
            })
        }
        guard let request = pending else { return nil }
        // One cancelled system query must not cancel work shared by other callers.
        let selected = await request.task.value
        if pending?.token == request.token {
            pending = nil
            if let selected {
                cached = (inputs, selected)
                plog("Siri song shortcuts: selected=\(selected.count) budget=\(inputs.limit)")
            }
        }
        guard !Task.isCancelled, cached?.inputs == inputs else { return nil }
        return cached?.songs
    }
}

extension SiriSongSuggestionCache {
    /// 挑完一轮输入已经变了(曲库还在动)时隔多久再看:第 n 次等 2ⁿ 秒,最多 30 秒。
    nonisolated static func quietWait(afterUnsettledRounds rounds: Int) -> Duration {
        .seconds(min(30, 1 << min(max(rounds, 1), 5)))
    }

    /// 在曲库目录的一个版本上挑(`SiriSongCatalog.shortcuts(in:…)`:优先的按 id 找,其余按加入时间从新到旧读几列,找够就停,
    /// 只解码挑中的那几首)。读失败记在 `unanswered` 上并返回 nil:这一轮答不了。
    nonisolated static func selectFromTheCatalog(
        _ reader: LibraryCatalogReader, inputs: Inputs, unanswered: SiriSongSelectionFailure
    ) async -> [Song]? {
        do {
            return try await reader.read { catalog in
                try catalog.readingOneVersion { read in
                    try SiriSongCatalog.shortcuts(in: read, priorityIDs: inputs.priorityIDs, limit: inputs.limit)
                }.value
            }
        } catch {
            plog("Siri song shortcuts: catalog read failed (\(error)); skipping this round")
            unanswered.mark()
            return nil
        }
    }
}

/// 调用方自己那一次挑选里「曲库答不了」的记号(挑选在主线程外跑):拿到 nil 时凭它分清是答不了,还是被别的
/// 请求顶掉了要重挑。几份拷贝共用同一把锁。
struct SiriSongSelectionFailure: Sendable {
    private let marked = OSAllocatedUnfairLock(initialState: false)

    var isMarked: Bool { marked.withLock { $0 } }

    func mark() {
        marked.withLock { $0 = true }
    }
}

actor PrimuseSongEntityCache {
    struct Input: Sendable {
        let song: Song
        let artist: String?
    }

    private struct Key: Equatable {
        let title: String
        let artist: String?
        let album: String?
        let duration: UInt64
        let coverReference: String?
        let coverIdentity: String?
        let showsArtwork: Bool

        func hasSameArtwork(as other: Self) -> Bool {
            showsArtwork == other.showsArtwork && coverReference == other.coverReference
                && coverIdentity == other.coverIdentity
        }
    }

    private struct Entry {
        let key: Key
        let entity: PrimuseLibrarySongEntity
        var lastUsed: UInt64
    }

    static let shared = PrimuseSongEntityCache()
    private let capacity: Int
    private let coverIdentity: @Sendable (Song) -> String?
    private let coverData: @Sendable (Song) -> Data?
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    init(capacity: Int = 1_024,
         coverIdentity: @escaping @Sendable (Song) -> String? = {
             MetadataAssetStore.shared.readableDisplayCoverIdentity(songID: $0.id, reference: $0.coverArtFileName, sourceID: $0.sourceID)
         },
         coverData: @escaping @Sendable (Song) -> Data? = {
             MetadataAssetStore.shared.displayCoverData(songID: $0.id, reference: $0.coverArtFileName, sourceID: $0.sourceID)
         }) {
        self.capacity = max(1, capacity)
        self.coverIdentity = coverIdentity
        self.coverData = coverData
    }

    // No suspension between lookup and insertion: simultaneous system queries
    // reuse each thumbnail, including a cached absence of artwork.
    func entities(for inputs: [Input], showsArtwork: Bool) -> [PrimuseLibrarySongEntity] {
        var result: [PrimuseLibrarySongEntity] = []
        for input in inputs {
            guard !Task.isCancelled else { return [] }
            let entity = autoreleasepool {
                let song = input.song
                let key = Key(title: song.title, artist: input.artist, album: song.albumTitle,
                              duration: song.duration.bitPattern, coverReference: song.coverArtFileName,
                              coverIdentity: showsArtwork ? coverIdentity(song) : nil, showsArtwork: showsArtwork)
                clock &+= 1
                if var entry = entries[song.id], entry.key == key {
                    entry.lastUsed = clock
                    entries[song.id] = entry
                    return entry.entity
                }
                let entity: PrimuseLibrarySongEntity
                if let entry = entries[song.id], entry.key.hasSameArtwork(as: key) {
                    entity = PrimuseLibrarySongEntity(song, artistDisplayName: input.artist,
                                                     artworkData: entry.entity.artworkData)
                } else {
                    entity = PrimuseLibrarySongEntity(song, artistDisplayName: input.artist,
                        coverData: showsArtwork ? coverData(song) : nil, showsArtwork: showsArtwork)
                }
                entries[song.id] = Entry(key: key, entity: entity, lastUsed: clock)
                if entries.count > capacity,
                   let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                    entries.removeValue(forKey: oldest)
                }
                return entity
            }
            result.append(entity)
        }
        return result
    }
}

struct PrimuseLibrarySongEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Song")
    static let defaultQuery = PrimuseLibrarySongQuery()
    let id: String
    let title: String
    let subtitle: String
    let artworkData: Data?

    init(_ song: Song, artistDisplayName: String?, coverData: Data?, showsArtwork: Bool) {
        self.init(song, artistDisplayName: artistDisplayName,
                  artworkData: showsArtwork ? Self.thumbnail(coverData) : nil)
    }

    fileprivate init(_ song: Song, artistDisplayName: String?, artworkData: Data?) {
        id = song.id
        title = song.title
        let details = [artistDisplayName, song.albumTitle]
            .compactMap { SiriRadioStationCatalog.safeDisplayName($0) }
            .joined(separator: " — ")
        subtitle = [details.isEmpty ? nil : details,
                    song.duration.isFinite && song.duration > 0 ? song.duration.formattedDuration : nil]
            .compactMap { $0 }.joined(separator: " · ")
        self.artworkData = artworkData
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: subtitle.isEmpty ? nil : "\(subtitle)",
                              image: artworkData.map { .init(data: $0, isTemplate: false) }
                                ?? .init(systemName: "music.note"))
    }

    @MainActor
    static func entities(for songs: [Song]) async -> [Self] {
        let inputs = songs.map { PrimuseSongEntityCache.Input(
            song: $0, artist: AppServices.shared.musicLibrary.artistDisplayName(for: $0)
        ) }
        let showsArtwork = SpotlightIndexService.showsArtwork
        return await PrimuseSongEntityCache.shared.entities(for: inputs, showsArtwork: showsArtwork)
    }

    private static func thumbnail(_ data: Data?) -> Data? {
        guard let data, data.count <= 32 * 1024 * 1024,
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(data),
              let source = CGImageSourceCreateWithData(data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: 128,
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

struct PrimuseLibrarySongQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [PrimuseLibrarySongEntity] {
        let songs = await Self.playableSongs(forIdentifiers: identifiers, in: AppServices.shared.musicLibrary)
        return await PrimuseLibrarySongEntity.entities(for: songs)
    }

    /// 系统按 id 要歌(换歌时、快捷指令列表):等的是「可用」,按 id 从目录取、再问按 id 读的接口,不要歌曲模型在内存里
    /// (6c:设备上播放中换歌时系统来要,以前等「就绪」会把放掉的模型在后台装回来)。
    @MainActor
    static func playableSongs(forIdentifiers identifiers: [String], in library: MusicLibrary) async -> [Song] {
        guard await library.whenUsable(timeout: .seconds(8)) else { return [] }
        var resolved: [Song]?
        if let reader = LibraryCatalogAccess.reader(for: library) {
            // 曲库目录可读时按 id 从目录取,保持请求的顺序。
            do {
                let fromCatalog = try await reader.songsChunked(ids: identifiers, scope: .visible)
                // 目录跟写内存有一小段滞后:目录里还没有的(刚加进来的歌)再问内存模型。
                let byID = Dictionary(fromCatalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                resolved = identifiers.compactMap { byID[$0] ?? library.visibleSong(id: $0) }
            } catch {
                plog("Siri song entities: catalog lookup failed, using in-memory library: \(error.localizedDescription)")
            }
        }
        return (resolved ?? identifiers.compactMap { library.visibleSong(id: $0) })
            .filter { $0.isPlayable && SiriRadioStationCatalog.safeDisplayName($0.title) != nil }
    }

    @MainActor
    func entities(matching string: String) async throws -> [PrimuseLibrarySongEntity] {
        let songs = await Self.songs(matching: string, in: AppServices.shared.musicLibrary)
        return await PrimuseLibrarySongEntity.entities(for: songs)
    }

    /// 用户说出的歌名对上的歌(Siri、快捷指令按名字找):等曲库可用后从曲库目录流式挑出可能命中的候选。
    @MainActor
    static func songs(matching string: String, in library: MusicLibrary) async -> [Song] {
        guard await library.whenUsable(timeout: .seconds(8)) else { return [] }
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let searchQuery = SiriMediaSearchQuery(kind: .song, mediaName: query)
        let musicPool = await SiriLibrarySongs.candidates(for: searchQuery, in: .music, library: library)
        let spokenWordPool = await SiriLibrarySongs.candidates(for: searchQuery, in: .spokenWord, library: library)
        let match = SiriMediaSearchResolver.resolvePreferringMusic(
            query: searchQuery,
            musicCandidates: musicPool,
            spokenWordCandidates: spokenWordPool
        )
        return (match?.candidates ?? []).filter {
            SiriRadioStationCatalog.safeDisplayName($0.title) != nil
        }
    }

    @MainActor
    func suggestedEntities() async throws -> [PrimuseLibrarySongEntity] {
        let services = AppServices.shared
        let songs = await services.siriSongShortcutSuggestions()
        let entities = try await entities(for: songs.map(\.id))
        plog("Siri song shortcut suggestions: count=\(entities.count)")
        return entities
    }
}

struct PrimusePlayLibrarySongIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Song"
    static var openAppWhenRun: Bool { true }
    @Parameter(title: "Song", requestValueDialog: IntentDialog("Which song? Tell Siri the song title."))
    var song: PrimuseLibrarySongEntity
    static var parameterSummary: some ParameterSummary { Summary("Play \(\.$song)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard await SystemActivityRouter.shared.openSong(id: song.id, route: "AppShortcut") else {
            throw UnavailableSong()
        }
        return .result()
    }

    private struct UnavailableSong: LocalizedError {
        var errorDescription: String? { String(localized: "No matching song in your library.") }
    }
}
#endif
