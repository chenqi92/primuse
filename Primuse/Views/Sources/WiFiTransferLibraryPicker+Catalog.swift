#if os(iOS) || os(macOS)
import Foundation
import Observation
import PrimuseKit

// 设备互传发送一侧的整库树在歌曲模型不在内存里时从曲库目录取(U12)。模型在内存里时照旧:按源的那份歌建
// (`visibleSongs(forSourceID:)`)、歌的行按 id 取(`unobservedVisibleSong`)。不在时每个源从目录建
// (`WiFiTransferCatalogIndex`:按批物化、只留行号与组号),源上的歌数、已勾的歌在哪些源从目录数,
// 行上的歌按可见区一批批从目录取(主线程外),不在画行时逐首点查。目录答不了时什么都不换:留着上一份,
// 还没有内容时摆转圈,不摆「没有歌」。

/// 树里一个源的歌从哪来。
enum TransferLibrarySongSource {
    /// 模型在内存里:库已经建好的那一份(同原来)。
    case snapshot((String) -> [Song])
    /// 模型不在内存里:曲库目录。
    case catalog(LibraryCatalogReader)
}

/// 一次重载要的几样:源(连同歌数)、已勾的歌在哪些源、歌从哪来、版本号。
struct TransferLibraryLoadInput {
    let sources: [TransferLibraryTreeModel.Source]
    let selectedSources: Set<String>
    let songs: TransferLibrarySongSource
    let version: SongListSnapshotVersion
}

@MainActor
enum TransferLibraryLoad {
    /// 树从目录取时版本号里的标记(内存那一份的令牌是库给的 UUID,两边不会撞上)。
    private static let catalogMarker = UUID()
    /// 目录变了之后再等多久才重建(扫描时目录一秒变几次;从目录建一个源要整源走一遍)。
    static let catalogQuietPeriod: Duration = .seconds(1)

    /// 模型在内存里时同原来(`visibleSongCollectionRevision` + `songReplacementToken`);不在时跟着这些源在目录里的令牌。
    static func version(_ library: MusicLibrary, sourceIDs: [String]) -> SongListSnapshotVersion {
        guard !library.isReady, let revisions = library.catalogHost?.revisions else {
            return .init(collectionRevision: library.visibleSongCollectionRevision, replacementToken: library.songReplacementToken)
        }
        var hasher = Hasher()
        hasher.combine(revisions.isReadable)
        for id in sourceIDs { hasher.combine(revisions.token(forSourceID: id)) }
        return .init(collectionRevision: hasher.finalize(), replacementToken: catalogMarker)
    }

    static func readsTheCatalog(_ version: SongListSnapshotVersion) -> Bool {
        version.replacementToken == catalogMarker
    }

    /// 这一次重载要的;nil = 此刻答不了(模型不在内存里、目录也读不了或读失败),树照旧不动。
    static func input(
        library: MusicLibrary, sources: [MusicSource], selected: Set<String>
    ) async -> TransferLibraryLoadInput? {
        let version = version(library, sourceIDs: sources.map(\.id))
        if !readsTheCatalog(version) {
            return TransferLibraryLoadInput(
                sources: sources.map {
                    .init(id: $0.id, name: $0.name, type: $0.type, count: library.visibleSongCount(forSourceID: $0.id))
                },
                selectedSources: Set(selected.compactMap { library.unobservedVisibleSong(id: $0)?.sourceID }),
                // crash-pattern: allow legacy-library-api 只在模型在内存里时(原来的读法,从选歌树挪过来)
                songs: .snapshot { library.visibleSongs(forSourceID: $0) },
                version: version
            )
        }
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            let (counts, selectedSources) = try await reader.read { catalog in
                (try catalog.songCountsBySource(.visible), try catalog.sourceIDs(ofSongIDs: selected, inScope: .visible))
            }
            return TransferLibraryLoadInput(
                sources: sources.map { .init(id: $0.id, name: $0.name, type: $0.type, count: counts[$0.id] ?? 0) },
                selectedSources: selectedSources,
                songs: .catalog(reader),
                version: version
            )
        } catch {
            plog("📡 Transfer library from the catalog failed: \(error)")
            return nil
        }
    }

    /// 从目录建一个源(主线程外;取消时停下)。
    nonisolated static func catalogIndex(
        reader: LibraryCatalogReader, sourceID: String, sourceType: MusicSourceType, query: String, selected: Set<String>
    ) async throws -> WiFiTransferCatalogIndex {
        try await reader.readCancellable { catalog, cancellation in
            try WiFiTransferCatalogIndex.build(
                sourceID: sourceID, sourceType: sourceType, query: query, selected: selected,
                catalog: catalog, isCancelled: { cancellation.isCancelled }
            )
        }
    }
}

/// 树从目录取时行上的歌:可见区要的那几首一批从目录取(主线程外),至多留 `limit` 首,先放进来的先丢。
/// 还没取到的行先不画内容,取到了 `revision` 变、行重画。
@MainActor
@Observable
final class TransferTreeRowSongs {
    private(set) var revision = 0
    // crash-pattern: allow library-array-property 至多 `limit`(1,000)首:可见区附近的行,先放进来的先丢
    @ObservationIgnored private var songs: [String: Song] = [:]
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var wanted: Set<String> = []
    @ObservationIgnored private var requested: Set<String> = []
    @ObservationIgnored private var flush: Task<Void, Never>?
    @ObservationIgnored private var reader: LibraryCatalogReader?
    @ObservationIgnored private var generation = 0

    init() {}
}

extension TransferTreeRowSongs {
    static let limit = 1_000

    /// 换了一份树(重载、目录变了):留着的歌作废。
    func reset(reader: LibraryCatalogReader?) {
        self.reader = reader
        generation &+= 1
        songs = [:]
        order = []
        wanted = []
        requested = []
        flush?.cancel()
        flush = nil
    }

    /// 行上的歌;还没取到时 nil,并排进下一批。
    func song(id: String) -> Song? {
        _ = revision
        if let song = songs[id] { return song }
        guard reader != nil, !requested.contains(id) else { return nil }
        wanted.insert(id)
        scheduleFlush()
        return nil
    }

    private func scheduleFlush() {
        guard flush == nil else { return }
        flush = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            let ids = Array(self.wanted)
            self.wanted = []
            self.requested.formUnion(ids)
            let generation = self.generation
            self.flush = nil
            guard let reader = self.reader, !ids.isEmpty else { return }
            let fetched = try? await reader.read { try $0.songs(ids: ids, scope: .visible) }
            guard generation == self.generation else { return }
            self.requested.subtract(ids)
            guard let fetched else { return }
            for song in fetched where self.songs.updateValue(song, forKey: song.id) == nil {
                self.order.append(song.id)
            }
            if self.order.count > Self.limit {
                let dropped = self.order.prefix(self.order.count - Self.limit)
                for id in dropped { self.songs.removeValue(forKey: id) }
                self.order.removeFirst(dropped.count)
            }
            self.revision &+= 1
        }
    }
}

extension TransferLibraryTreeModel {
    /// 行上的歌:模型在内存里同原来按 id 取,从目录取时用可见区那一批(`TransferTreeRowSongs`)。
    func rowSong(id: String, library: MusicLibrary) -> Song? {
        readsTheCatalog ? rowSongs.song(id: id) : library.unobservedVisibleSong(id: id)
    }

    var readsTheCatalog: Bool {
        if case .catalog = songSource { return true }
        return false
    }
}
#endif
