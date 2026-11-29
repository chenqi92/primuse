import Foundation
import PrimuseKit

/// 书架上的「收藏」与服务端按书收藏（Ting Reader）的双向对账，规则见 `TingReaderFavoriteReconciliation`。
///
/// - 扫描收尾与镜像刷新时对一次账，把别的客户端收藏 / 取消的书带回书架；
/// - 书架上收藏或取消一本书（两秒内合批）后，对每个支持的源再对一次，把改动推上去。
///
/// 本机的书和服务端的书靠歌曲路径对上：路径里带着服务端书 id，书架按 `spokenWordBookIDs` 给出本机书 id。
/// 曲库还没装好、这个源一本书都没有时什么都不动，也不记基线，免得拿空集当成「全取消了」。
@MainActor
final class ServerBookFavoriteSyncService {
    typealias ConnectorProvider = @MainActor (MusicSource) -> (any ServerBookFavoriteConnector)?
    typealias Baseline = TingReaderFavoriteReconciliation.Baseline

    static let baselinesDefaultsKey = "primuse.serverBookFavorites.baselines.v1"

    private let sourcesProvider: @MainActor () -> [MusicSource]
    private let connectorProvider: ConnectorProvider
    private weak var library: MusicLibrary?
    private let collection: FavoriteCollectionStore
    private let defaults: UserDefaults
    private let localChangeDelay: Duration
    private var baselines: [String: Baseline]
    private var running: [String: Task<Void, Never>] = [:]
    private var rerunRequested: Set<String> = []
    private var localChangeTask: Task<Void, Never>?
    // deinit 不在主 actor 上，只在那里读一次。
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    init(
        sourcesProvider: @escaping @MainActor () -> [MusicSource],
        connectorProvider: @escaping ConnectorProvider,
        library: MusicLibrary,
        collection: FavoriteCollectionStore = .shared,
        defaults: UserDefaults = .standard,
        localChangeDelay: Duration = .seconds(2)
    ) {
        self.sourcesProvider = sourcesProvider
        self.connectorProvider = connectorProvider
        self.library = library
        self.collection = collection
        self.defaults = defaults
        self.localChangeDelay = localChangeDelay
        if let data = defaults.data(forKey: Self.baselinesDefaultsKey),
           let decoded = try? JSONDecoder().decode([String: Baseline].self, from: data) {
            baselines = decoded
        } else {
            baselines = [:]
        }
        observer = NotificationCenter.default.addObserver(
            forName: FavoriteCollectionStore.collectedBooksDidChange,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor [weak self] in self?.scheduleLocalChangeSync() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    static func supports(_ type: MusicSourceType) -> Bool {
        type == .tingReader
    }

    /// 扫描收尾 / 镜像刷新时调用。`acquireSongModel`:镜像刷新那一轮的占用(一轮最多一次)。书架上的书从曲库目录也读得出,
    /// 不为它占用;只有服务端带回来要收进本机的书(挪收藏顺序要读收藏的专辑、艺人)、或者目录也答不了时才占用。
    func refresh(source: MusicSource, applyFence: ServerMirrorApplyFence, acquireSongModel: (@MainActor (String) async -> Void)? = nil) async {
        guard Self.supports(source.type), applyFence() else { return }
        await reconcileSerially(source.id, acquireSongModel: acquireSongModel)
    }

    func syncAllNow() async {
        for source in eligibleSources() {
            await reconcileSerially(source.id)
        }
    }

    // MARK: - Scheduling

    private func eligibleSources() -> [MusicSource] {
        sourcesProvider().filter { $0.isEnabled && !$0.isDeleted && Self.supports($0.type) }
    }

    private func scheduleLocalChangeSync() {
        localChangeTask?.cancel()
        let delay = localChangeDelay
        localChangeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.syncAllNow()
        }
    }

    /// 同一个源同时只对一轮账；进行中又来请求就在这一轮结束后再补一轮。
    private func reconcileSerially(_ sourceID: String, acquireSongModel: (@MainActor (String) async -> Void)? = nil) async {
        if let task = running[sourceID] {
            rerunRequested.insert(sourceID)
            await task.value
            return
        }
        repeat {
            rerunRequested.remove(sourceID)
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.reconcile(sourceID: sourceID, acquireSongModel: acquireSongModel)
            }
            running[sourceID] = task
            await task.value
            running[sourceID] = nil
        } while rerunRequested.contains(sourceID)
    }

    // MARK: - Reconciliation

    /// 基线按「源 + 账号」记：换了账号，上一个账号的收藏不能拿来判断谁取消了什么。
    private static func baselineKey(for source: MusicSource) -> String {
        "\(source.id)|\(source.username ?? "")"
    }

    private func reconcile(sourceID: String, acquireSongModel: (@MainActor (String) async -> Void)?) async {
        guard let source = eligibleSources().first(where: { $0.id == sourceID }),
              let connector = connectorProvider(source),
              let library else { return }
        // 书架上的书:模型不在内存里时从曲库目录读;目录也答不了时占用(镜像刷新那一轮才有占用,别的入口这一次不对账)。
        // S7e:目录那一份先等路上的写确认、在主线程外读、读完样子没变才给(少一本书会丢掉它的基线)。
        func currentLocalBooks() async -> [String: String]? {
            if let books = await Self.currentLocalBooks(sourceID: sourceID, library: library)?.books { return books }
            guard let acquireSongModel else { return nil }
            await acquireSongModel("the catalog cannot list the shelf")
            // 占用之后模型还没在内存里(装不回来):答不了,这一轮不对账 —— 不退回没等写确认的目录读法。
            return library.songModelAnswersFromMemory ? Self.localBooks(sourceID: sourceID, library: library) : nil
        }
        guard let initialBooks = await currentLocalBooks(), !initialBooks.isEmpty else { return }
        let sourceTag = LogRedactionPolicy.digest(source.id)
        let key = Self.baselineKey(for: source)
        do {
            let server = try await connector.fetchServerBookFavorites()
            // 取服务端期间曲库与书架都可能变了，用现在的。
            guard eligibleSources().contains(where: { $0.id == sourceID }) else { return }
            guard var localBooks = await currentLocalBooks(), !localBooks.isEmpty else { return }
            let previous = baselines[key]
            var plan = TingReaderFavoriteReconciliation.plan(
                serverFavorites: server,
                localBooks: localBooks,
                collectedLocalBookIDs: collection.collectedBookIDs,
                baseline: previous
            )
            // 要收进本机的书排到收藏的最前,排的时候要读收藏的专辑、艺人(整库那一层):模型不在内存里时先占用,
            // 装回来之后按内存里的书架再算一遍(与装着时同一份输入)。没有占用的入口这一次不落地,下一轮再来。
            // S7e:先等收藏的专辑、艺人从曲库目录对全(`FavoriteCatalogLikes`),按目录的书架重算一遍再落地,不占用;
            // 目录答不了时才照旧占用。
            let collectsWhileOut = !plan.collectLocally.isEmpty && !library.isReady
            var answeredFromTheCatalog = false
            if collectsWhileOut,
               let answered = await collectionPlanWithoutTheModel(
                   sourceID: sourceID, server: server, baseline: previous, library: library
               ) {
                guard !answered.books.isEmpty else { return }
                localBooks = answered.books
                plan = answered.plan
                answeredFromTheCatalog = true
            }
            if collectsWhileOut, !answeredFromTheCatalog {
                // 等目录的这一会儿模型装回来了:不必占用,照占用之后那样按内存重算。
                if !library.isReady {
                    guard let acquireSongModel else { return }
                    await acquireSongModel("server books to collect n=\(plan.collectLocally.count)")
                }
                guard library.songModelAnswersFromMemory,
                      let reloaded = Self.localBooks(sourceID: sourceID, library: library), !reloaded.isEmpty else { return }
                localBooks = reloaded
                plan = TingReaderFavoriteReconciliation.plan(
                    serverFavorites: server,
                    localBooks: localBooks,
                    collectedLocalBookIDs: collection.collectedBookIDs,
                    baseline: previous
                )
            }
            collection.applyServerBookChanges(
                collect: plan.collectLocally,
                uncollect: plan.uncollectLocally,
                library: library
            )

            var failedFavorites: Set<String> = []
            var failedUnfavorites: Set<String> = []
            for bookID in plan.unfavoriteOnServer {
                do {
                    try await connector.setServerBookFavorite(bookID: bookID, isFavorite: false)
                } catch is CancellationError {
                    return
                } catch {
                    failedUnfavorites.insert(bookID)
                }
            }
            for bookID in plan.favoriteOnServer {
                do {
                    try await connector.setServerBookFavorite(bookID: bookID, isFavorite: true)
                } catch is CancellationError {
                    return
                } catch {
                    failedFavorites.insert(bookID)
                }
            }
            baselines[key] = TingReaderFavoriteReconciliation.baseline(
                plan.baseline,
                failedFavorites: failedFavorites,
                failedUnfavorites: failedUnfavorites,
                localBooks: localBooks
            )
            persistBaselines()
            if !plan.collectLocally.isEmpty || !plan.uncollectLocally.isEmpty
                || !plan.favoriteOnServer.isEmpty || !plan.unfavoriteOnServer.isEmpty {
                plog("📚 server book favorites source=\(sourceTag) first=\(previous == nil) collected=\(plan.collectLocally.count) uncollected=\(plan.uncollectLocally.count) favorited=\(plan.favoriteOnServer.count - failedFavorites.count) unfavorited=\(plan.unfavoriteOnServer.count - failedUnfavorites.count) failed=\(failedFavorites.count + failedUnfavorites.count) server=\(server.count)")
            }
        } catch is CancellationError {
            return
        } catch {
            plog("📚 server book favorites source=\(sourceTag) failed: \(error.localizedDescription)")
        }
    }

    /// `localBooks` 在对账里用的那一份:模型在内存里照旧(同一个函数);不在时从曲库目录在主线程外读(S7e,
    /// `spokenWordShelfBooksOutsideTheModel`:先等路上的写确认,结果与书数同阶),另给读的那一刻的样子。
    /// nil:目录此刻答不了 —— 不是「这个源上没有书」。
    static func currentLocalBooks(
        sourceID: String, library: MusicLibrary
    ) async -> (books: [String: String], token: MusicLibrary.ServerSyncReadToken?)? {
        if library.songModelAnswersFromMemory {
            guard let books = localBooks(sourceID: sourceID, library: library) else { return nil }
            return (books: books, token: nil)
        }
        guard let shelf = await library.spokenWordShelfBooksOutsideTheModel(sourceID: sourceID, serverBookID: {
            TingReaderAPIProtocol.trackReference(from: $0)?.bookID
        }) else { return nil }
        return (books: shelf.books, token: shelf.token)
    }

    /// 服务端带回来要收进本机的书,模型不在内存里时的那一份计划(S7e):书架从目录读、收藏的专辑与艺人等目录对全,
    /// 两样都在这一刻作数(书架读完之后目录没变、成员资格还是全的、模型也还不在)才按它们重算计划 —— 与装着模型时
    /// 占用之后按内存重算的是同一份输入。调用方拿到之后不再等别的,同一轮主线程里落地。nil:目录答不了、一直在变,
    /// 或者途中模型装回来了 —— 调用方照旧(装着时按内存算)。
    private func collectionPlanWithoutTheModel(
        sourceID: String, server: Set<String>, baseline: Baseline?, library: MusicLibrary
    ) async -> (books: [String: String], plan: TingReaderFavoriteReconciliation.Plan)? {
        for _ in 1...3 {
            guard let shelf = await Self.currentLocalBooks(sourceID: sourceID, library: library), let token = shelf.token,
                  await collection.answersMembershipForReordering(library: library) else { return nil }
            guard !library.isReady else { return nil }
            guard library.serverSyncReadToken() == token, collection.answersAlbumsAndArtists(library: library) else { continue }
            let plan = TingReaderFavoriteReconciliation.plan(
                serverFavorites: server,
                localBooks: shelf.books,
                collectedLocalBookIDs: collection.collectedBookIDs,
                baseline: baseline
            )
            return (shelf.books, plan)
        }
        return nil
    }

    /// 这个源在书架上的书：服务端书 id → 书架上的书 id(同一本服务端书的条目分在几本里时取库内顺序第一条的)。
    /// nil:歌曲模型不在内存里、曲库目录也答不了。
    static func localBooks(sourceID: String, library: MusicLibrary) -> [String: String]? {
        guard let assignments = library.spokenWordBookAssignments(sourceID: sourceID) else { return nil }
        var result: [String: String] = [:]
        for (filePath, bookID) in assignments {
            guard let reference = TingReaderAPIProtocol.trackReference(from: filePath),
                  result[reference.bookID] == nil else { continue }
            result[reference.bookID] = bookID
        }
        return result
    }

    private func persistBaselines() {
        guard let data = try? JSONEncoder().encode(baselines) else { return }
        defaults.set(data, forKey: Self.baselinesDefaultsKey)
    }
}
