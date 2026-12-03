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
        for owner: Owner, failures: ArtworkFallbackAttempts, library: MusicLibrary, identity: (Song) -> String
    ) -> Song? {
        ArtworkTileSongChoice.song(
            preferred: preferred(for: owner, library: library),
            alternate: self.owner == owner ? alternate : nil,
            failures: failures, identity: identity
        )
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
    /// 封面借歌的缓存按它分代:每次放掉、装回歌曲模型都会变。
    var songModelGenerationForArtworkMemo: Int { Int(truncatingIfNeeded: songMutationGenerationForMaintenance) }
}
