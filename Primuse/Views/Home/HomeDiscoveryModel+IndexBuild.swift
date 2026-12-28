import SwiftUI
import PrimuseKit

/// 同一 `HomeDiscoveryModel` 上合并首页(`requiresIndex == false`)与推入的目录页(`requiresIndex == true`)的整库目录构建:
/// - 首页与目录页共享同一份正在跑的后台构建任务,不再各自拆出一份 40+ 万首遍历同时霸占两条读连接;
/// - 目录页加入等待时立即催促 `LibraryPasses.gate` 放行并以 `.userInitiated` 优先级推动构建;
/// - 只有全部等待者都离开(例如退后台或全部页面关闭)时才取消底层任务并把半路进度停入 `HomeFolderIndexPass.parked`。
@MainActor
final class HomeDiscoveryInFlightIndexBuild {
    typealias BuiltOutput = (LibraryFolderIndex, HomeFolderCoverPrewarm.Covers, HomeFolderResolvedPins)

    let key: HomeFolderIndexPass.Key
    var waiters: Set<UUID> = []
    let task: Task<BuiltOutput?, Never>

    init(
        key: HomeFolderIndexPass.Key,
        task: Task<BuiltOutput?, Never>
    ) {
        self.key = key
        self.task = task
    }
}

/// Observe scan revisions outside HomeView so background metadata updates do
/// not invalidate the entire dashboard. A cancelled build never publishes.
struct HomeDiscoveryObserver: View {
    let model: HomeDiscoveryModel
    var isSuspended = false
    /// 首页能继续用卡片快照；目录页显示着时登记、退后台不放索引，内存告警等放掉了就重新加载。
    var requiresIndex = false
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(ScanService.self) private var scanService
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingMetadataIDs: Set<String> = []
    @State private var isObserverVisible = false
    @State private var indexClientID = UUID()
    @State private var completedRequest: HomeDiscoveryModel.Request?
    @State private var completedMetadataToken: UUID?

    private struct RefreshRequest: Equatable {
        let content: HomeDiscoveryModel.Request
        let isActive: Bool
        let needsIndex: Bool
        let isReadable: Bool
    }

    private struct ProviderInput: Sendable {
        let items: SourceSyncIndex
        let rootNames: [String: String]
        let indexedRoots: Bool
    }

    private var request: HomeDiscoveryModel.Request {
        HomeDiscoveryModel.Request(
            collection: library.visibleSongCollectionRevision,
            playlists: library.playlistCollectionRevision,
            hierarchy: scanService.folderHierarchyRevision,
            names: model.nameRevision,
            sources: sourcesStore.allSources.map(LibraryFolderSourceDescriptor.init(source:)),
            catalogMembership: library.readableCatalogReader == nil ? 0 : (library.catalogHost?.revisions.membership ?? 0)
        )
    }

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .task(id: RefreshRequest(
                content: model.rebuildContent(request, requiresIndex: requiresIndex),
                isActive: scenePhase == .active && !isSuspended,
                needsIndex: requiresIndex && model.index == nil, isReadable: library.readableCatalogReader != nil
            )) {
                isObserverVisible = true
                guard scenePhase == .active, !isSuspended else { return }
                let currentRequest = request
                let currentToken = library.songReplacementToken
                if model.index != nil, completedRequest == currentRequest, completedMetadataToken == currentToken {
                    return
                }
                // 目录没读出来不算建过:页面还在转圈就隔一会儿再建,不等下一次曲库变化。
                _ = await CatalogRetry.untilAnswered { () -> Bool? in
                    await rebuild()
                    return model.awaitsFirstIndex(requiresIndex: requiresIndex) ? nil : true
                }
                if !Task.isCancelled, model.index != nil {
                    completedRequest = currentRequest
                    completedMetadataToken = library.songReplacementToken
                }
            }
            .onChange(of: library.songReplacementToken) { previousToken, token in
                guard isObserverVisible, scenePhase == .active, !isSuspended else { return }
                model.bindLibrary(library)
                let sources = Dictionary(sourcesStore.allSources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                var structureChanged = false
                let replacedIDs = Array(library.lastReplacedSongIDs)
                // 目录版索引按 id 找节点要查目录:这一批一次查完。
                let currentNodes = model.index?.nodeIDs(containingSongIDs: replacedIDs) ?? [:]
                for id in replacedIDs {
                    pendingMetadataIDs.insert(id)
                    guard let song = library.unobservedVisibleSong(id: id) else { continue }
                    if let source = sources[song.sourceID],
                       !source.type.usesProviderFolderHierarchy,
                       song.sourceID != AppleMusicLibraryIdentity.sourceID,
                       LibraryFolderSourceDescriptor(source: source).placementNodeID(for: song)
                        != currentNodes[id] {
                        structureChanged = true
                    }
                    model.updateMetadata(song: song, containingNodeID: .some(currentNodes[id]))
                }
                model.handledMetadataToken = token
                if structureChanged {
                    model.nameRevision &+= 1
                } else if let currentIndex = model.index {
                    let currentKey = folderIndexReuseKey(replacementToken: token, request: request)
                    HomeDiscoveryFolderIndexCache.shared.rekey(
                        currentIndex, from: currentKey.replacingToken(previousToken), to: currentKey
                    )
                    completedMetadataToken = token
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseListeningStatsDidChange)) { _ in
                model.refreshHistory()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                model.refreshHistory()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                model.refreshHistory()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                model.refreshHistory()
            }
            .onReceive(NotificationCenter.default.publisher(for: CloudDirectoryNameStore.didChangeNotification)) { _ in
                model.nameRevision &+= 1
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    model.refreshHistory()
                } else if phase == .background, !HomeDiscoveryModel.isApplicationForegroundActive,
                          model.releaseRebuildableIndex(keepingVisible: true) {
                    completedRequest = nil
                    completedMetadataToken = nil
                }
            }
            .onAppear { if requiresIndex { model.setIndexVisible(true, for: indexClientID) } }
            .onDisappear { isObserverVisible = false; model.setIndexVisible(false, for: indexClientID) }
    }

    private func rebuild() async {
        model.bindLibrary(library)
        await model.loadHomePreviewIfNeeded(songForID: { library.unobservedVisibleSong(id: $0) })
        guard !Task.isCancelled else { return }
        let request = request
        let directoryNames = Dictionary(
            sourcesStore.allSources.filter { $0.type.usesOpaqueDirectoryIdentifiers }.map {
                ($0.id, CloudDirectoryNameStore.displayNames(for: $0.id))
            },
            uniquingKeysWith: { first, _ in first }
        )
        guard model.needsRebuild(for: request, metadataToken: library.songReplacementToken, directoryNames: directoryNames) else {
            model.refreshHistory()
            return
        }
        if requiresIndex {
            LibraryPasses.gate.expedite("home.folders")
        }
        #if os(iOS)
        // 首页已有预览，等切页停稳后再建完整目录；直接进入目录时照常加载。
        if !requiresIndex { await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 3) }
        guard !Task.isCancelled else { return }
        #endif
        if await publishCachedIndexIfAvailable(request: request, directoryNames: directoryNames) { return }
        if model.index != nil, !requiresIndex {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        if await publishCachedIndexIfAvailable(request: request, directoryNames: directoryNames) { return }
        guard model.needsRebuild(for: request, metadataToken: library.songReplacementToken, directoryNames: directoryNames) else {
            model.refreshHistory()
            return
        }

        let metadataToken = library.songReplacementToken
        let spokenWordSongIDs = library.spokenWordSongIDs
        let sharesLibraryIndex = library.nonMusicSongIDs.isEmpty && directoryNames.values.allSatisfy(\.isEmpty)
        let reuseKey = folderIndexReuseKey(replacementToken: metadataToken, request: request)
        guard let catalogReader = library.readableCatalogReader else { return }
        let passKey = HomeFolderIndexPass.Key(
            reuseKey: reuseKey,
            directoryNames: directoryNames,
            spokenWordSongIDs: spokenWordSongIDs
        )
        pendingMetadataIDs.removeAll()

        let built = await awaitOrStartCoalescedBuild(
            passKey: passKey,
            request: request,
            directoryNames: directoryNames,
            spokenWordSongIDs: spokenWordSongIDs,
            catalogReader: catalogReader
        )
        guard !Task.isCancelled,
              scenePhase == .active || HomeDiscoveryModel.isApplicationForegroundActive,
              self.request == request || model.awaitsFirstIndex(requiresIndex: requiresIndex),
              case let (builtIndex, prewarmed, resolvedPins)? = built else {
            if let built {
                Task.detached(priority: .utility) { withExtendedLifetime(built) {} }
            }
            return
        }
        if model.needsRebuild(for: request, metadataToken: metadataToken, directoryNames: directoryNames) {
            HomeFolderIndexPass.parked.finishedWalkWasUsed()
            if self.request == request {
                HomeDiscoveryFolderIndexCache.shared.store(
                    builtIndex,
                    for: reuseKey,
                    spokenWordSongIDs: spokenWordSongIDs,
                    directoryNames: directoryNames,
                    sharesLibraryIndex: sharesLibraryIndex
                )
            }
            publish(
                builtIndex,
                prewarmed: prewarmed,
                resolvedPins: resolvedPins,
                request: request,
                metadataToken: metadataToken,
                directoryNames: directoryNames,
                spokenWordSongIDs: spokenWordSongIDs
            )
        } else {
            for id in pendingMetadataIDs {
                if let song = library.unobservedVisibleSong(id: id) { model.updateMetadata(song: song) }
            }
            pendingMetadataIDs.removeAll()
        }
    }

    private func awaitOrStartCoalescedBuild(
        passKey: HomeFolderIndexPass.Key,
        request: HomeDiscoveryModel.Request,
        directoryNames: [String: [String: String]],
        spokenWordSongIDs: Set<String>,
        catalogReader: LibraryCatalogReader
    ) async -> HomeDiscoveryInFlightIndexBuild.BuiltOutput? {
        let waiterID = UUID()
        let inFlight: HomeDiscoveryInFlightIndexBuild
        if let existing = model.inFlightIndexBuild, existing.key == passKey {
            inFlight = existing
            inFlight.waiters.insert(waiterID)
            if requiresIndex { LibraryPasses.gate.expedite("home.folders") }
        } else {
            if let stale = model.inFlightIndexBuild, stale.waiters.isEmpty {
                stale.task.cancel()
                model.inFlightIndexBuild = nil
            }
            let coverCatalog = library.catalogHost?.mirror.readableCatalog
            let pins = HomeFolderCoverPrewarm.Pins.current()
            let collectionSnapshot = library.appleMusicFolderSnapshot()
            let descriptors = request.sources
            let appleMusicName = String(localized: "apple_music_library_section")
            let sourceName = String(localized: "source_label")
            var providers: [String: ProviderInput] = [:]
            for source in sourcesStore.allSources {
                guard source.type.usesProviderFolderHierarchy else { continue }
                providers[source.id] = ProviderInput(
                    items: scanService.libraryFolderSyncIndex(for: source.id),
                    rootNames: directoryNames[source.id] ?? [:],
                    indexedRoots: source.type.isServerLibrary || source.type == .upnp
                )
            }
            let urgency: LibraryPassGate.Urgency = model.index == nil ? .awaited : .refreshing
            let startsImmediately = requiresIndex
            let priority: TaskPriority = requiresIndex ? .userInitiated : .utility
            let worker = Task.detached(priority: priority) {
                [descriptors, providers, spokenWordSongIDs, catalogReader] () async
                    -> HomeDiscoveryInFlightIndexBuild.BuiltOutput? in
                guard let ticket = await (startsImmediately
                    ? LibraryPasses.gate.begin(as: "home.folders")
                    : LibraryPasses.gate.admit(urgency, as: "home.folders")) else { return nil }
                defer {
                    if Task.isCancelled, HomeFolderIndexPass.parked.holdsWalk {
                        ticket.pause()
                    } else {
                        ticket.finish()
                    }
                }
                let job = HeavyJobLedger.begin("home.folders")
                defer { HeavyJobLedger.end(job) }
                guard !Task.isCancelled else { return nil }
                do {
                    let index = try await { () async throws -> LibraryFolderIndex? in
                        guard let collectionSongs = await LibraryFolderCatalogSongs.appleMusicSongs(
                            collectionSnapshot, scope: .visible, reader: catalogReader
                        ) else { return nil }
                        let collections = collectionSnapshot.collections(availableSongs: collectionSongs)
                        var configured: [LibraryFolderSourceDescriptor] = []
                        configured.reserveCapacity(descriptors.count)
                        for descriptor in descriptors {
                            guard let provider = providers[descriptor.sourceID] else {
                                configured.append(descriptor)
                                continue
                            }
                            guard let attached = descriptor.attachingProviderHierarchy(
                                syncIndex: provider.items,
                                rootDisplayNames: provider.rootNames,
                                usesIndexedRoots: provider.indexedRoots,
                                isCancelled: { Task.isCancelled }
                            ) else { return nil }
                            configured.append(attached)
                        }
                        let virtualSourceIDs = Set(collections.filter { $0.kind == .librarySongs }.map(\.sourceID))
                        let memorySongs = virtualSourceIDs.isEmpty
                            ? [] : collectionSongs.filter { virtualSourceIDs.contains($0.sourceID) }
                        return try await catalogReader.homeFolderIndex(passKey) { [configured] catalog in
                            LibraryFolderIndexBuild(
                                sources: configured,
                                catalog: LibraryFolderCatalogInput(
                                    catalog: catalog, kinds: nil, ordersSpokenWordLikeShelf: !spokenWordSongIDs.isEmpty
                                ),
                                unlistedSource: { sourceID in
                                    LibraryFolderUnlistedSource.descriptor(
                                        sourceID: sourceID, appleMusicName: appleMusicName, genericName: sourceName
                                    )
                                },
                                memorySongs: memorySongs,
                                virtualCollections: collections,
                                spokenWordSongIDs: spokenWordSongIDs
                            )
                        }
                    }()
                    guard !Task.isCancelled, let index else { return nil }
                    let prewarmed = HomeFolderCoverPrewarm.covers(
                        for: index, catalog: coverCatalog, pins: pins
                    ) { Task.isCancelled }
                    return (index, prewarmed, HomeFolderResolvedPins(pins, in: index))
                } catch is CancellationError {
                    return nil
                } catch {
                    plog("⚠️ Home folder index from catalog failed: \(error)")
                    return nil
                }
            }
            let created = HomeDiscoveryInFlightIndexBuild(key: passKey, task: worker)
            created.waiters.insert(waiterID)
            model.inFlightIndexBuild = created
            inFlight = created
        }

        let modelBox = UncheckedMainActorBox(model)
        let flightBox = UncheckedMainActorBox(inFlight)
        let result = await withTaskCancellationHandler {
            await inFlight.task.value
        } onCancel: {
            Task { @MainActor in
                let activeModel = modelBox.value
                let activeFlight = flightBox.value
                activeFlight.waiters.remove(waiterID)
                if activeFlight.waiters.isEmpty {
                    activeFlight.task.cancel()
                    if activeModel.inFlightIndexBuild === activeFlight {
                        activeModel.inFlightIndexBuild = nil
                    }
                }
            }
        }
        inFlight.waiters.remove(waiterID)
        if inFlight.waiters.isEmpty, model.inFlightIndexBuild === inFlight {
            model.inFlightIndexBuild = nil
        }
        return result
    }

    /// 存着照眼下这份输入建好的索引时直接用它，只在后台挑一遍卡片封面。
    private func publishCachedIndexIfAvailable(
        request: HomeDiscoveryModel.Request,
        directoryNames: [String: [String: String]]
    ) async -> Bool {
        let metadataToken = library.songReplacementToken
        let spokenWordSongIDs = library.spokenWordSongIDs
        guard let cachedIndex = HomeDiscoveryFolderIndexCache.shared.index(
            for: folderIndexReuseKey(replacementToken: metadataToken, request: request),
            spokenWordSongIDs: spokenWordSongIDs,
            directoryNames: directoryNames,
            sharesLibraryIndex: library.nonMusicSongIDs.isEmpty && directoryNames.values.allSatisfy(\.isEmpty)
        ) else { return false }
        pendingMetadataIDs.removeAll()
        let coverCatalog = library.catalogHost?.mirror.readableCatalog
        let pins = HomeFolderCoverPrewarm.Pins.current()
        let priority: TaskPriority = requiresIndex ? .userInitiated : .utility
        let task = Task.detached(priority: priority) {
            (HomeFolderCoverPrewarm.covers(for: cachedIndex, catalog: coverCatalog, pins: pins) { Task.isCancelled },
             HomeFolderResolvedPins(pins, in: cachedIndex))
        }
        let (prewarmed, resolvedPins) = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        // 取消或请求换了也算处理过：调用方别再拿过期的输入去建一份。
        guard !Task.isCancelled,
              scenePhase == .active || HomeDiscoveryModel.isApplicationForegroundActive,
              self.request == request || model.awaitsFirstIndex(requiresIndex: requiresIndex) else {
            Task.detached(priority: .utility) { withExtendedLifetime((cachedIndex, prewarmed, resolvedPins)) {} }
            return true
        }
        publish(
            cachedIndex,
            prewarmed: prewarmed,
            resolvedPins: resolvedPins,
            request: request,
            metadataToken: metadataToken,
            directoryNames: directoryNames,
            spokenWordSongIDs: spokenWordSongIDs
        )
        return true
    }

    private func folderIndexReuseKey(
        replacementToken: UUID,
        request: HomeDiscoveryModel.Request
    ) -> LibraryFolderIndexReuseKey {
        LibraryFolderIndexReuseKey(
            songsRevision: library.musicSongsRevision,
            collectionRevision: library.visibleSongCollectionRevision,
            replacementToken: replacementToken,
            virtualCollectionRevision: library.playlistCollectionRevision,
            hierarchyRevision: scanService.folderHierarchyRevision,
            sources: request.sources,
            catalogRevision: library.folderIndexCatalogRevision
        )
    }

    /// 发布之后把等待期间到的标签替换补上。
    private func publish(
        _ index: LibraryFolderIndex,
        prewarmed: HomeFolderCoverPrewarm.Covers,
        resolvedPins: HomeFolderResolvedPins,
        request: HomeDiscoveryModel.Request,
        metadataToken: UUID,
        directoryNames: [String: [String: String]],
        spokenWordSongIDs: Set<String>
    ) {
        let patchedMetadataToken = pendingMetadataIDs.isEmpty ? metadataToken : model.handledMetadataToken
        model.publish(
            index: index,
            songs: prewarmed.songsByID,
            covers: prewarmed.covers,
            pinnedNodeIDs: prewarmed.pinnedNodeIDs,
            request: request,
            metadataToken: metadataToken,
            directoryNames: directoryNames,
            spokenWordSongIDs: spokenWordSongIDs,
            resolvedPins: resolvedPins
        )
        for id in pendingMetadataIDs {
            if let song = library.unobservedVisibleSong(id: id) { model.updateMetadata(song: song) }
        }
        model.handledMetadataToken = patchedMetadataToken
        pendingMetadataIDs.removeAll()
    }
}

private struct UncheckedMainActorBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
