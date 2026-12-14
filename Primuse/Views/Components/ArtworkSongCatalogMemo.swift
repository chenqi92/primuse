import CoreGraphics
import Foundation
import PrimuseKit

/// 卡片「借哪一首歌的封面」这一问的答案:`unknown` 是目录此刻答不了(读失败、还没可读),不是「名下没有歌」;
/// `known(nil)` 才是问明白了、名下没有能借的歌。调用方对 `unknown` 保留手上已有的,不清掉。
enum ArtworkSongAnswer {
    case unknown
    case known(Song?)
}

/// 专辑、艺人卡片「借哪一首歌的封面」(S3,6c 单元 4 U4a;L2-U3):歌曲模型已经不在内存里,
/// 卡片在 `body` 里不再同步读目录(那会在主线程上排连接池),而是从这里问:
/// - `seededSong`:同步、只看这里已经记着的答案(`body` 里用),按 id 取歌走按 id 读专用的那条连接和行缓存,不排连接池;
/// - `resolvedSong` / `alternateSong`:异步,读在主线程外(`LibraryCatalogReader`),`.task(id:)` 里用。
/// 答案按「所有者 + 它自己的封面令牌版本(`revision`)」记:令牌变了(曲库里的歌变了:刮削、改标签、来了新歌)
/// 异步那一问不再认旧版本的答案,重新问;同步那一问仍先给旧答案(卡片滚回来不闪占位图),新答案到了再换。
/// 再加「这一次放掉」的代(`songMutationGenerationForMaintenance`)与曲库身份,有上限。
/// 读失败不记,下次再问。只是缓存,不观察:卡片把答案放进自己的状态。
@MainActor
final class ArtworkSongCatalogMemo {
    static let shared = ArtworkSongCatalogMemo()
    static let capacity = 512

    private struct Entry {
        /// 问的时候卡片的令牌版本;nil:提问方不跟踪版本(车机、小组件、详情页),它们接受任何版本的答案。
        let revision: Int?
        let songID: String?
    }

    private var generation: Int?
    /// 记的是哪一个曲库的答案(一个进程里可能有几个曲库,测试里就是):换了曲库与换代一样清掉,不拿别的曲库的答案来用。
    private var libraryIdentity: ObjectIdentifier?
    private var answers: [String: Entry] = [:]
    private var inFlight: [String: Task<String??, Never>] = [:]

    init() {}

    var entryCount: Int { answers.count }

    enum Owner: Hashable {
        case album(String)
        case artist(String)

        var key: String {
            switch self {
            case .album(let id): "album#\(id)"
            case .artist(let id): "artist#\(id)"
            }
        }

        var lookupKey: MusicLibrary.ArtworkLookupKey {
            switch self {
            case .album(let id): .album(id)
            case .artist(let id): .artist(id)
            }
        }
    }

    /// 记着的歌曲 id。`revision` 给了就只认同一版本的答案;不给就认任何版本(只问「有没有记过」的调用方)。
    func cachedSongID(for owner: Owner, revision: Int? = nil, library: MusicLibrary) -> String? {
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library),
              let entry = answers[owner.key],
              revision == nil || entry.revision == revision else { return nil }
        return entry.songID
    }

    /// 卡片 `body` 里用的同步答案:只看这里记着的(哪一版的都算,新一版的答案由 `.task` 去问),没有记过就是 nil,不读目录。
    /// 取歌走 `unobservedVisibleSong(id:)`:待写登记、行缓存,缺了才走按 id 读专用的那一条连接(`pointRead`),不排连接池。
    func seededSong(for owner: Owner, library: MusicLibrary) -> Song? {
        guard let songID = cachedSongID(for: owner, library: library) else { return nil }
        return library.unobservedVisibleSong(id: songID)
    }

    /// 卡片的 `.task` 用:按这一问把借的那首(和读不出封面后要换的那首)问来,交回卡片的新状态。
    /// nil:不用动 —— 任务被取消了(卡片换了所有者、版本,旧一问的结果不交出去),或答案和手上的一样。
    /// `unknown`(目录答不了)保留手上已有的,不当成「没有歌」;换了所有者,上一个所有者的不带过来。
    func tileSongs(
        answering question: ArtworkTileSongs.Question, keeping current: ArtworkTileSongs, library: MusicLibrary,
        attempts: Int = 3, pause: Duration = .seconds(2)
    ) async -> ArtworkTileSongs? {
        var songs = current.owner == question.owner ? current : ArtworkTileSongs(owner: question.owner)
        let preferred = await resolvedSongRetrying(
            for: question.owner, revision: question.revision, library: library, attempts: attempts, pause: pause
        )
        if case .known(let song) = preferred { songs.preferred = song }
        if let request = question.alternate, !Task.isCancelled {
            let alternate = await alternateSongRetrying(
                for: question.owner, revision: question.revision, request: request, library: library,
                attempts: attempts, pause: pause
            )
            if case .known(let song) = alternate { songs.alternate = song }
        }
        return Task.isCancelled || songs == current ? nil : songs
    }

    /// 这张卡片借的那首(异步,同 `preferredSongID` 再按 id 取歌)。目录答不了或没有这样的歌时为 nil。
    func preferredSong(for owner: Owner, library: MusicLibrary) async -> Song? {
        guard let songID = await preferredSongID(for: owner, library: library) else { return nil }
        return library.unobservedVisibleSong(id: songID)
    }

    func preferredSongID(for owner: Owner, revision: Int? = nil, library: MusicLibrary) async -> String? {
        let result = await answer(forKey: owner.key, revision: revision, library: library) {
            await Self.askPreferredSongID(owner, library: library)
        }
        return result ?? nil
    }

    /// 与以前卡片同步算的那首同一首:先问目录一行的答案(`preferredArtworkSongID`),取得出歌就用它;
    /// 取不出(这首被本机移除、停用源、待写登记里已删,或这位艺人只当过专辑艺人,那条 SQL 不覆盖)时
    /// 才读这位所有者名下全部的歌(主线程外)按 `artworkFallbackPrecedes` 比,与 `scopedPreferredArtworkSong` 同一组、同一个先后。
    func resolvedSong(for owner: Owner, revision: Int?, library: MusicLibrary) async -> ArtworkSongAnswer {
        guard let first = await answer(forKey: owner.key, revision: revision, library: library, {
            await Self.askPreferredSongID(owner, library: library)
        }) else { return .unknown }
        if let songID = first, let song = library.unobservedVisibleSong(id: songID) { return .known(song) }
        guard let exact = await answer(forKey: owner.key + "#exact", revision: revision, library: library, {
            guard let songs = await library.artworkOwnerSongs(owner.lookupKey) else { return nil }
            return .some(MusicLibrary.preferredArtworkSong(among: songs)?.id)
        }) else { return .unknown }
        remember(key: owner.key, revision: revision, songID: exact, library: library)
        guard let songID = exact else { return .known(nil) }
        guard let song = library.unobservedVisibleSong(id: songID) else { return .unknown }
        return .known(song)
    }

    /// 借的那首读不出封面之后换的那首:这位所有者名下有封面引用、不在已试过的歌与引用里的,按同一个先后取第一首。
    /// 同一个所有者、版本、已试过的集合只读一次。
    func alternateSong(
        for owner: Owner, revision: Int, request: ArtworkTileSongChoice.AlternateRequest, library: MusicLibrary
    ) async -> ArtworkSongAnswer {
        let key = owner.key + "#alt#" + request.key
        guard let result = await answer(forKey: key, revision: revision, library: library, {
            guard let songs = await library.artworkOwnerSongs(owner.lookupKey) else { return nil }
            return .some(MusicLibrary.alternateArtworkSong(
                among: songs,
                excludingSongIDs: request.songIDs,
                excludingReferences: request.references
            )?.id)
        }) else { return .unknown }
        guard let songID = result else { return .known(nil) }
        guard let song = library.unobservedVisibleSong(id: songID) else { return .unknown }
        return .known(song)
    }

    /// 卡片的任务用:没答出来(`unknown`)就隔一会儿再问,至多 `attempts` 次(目录还没可读、待写登记还没清空时
    /// 过一会儿就答得出)。任务被取消(卡片换了所有者、版本)时直接放弃,不把旧答案交出去。
    func resolvedSongRetrying(
        for owner: Owner, revision: Int, library: MusicLibrary,
        attempts: Int = 3, pause: Duration = .seconds(2)
    ) async -> ArtworkSongAnswer {
        await retrying(attempts: attempts, pause: pause) {
            await self.resolvedSong(for: owner, revision: revision, library: library)
        }
    }

    func alternateSongRetrying(
        for owner: Owner, revision: Int, request: ArtworkTileSongChoice.AlternateRequest, library: MusicLibrary,
        attempts: Int = 3, pause: Duration = .seconds(2)
    ) async -> ArtworkSongAnswer {
        await retrying(attempts: attempts, pause: pause) {
            await self.alternateSong(for: owner, revision: revision, request: request, library: library)
        }
    }

    private func retrying(
        attempts: Int, pause: Duration, _ ask: () async -> ArtworkSongAnswer
    ) async -> ArtworkSongAnswer {
        var remaining = max(1, attempts)
        while !Task.isCancelled {
            let result = await ask()
            if Task.isCancelled { return .unknown }
            remaining -= 1
            guard case .unknown = result, remaining > 0 else { return result }
            try? await Task.sleep(for: pause)
        }
        return .unknown
    }

    /// 外层 nil:这次没答出来(读失败、目录还不可读),不记住,下次再问。
    private static func askPreferredSongID(_ owner: Owner, library: MusicLibrary) async -> String?? {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return nil }
        do {
            switch owner {
            case .album(let id): return .some(try await reader.preferredArtworkSongID(albumID: id))
            case .artist(let id): return .some(try await reader.preferredArtworkSongID(artistID: id))
            }
        } catch {
            return nil
        }
    }

    /// 取这个键的答案:记着同版本的就直接给,没有就问(同一个键同一个版本同时只问一次)。外层 nil:没答出来。
    private func answer(
        forKey key: String,
        revision: Int?,
        library: MusicLibrary,
        _ ask: @escaping @MainActor () async -> String??
    ) async -> String?? {
        let current = resetIfNeeded(library)
        let identity = ObjectIdentifier(library)
        if let entry = answers[key], revision == nil || entry.revision == revision { return .some(entry.songID) }
        let flightKey = revision.map { "\(key)@\($0)" } ?? key
        let task: Task<String??, Never>
        if let running = inFlight[flightKey] {
            task = running
        } else {
            task = Task<String??, Never> { await ask() }
            inFlight[flightKey] = task
        }
        let result = await task.value
        inFlight[flightKey] = nil
        guard let result else { return nil }
        if generation == current, libraryIdentity == identity {
            store(key: key, revision: revision, songID: result)
        }
        return result
    }

    /// 换了代或换了曲库就整体清掉。返回此刻的代。
    private func resetIfNeeded(_ library: MusicLibrary) -> Int {
        let current = library.songModelGenerationForArtworkMemo
        let identity = ObjectIdentifier(library)
        if generation != current || libraryIdentity != identity {
            generation = current
            libraryIdentity = identity
            answers.removeAll(keepingCapacity: true)
            inFlight.removeAll()
        }
        return current
    }

    private func remember(key: String, revision: Int?, songID: String?, library: MusicLibrary) {
        _ = resetIfNeeded(library)
        store(key: key, revision: revision, songID: songID)
    }

    private func store(key: String, revision: Int?, songID: String?) {
        if answers.count >= Self.capacity, answers[key] == nil { answers.removeAll(keepingCapacity: true) }
        answers[key] = Entry(revision: revision, songID: songID)
    }
}

/// 一张卡片借歌的状态(卡片只留这一份 `@State`):记着是哪个所有者的,同一个视图换了所有者(换了专辑)时
/// 上一个所有者的歌不再用 —— 否则目录一时答不了,卡片会一直画着上一张专辑的封面。
struct ArtworkTileSongs: Equatable {
    typealias Owner = ArtworkSongCatalogMemo.Owner

    fileprivate var owner: Owner?
    fileprivate var preferred: Song?
    fileprivate var alternate: Song?

    init() {}

    fileprivate init(owner: Owner) { self.owner = owner }

    /// `.task(id:)` 的键:所有者、它自己的封面令牌版本、「这一次放掉」的代、目录可读与否、已试过的歌。哪一个变了都重新问。
    struct Question: Hashable {
        let owner: Owner
        let revision: Int
        let generation: Int
        let readable: Bool
        let alternate: ArtworkTileSongChoice.AlternateRequest?
    }

    /// 借的那首:状态里有(且是这个所有者的)就用,没有时只看备忘里记着的(卡片滚回来第一帧就有),不读目录。
    @MainActor
    func preferred(for owner: Owner, library: MusicLibrary) -> Song? {
        (self.owner == owner ? preferred : nil) ?? ArtworkSongCatalogMemo.shared.seededSong(for: owner, library: library)
    }

    /// 这张卡片此刻要问的。在 `body` 里调用:读所有者自己的封面令牌、目录可读与否,就是登记观察
    /// (只随这个所有者自己的令牌变;扫描入库时别的专辑加入,读的是同一次推进,不另读曲库)。
    @MainActor
    func question(
        for owner: Owner, failures: ArtworkFallbackAttempts, library: MusicLibrary, identity: (Song) -> String
    ) -> Question {
        Question(
            owner: owner,
            revision: library.artworkLookupToken(for: owner.lookupKey).revision,
            generation: library.songModelGenerationForArtworkMemo,
            readable: library.artworkCatalogIsReadable,
            alternate: ArtworkTileSongChoice.alternateRequest(
                preferred: preferred(for: owner, library: library), failures: failures, identity: identity
            )
        )
    }

    /// 卡片这一刻用哪一首(规则见 `ArtworkTileSongChoice.song`)。
    @MainActor
    func song(
        for owner: Owner, failures: ArtworkFallbackAttempts, library: MusicLibrary, musicOnly: Bool = false,
        identity: (Song) -> String
    ) -> Song? {
        guard let candidate = ArtworkTileSongChoice.song(
            preferred: preferred(for: owner, library: library),
            alternate: self.owner == owner ? alternate : nil,
            failures: failures, identity: identity
        ) else { return nil }
        // 公用卡片也能从同一艺人或同名专辑借到非音乐条目，不能盖住资料库入口已经挑好的音乐封面。
        if musicOnly && !library.isVisibleMusicArtworkCandidate(candidate) { return nil }
        return candidate
    }
}

/// 卡片这一刻用哪一首歌:纯函数,卡片的 `body` 与测试读同一份规则。
/// 借的那首(`preferred`)在本机读不出封面、还能再试时换异步问来的另一首(`alternate`);
/// 那一首已经在试过的歌或引用里(上一轮问的、这一轮又失败了)就不用,先照借的那首画,等新答案。
enum ArtworkTileSongChoice {
    /// 要问的「另一首」:已经试过的歌 id 与封面引用(几首歌共用一个引用时一起跳过)。
    struct AlternateRequest: Hashable, Sendable {
        // crash-pattern: allow song-id-collection-property 单张卡片试过的歌,上限 ArtworkFallbackAttempts.maximumAttempts(4 首)
        let songIDs: Set<String>
        let references: Set<String>

        var key: String {
            songIDs.sorted().joined(separator: ",") + "|" + references.sorted().joined(separator: ",")
        }
    }

    static func alternateRequest(
        preferred: Song?, failures: ArtworkFallbackAttempts, identity: (Song) -> String
    ) -> AlternateRequest? {
        guard let preferred, failures.hasFailed(identity: identity(preferred)), failures.canTryAnother else { return nil }
        return AlternateRequest(songIDs: failures.songIDs, references: failures.references)
    }

    static func song(
        preferred: Song?, alternate: Song?, failures: ArtworkFallbackAttempts, identity: (Song) -> String
    ) -> Song? {
        guard alternateRequest(preferred: preferred, failures: failures, identity: identity) != nil,
              let alternate,
              !failures.songIDs.contains(alternate.id),
              alternate.coverArtFileName.map({ !failures.references.contains($0) }) ?? true else { return preferred }
        return alternate
    }
}

extension MusicLibrary {
    /// 重分组时只检查卡片手上的候选，避免在视图里同步查询目录。
    func isVisibleMusicArtworkCandidate(_ song: Song) -> Bool {
        _ = spokenWordClassificationRevision
        return isVisibleOutsideTheModel(song) && visibleContentClassification.isLibraryMusic(song)
    }

    /// 封面借歌的缓存按它分代:每次放掉、装回歌曲模型都会变。
    var songModelGenerationForArtworkMemo: Int { Int(truncatingIfNeeded: songMutationGenerationForMaintenance) }
}

extension QuickAccessArtworkItem {
    var artworkOwner: LibraryArtworkOwner {
        switch self {
        case .album(let album): return LibraryArtworkOwner(kind: .album, id: album.id)
        case .artist(let artist): return LibraryArtworkOwner(kind: .artist, id: artist.id)
        case .playlist(let playlist): return LibraryArtworkOwner(kind: .playlist, id: playlist.id)
        }
    }

    @MainActor
    func wantsCollage(style: QuickAccessCoverStyle, library: MusicLibrary) -> Bool {
        let presentation = library.artworkPresentation(for: artworkOwner)
        let hasManual = presentation.uploadedContentID != nil || presentation.selectedSong != nil
        switch self {
        case .album:
            return QuickAccessArtworkPolicy.usesCollage(style: style, isSingleAlbum: true)
        case .artist(let artist):
            return QuickAccessArtworkPolicy.usesCollage(
                style: style, isSingleAlbum: false, hasManualArtworkOverride: hasManual,
                artistAlbumCount: artist.albumCount, songCount: artist.songCount > 0 ? artist.songCount : nil
            )
        case .playlist(let playlist):
            return QuickAccessArtworkPolicy.usesCollage(
                style: style, isSingleAlbum: false, hasManualArtworkOverride: hasManual,
                songCount: library.playlistCountForDisplay(playlist.id)
            )
        }
    }

    @MainActor
    func collageRevision(library: MusicLibrary) -> String {
        switch self {
        case .album(let album):
            return "\(album.id)#\(library.artworkOverrideRevision)"
        case .artist(let artist):
            return "\(library.artworkLookupToken(for: .artist(artist.id)).revision)#\(library.artworkOverrideRevision)"
        case .playlist:
            return "\(library.playlistCollectionRevision)#\(library.artworkOverrideRevision)"
        }
    }
}

/// 收藏区「统一多图合并」的四宫格结果缓存:
/// - `LazyHStack` / `LazyHGrid` 往返滑动销毁子视图后,滚回首帧同步命中已算好的四张拼图,不再退回单张大图闪烁或重排读连接池;
/// - 先走本机内存/磁盘封面快路径,不足四张再按需向音乐源补取;
/// - 区分 `.primuseArtworkDidCache`(仅在先前缺图待重试时唤醒)与 `.primuseArtworkDidInvalidate`(关联封面失效时重取),避免自身落盘通知打断自身。
@MainActor
final class QuickAccessCollageMemo {
    static let shared = QuickAccessCollageMemo()
    static let capacity = 128

    struct Watch: Sendable {
        static let empty = Watch(songIDs: [], references: [], sourceIDs: [])

        // crash-pattern: allow song-id-collection-property 单张收藏拼图盯防的至多 24 首候选歌曲 ID
        let songIDs: Set<String>
        let references: Set<String>
        let sourceIDs: Set<String>

        init(songIDs: Set<String>, references: Set<String>, sourceIDs: Set<String>) {
            self.songIDs = songIDs
            self.references = references
            self.sourceIDs = sourceIDs
        }

        init(candidates: ArraySlice<PlaylistArtworkCandidate>, songsByID: [String: Song]) {
            var songIDs = Set<String>(minimumCapacity: candidates.count)
            var references = Set<String>(minimumCapacity: candidates.count)
            var sourceIDs = Set<String>()
            for candidate in candidates {
                if let songID = candidate.songID {
                    songIDs.insert(songID)
                    if let song = songsByID[songID] { sourceIDs.insert(song.sourceID) }
                }
                if let reference = candidate.artworkReference { references.insert(reference) }
            }
            self.songIDs = songIDs
            self.references = references
            self.sourceIDs = sourceIDs
        }

        func matches(_ notification: Notification) -> Bool {
            if notification.userInfo?["all"] as? Bool == true { return true }
            if let sourceID = notification.userInfo?["sourceID"] as? String, sourceIDs.contains(sourceID) {
                return true
            }
            if let batch = ArtworkInvalidationBatch.from(notification) {
                return !songIDs.isDisjoint(with: batch.songIDs) || !references.isDisjoint(with: batch.references)
            }
            if let token = notification.object as? String,
               songIDs.contains(token) || references.contains(token) {
                return true
            }
            if let songID = notification.userInfo?["songID"] as? String, songIDs.contains(songID) {
                return true
            }
            if let changedSongIDs = notification.userInfo?["songIDs"] as? [String],
               changedSongIDs.contains(where: songIDs.contains) {
                return true
            }
            if let tokens = notification.userInfo?["tokens"] as? [String],
               tokens.contains(where: { songIDs.contains($0) || references.contains($0) }) {
                return true
            }
            return false
        }
    }

    struct Entry {
        let revision: String
        let tiles: [PlaylistArtworkResource]
        let watch: Watch
        let needsRetry: Bool
    }

    private var generation: Int?
    private var libraryIdentity: ObjectIdentifier?
    private var entries: [String: Entry] = [:]
    private var insertionOrder: [String] = []
    private var inFlight: [String: Task<Entry?, Never>] = [:]

    private init() {}

    static func sizeTag(for tileSide: CGFloat) -> String {
        guard tileSide.isFinite, tileSide > 0 else { return "full" }
        let pixels = max(1, Int(ceil(tileSide * 3)))
        switch pixels {
        case ...96: return "icon"
        case ...192: return "thumb"
        case ...384: return "smallCard"
        case ...768: return "card"
        default: return "full"
        }
    }

    static func cacheKey(for item: QuickAccessArtworkItem, tileSide: CGFloat) -> String {
        "\(item.id)#\(sizeTag(for: tileSide))"
    }

    func seededEntry(for item: QuickAccessArtworkItem, tileSide: CGFloat, library: MusicLibrary) -> Entry? {
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library) else { return nil }
        return entries[Self.cacheKey(for: item, tileSide: tileSide)]
    }

    func exactEntry(
        for item: QuickAccessArtworkItem,
        tileSide: CGFloat,
        revision: String,
        library: MusicLibrary
    ) -> Entry? {
        guard let entry = seededEntry(for: item, tileSide: tileSide, library: library),
              entry.revision == revision else { return nil }
        return entry
    }

    func retryAfterNetworkChangeIfNeeded(
        item: QuickAccessArtworkItem,
        tileSide: CGFloat,
        library: MusicLibrary
    ) -> Bool {
        let key = Self.cacheKey(for: item, tileSide: tileSide)
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library),
              let entry = entries[key], entry.needsRetry else { return false }
        removeEntry(forKey: key)
        return true
    }

    func retryAfterArtworkCachedIfNeeded(
        item: QuickAccessArtworkItem,
        tileSide: CGFloat,
        notification: Notification,
        library: MusicLibrary
    ) -> Bool {
        let key = Self.cacheKey(for: item, tileSide: tileSide)
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library),
              let entry = entries[key],
              entry.needsRetry,
              entry.watch.matches(notification) else { return false }
        removeEntry(forKey: key)
        return true
    }

    func invalidateIfAffected(
        item: QuickAccessArtworkItem,
        tileSide: CGFloat,
        songIDs: Set<String>,
        library: MusicLibrary
    ) -> Bool {
        guard !songIDs.isEmpty else { return false }
        let key = Self.cacheKey(for: item, tileSide: tileSide)
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library),
              let entry = entries[key],
              !entry.watch.songIDs.isDisjoint(with: songIDs) else { return false }
        removeEntry(forKey: key)
        return true
    }

    func invalidateIfAffected(
        item: QuickAccessArtworkItem,
        tileSide: CGFloat,
        notification: Notification,
        library: MusicLibrary
    ) -> Bool {
        let key = Self.cacheKey(for: item, tileSide: tileSide)
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library),
              let entry = entries[key],
              entry.watch.matches(notification) else { return false }
        removeEntry(forKey: key)
        return true
    }

    func resolve(
        item: QuickAccessArtworkItem,
        tileSide: CGFloat,
        revision: String,
        invalidationDiscriminator: String,
        library: MusicLibrary,
        sourceManager: SourceManager
    ) async -> Entry? {
        let currentGen = resetIfNeeded(library)
        let identity = ObjectIdentifier(library)
        let key = Self.cacheKey(for: item, tileSide: tileSide)
        if invalidationDiscriminator.isEmpty, let existing = entries[key], existing.revision == revision {
            return existing
        }
        let flightKey = "\(key)@\(revision)#\(invalidationDiscriminator)"
        let task: Task<Entry?, Never>
        if let running = inFlight[flightKey] {
            task = running
        } else {
            task = Task<Entry?, Never> {
                await Self.computeEntry(
                    item: item,
                    tileSide: tileSide,
                    revision: revision,
                    invalidationDiscriminator: invalidationDiscriminator,
                    library: library,
                    sourceManager: sourceManager
                )
            }
            inFlight[flightKey] = task
        }
        let result = await task.value
        inFlight[flightKey] = nil
        guard let result else { return nil }
        if generation == currentGen, libraryIdentity == identity {
            store(result, forKey: key)
        }
        return result
    }

    private func resetIfNeeded(_ library: MusicLibrary) -> Int {
        let current = library.songModelGenerationForArtworkMemo
        let identity = ObjectIdentifier(library)
        if generation != current || libraryIdentity != identity {
            generation = current
            libraryIdentity = identity
            entries.removeAll(keepingCapacity: true)
            insertionOrder.removeAll(keepingCapacity: true)
            inFlight.removeAll()
        }
        return current
    }

    private func store(_ entry: Entry, forKey key: String) {
        if entries[key] == nil {
            if entries.count >= Self.capacity, let oldest = insertionOrder.first {
                insertionOrder.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            insertionOrder.append(key)
        }
        entries[key] = entry
    }

    private func removeEntry(forKey key: String) {
        if entries.removeValue(forKey: key) != nil {
            insertionOrder.removeAll { $0 == key }
        }
    }

    private static func computeEntry(
        item: QuickAccessArtworkItem,
        tileSide: CGFloat,
        revision: String,
        invalidationDiscriminator: String,
        library: MusicLibrary,
        sourceManager: SourceManager
    ) async -> Entry? {
        let songs: [Song]?
        switch item {
        case .album:
            return Entry(revision: revision, tiles: [], watch: .empty, needsRetry: false)
        case .artist(let artist):
            songs = await library.collageCandidateSongsOffTheMain(forArtist: artist.id)
        case .playlist(let playlist):
            songs = await library.collageCandidateSongsOffTheMain(forPlaylist: playlist.id)
        }
        guard let songs else { return nil }
        guard songs.count >= QuickAccessArtworkPolicy.collageTileCount else {
            return Entry(revision: revision, tiles: [], watch: .empty, needsRetry: false)
        }

        let itemID = item.id
        let prepared = await Task.detached(priority: .utility) {
            let plan = QuickAccessArtworkPolicy.makePlan(itemID: itemID, songs: songs)
            let hasPotential = QuickAccessArtworkPolicy.hasPotentialCollage(plan: plan, songs: songs)
            let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return (plan: plan, songsByID: songsByID, hasPotential: hasPotential)
        }.value

        let plan = prepared.plan
        let songsByID = prepared.songsByID
        guard prepared.hasPotential else {
            let watch = Watch(candidates: plan.candidates.prefix(24), songsByID: songsByID)
            return Entry(revision: revision, tiles: [], watch: watch, needsRetry: false)
        }

        var localHits: [String: PlaylistArtworkResource] = [:]
        if invalidationDiscriminator.isEmpty {
            let localEntries: [PlaylistArtworkResolution<PlaylistArtworkResource>] =
                await QuickAccessArtworkPolicy.resolveCollageEntries(plan: plan, songs: songs) {
                    candidate -> PlaylistArtworkResource? in
                guard let songID = candidate.songID, let song = songsByID[songID] else { return nil }
                if let memory = CachedArtworkView.memoryCachedSongArtwork(
                    coverRef: candidate.artworkReference, songID: song.id, size: tileSide,
                    sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat
                ) {
                    let resource = PlaylistArtworkResource.image(memory)
                    localHits[candidate.id] = resource
                    return resource
                }
                guard song.sourceID != AppleMusicLibraryIdentity.sourceID
                        || StoredArtworkOrigin.preservesLocalChoice(candidate.artworkReference) else { return nil }
                guard let disk = await CachedArtworkView.resolveCachedImage(
                    coverRef: candidate.artworkReference, songID: song.id, size: tileSide,
                    sourceID: song.sourceID, filePath: song.filePath
                ) else { return nil }
                CachedArtworkView.cacheMemorySongArtwork(
                    disk, coverRef: candidate.artworkReference, songID: song.id, size: tileSide,
                    sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat
                )
                let resource = PlaylistArtworkResource.image(disk)
                localHits[candidate.id] = resource
                return resource
            }
            if QuickAccessArtworkPolicy.displaysCollage(localEntries) {
                let watch = watchedSlice(for: localEntries, in: plan, songsByID: songsByID)
                return Entry(
                    revision: revision,
                    tiles: Array(localEntries.prefix(QuickAccessArtworkPolicy.collageTileCount).map(\.value)),
                    watch: watch,
                    needsRetry: false
                )
            }
        }

        let resolvedEntries: [PlaylistArtworkResolution<PlaylistArtworkResource>] =
            await QuickAccessArtworkPolicy.resolveCollageEntries(plan: plan, songs: songs) {
                candidate -> PlaylistArtworkResource? in
            if let cached = localHits[candidate.id] { return cached }
            guard let songID = candidate.songID, let song = songsByID[songID] else { return nil }
            return await PlaylistArtworkResourceResolver.resolve(
                playlist: PrimuseKit.Playlist(id: itemID, name: ""),
                plan: PlaylistArtworkResolutionPlan(signature: plan.signature, candidates: [candidate]),
                songs: [song],
                size: tileSide,
                sourceManager: sourceManager,
                cacheDiscriminator: invalidationDiscriminator
            )?.value
        }

        let displays = QuickAccessArtworkPolicy.displaysCollage(resolvedEntries)
        let watch = displays
            ? watchedSlice(for: resolvedEntries, in: plan, songsByID: songsByID)
            : Watch(candidates: plan.candidates.prefix(24), songsByID: songsByID)
        return Entry(
            revision: revision,
            tiles: displays ? Array(resolvedEntries.prefix(QuickAccessArtworkPolicy.collageTileCount).map(\.value)) : [],
            watch: watch,
            needsRetry: !displays
        )
    }

    private static func watchedSlice(
        for entries: [PlaylistArtworkResolution<PlaylistArtworkResource>],
        in plan: PlaylistArtworkResolutionPlan,
        songsByID: [String: Song]
    ) -> Watch {
        if let lastCandidate = entries.last?.candidate,
           let lastIndex = plan.candidates.firstIndex(of: lastCandidate) {
            return Watch(candidates: plan.candidates[...min(lastIndex, 23)], songsByID: songsByID)
        }
        return Watch(candidates: plan.candidates.prefix(24), songsByID: songsByID)
    }
}
