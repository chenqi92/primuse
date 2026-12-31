import Foundation
import Observation
import PrimuseKit
import SwiftUI

struct SourceOfflineDownloadRequest: Identifiable {
    let id = UUID()
    let source: MusicSource
    let songs: SourceCacheSongs
    let estimate: SourceManager.OfflineSourceCacheEstimate
}

struct SourceOfflineDownloadRun: Identifiable {
    let id = UUID()
    let sourceID: String
    let estimate: SourceManager.OfflineSourceCacheEstimate
}

struct SourceOfflineDownloadCompletion: Identifiable {
    let id = UUID()
    let sourceName: String
    let result: OfflineDownloadBatchResult
}

/// 整源下载要用户点头或看一眼的几件事。
enum SourceOfflineDownloadPrompt: Identifiable {
    case confirm(SourceOfflineDownloadRequest)
    case completed(SourceOfflineDownloadCompletion)
    /// 停的可能是另一个源的下载(见 `SourceOfflineDownloadEntry.blockedByAnotherSource`),所以带上名字。
    case stop(sourceID: String, sourceName: String)
    case offlineMode(MusicSource)

    var id: String {
        switch self {
        case .confirm(let request): "source-download-confirm-\(request.id.uuidString)"
        case .completed(let completion): "source-download-completed-\(completion.id.uuidString)"
        case .stop(let sourceID, _): "source-download-stop-\(sourceID)"
        case .offlineMode(let source): "source-download-offline-\(source.id)"
        }
    }
}

/// 整源下载从点下去到收尾的状态。来源页建一份,从它点进去的详情页也用这一份:列表上开始估算、到详情页上再点,
/// 说的是同一次,不会弹出两张确认框,两轮也不会互相顶掉;在详情页上开始的,退回列表照样看得到结果。
@MainActor
@Observable
final class SourceOfflineDownloadFlow {
    private(set) var prompt: SourceOfflineDownloadPrompt?
    private(set) var preparingSourceID: String?
    private(set) var run: SourceOfflineDownloadRun?
    @ObservationIgnored private var preparation: Task<Void, Never>?

    init() {}

    /// 来源页连同这份状态一起没了,估算不必再跑完。已经开始的下载不归这里停。
    deinit { preparation?.cancel() }
}

extension SourceOfflineDownloadFlow {
    struct Services {
        let library: MusicLibrary
        let sourceManager: SourceManager
        let sourcesStore: SourcesStore
    }

    /// 入口摆在哪里:看得见的按钮,还是长按菜单(本机源在那里也给,见 `SourceOfflineDownloadEntryPolicy`)。
    enum Placement {
        case button
        case contextMenu
    }

    func entry(
        for source: MusicSource,
        placement: Placement = .button,
        library: MusicLibrary,
        sourceManager: SourceManager
    ) -> SourceOfflineDownloadEntry {
        let playable = SourceCachePlayableSources.shared
        return SourceOfflineDownloadEntryPolicy.resolve(
            source: source,
            hasPlayableSongs: placement == .contextMenu
                ? playable.hasPlayableSongs(source.id, library: library)
                : playable.hasPlayableSongsToOffer(source, library: library),
            cloudBackedLocalSourceIDs: sourceManager.cloudBackedLocalSourceIDs,
            offersLocalOriginals: placement == .contextMenu,
            isManuallyOffline: sourceManager.isSourceManuallyOffline(source),
            preparingSourceID: preparingSourceID,
            locallyTrackedBatchSourceID: run?.sourceID,
            activeBatchSourceIDs: sourceManager.activeOfflineSourceCacheSourceIDs,
            isDownloadingRootFolder: sourceManager.isDownloadingRootFolder(sourceID: source.id)
        )
    }

    /// 刚确认、还没登记上的那一下也算。
    func hasActivity(sourceID: String, sourceManager: SourceManager) -> Bool {
        preparingSourceID == sourceID || run?.sourceID == sourceID || sourceManager.isDownloadingWholeSource(sourceID)
    }

    /// 点了入口。`entry` 是点的那一刻界面上画着的样子。
    func tap(_ entry: SourceOfflineDownloadEntry, source: MusicSource, services: Services) {
        switch entry {
        case .hidden, .downloading(canStop: false):
            break
        case .available:
            request(source, services: services)
        case .preparing:
            cancelPreparation()
        case .offlineMode:
            prompt = .offlineMode(source)
        case .downloading(canStop: true):
            prompt = .stop(sourceID: source.id, sourceName: source.name)
        case .blockedByAnotherSource(let sourceID):
            prompt = .stop(sourceID: sourceID, sourceName: services.sourcesStore.source(id: sourceID)?.name ?? "")
        }
    }

    /// 估算这个源要下多少,估好了弹确认框。正在估算别的源的换成这一个。
    func request(_ source: MusicSource, services: Services) {
        preparation?.cancel()
        preparingSourceID = source.id
        let sourceID = source.id
        let library = services.library
        let sourceManager = services.sourceManager
        let sourcesStore = services.sourcesStore
        let songs = SourceCacheSongs.forSource(sourceID, library: library)
        preparation = Task { @MainActor [weak self] in
            var prepared: (songs: SourceCacheSongs, estimate: SourceManager.OfflineSourceCacheEstimate)?
            if await Self.confirmsPlainHTTP(sourceID: sourceID, sourcesStore: sourcesStore) != nil {
                // 在后台成批探测,结果不往逐首状态表里留(原来为整源每首留一份状态与歌曲副本)。
                prepared = await songs.prepared(library: library, sourceManager: sourceManager)
            }
            guard !Task.isCancelled, let self, self.preparingSourceID == sourceID else { return }
            self.preparingSourceID = nil
            self.preparation = nil
            // 没同意走明文连接、等待期间源被删/停用、或模型不在内存里而目录答不出(nil):不弹确认框,什么都不下。
            guard let prepared,
                  let liveSource = SourceLiveActionPolicy.actionableSource(id: sourceID, in: sourcesStore) else {
                return
            }
            self.prompt = .confirm(SourceOfflineDownloadRequest(
                source: liveSource, songs: prepared.songs, estimate: prepared.estimate
            ))
        }
    }

    func cancelPreparation() {
        preparation?.cancel()
        preparation = nil
        preparingSourceID = nil
    }

    /// 来源页真的离开了(不是被详情页盖住):不再估算,也不留着提示等下次弹。
    func ownerDidLeave() {
        cancelPreparation()
        prompt = nil
    }

    func start(_ request: SourceOfflineDownloadRequest, sourceManager: SourceManager) {
        // 确认框开着的时候别处(另一个窗口、「浏览文件夹」)已经开始下这个源了,就不再顶掉那一轮。
        guard !sourceManager.isDownloadingWholeSource(request.source.id) else { return }
        let run = SourceOfflineDownloadRun(sourceID: request.source.id, estimate: request.estimate)
        self.run = run
        Task { @MainActor [weak self] in
            let result = await request.songs.download(
                sourceID: request.source.id,
                sourceName: request.source.name,
                sourceManager: sourceManager
            )
            guard let self, self.run?.id == run.id else { return }
            self.run = nil
            // 自己点了停止,或被同一个源的另一轮顶掉(那一轮还在下):没下完的不算失败,不弹「部分失败」。
            guard !result.wasCancelled,
                  !sourceManager.activeOfflineSourceCacheSourceIDs.contains(request.source.id) else { return }
            self.prompt = .completed(SourceOfflineDownloadCompletion(sourceName: request.source.name, result: result))
        }
    }

    /// 确认之后、SourceManager 登记这一轮之前的那一下:按确认时的估算给出起点,不逐首去查状态。
    /// 登记批次与这一轮的计数是同一步,登记了就读那份计数,用不到这里。
    func startingProgress(sourceID: String) -> SourceCacheProgressState? {
        guard let run, run.sourceID == sourceID else { return nil }
        // 起点:已在本机的算完成,上次失败的算失败,还没开始下,下到的字节为 0。
        return SourceCacheProgressState(
            handledCount: run.estimate.alreadyCachedCount + run.estimate.failedCount,
            completedCount: run.estimate.alreadyCachedCount,
            failedCount: run.estimate.failedCount,
            totalCount: run.estimate.totalCount,
            downloadedKnownBytes: 0,
            estimatedKnownBytes: run.estimate.knownBytes,
            unknownCount: run.estimate.unknownCount
        )
    }

    /// 恢复联网,再按那时的样子走下去。全局和单源两个开关任一开着都算离线,只关一个的话每首歌都会失败。
    func leaveOfflineMode(for source: MusicSource, services: Services) {
        let sourceManager = services.sourceManager
        if sourceManager.isGlobalOfflineMode { sourceManager.setGlobalOfflineMode(false) }
        if sourceManager.isSourceManuallyOffline(source) {
            sourceManager.setSourceManuallyOffline(false, sourceID: source.id)
        }
        let current = entry(for: source, placement: .contextMenu, library: services.library, sourceManager: sourceManager)
        switch current {
        case .available, .blockedByAnotherSource:
            tap(current, source: source, services: services)
        case .hidden, .offlineMode, .preparing, .downloading:
            break
        }
    }

    /// 明文 HTTP 的源先问过再连;有几条线路就问几条。每次等待返回后只看仓库里的实时源，
    /// 源升级到 HTTPS、改地址、停用或删除后不再拿旧拷贝的明文地址继续弹窗。
    private static func confirmsPlainHTTP(sourceID: String, sourcesStore: SourcesStore) async -> MusicSource? {
        var asked = Set<String>()
        while true {
            guard !Task.isCancelled,
                  let liveSource = SourceLiveActionPolicy.actionableSource(id: sourceID, in: sourcesStore) else {
                return nil
            }
            guard let target = liveSource.untrustedPlainHTTPTarget, asked.insert(target).inserted else {
                return liveSource
            }
            guard await SSLTrustStore.shared.requestInsecureHTTPTrust(domain: target) else {
                return nil
            }
        }
    }
}

// MARK: - 弹窗

extension SourceOfflineDownloadFlow {
    /// 弹窗收起了。只清掉收起的那一条:它的按钮可能已经换上了下一条提示。
    func promptDidClose(id: String) {
        guard prompt?.id == id else { return }
        prompt = nil
    }

    func alert(for prompt: SourceOfflineDownloadPrompt, services: Services) -> SourceAlertContent {
        switch prompt {
        case .confirm(let request):
            SourceAlertContent(
                title: Text("source_cache_all_title"),
                message: Text(SourceOfflineDownloadText.confirmationMessage(for: request)),
                action: .init(title: Text("source_cache_all_confirm")) {
                    self.start(request, sourceManager: services.sourceManager)
                }
            )
        case .completed(let completion):
            SourceAlertContent(
                title: Text(SourceOfflineDownloadText.completionTitle(for: completion.result)),
                message: Text(SourceOfflineDownloadText.completionMessage(for: completion)),
                close: Text("done")
            )
        case .stop(let sourceID, let sourceName):
            SourceAlertContent(
                title: Text(String(format: String(localized: "source_cache_stop_title_format"), sourceName)),
                message: Text("source_cache_stop_message"),
                action: .init(title: Text("source_cache_stop_action"), isDestructive: true) {
                    services.sourceManager.stopWholeSourceDownload(sourceID: sourceID)
                }
            )
        case .offlineMode(let source):
            SourceAlertContent(
                title: Text("source_card_status_offline_mode"),
                message: Text("offline_mode_desc"),
                action: .init(title: Text(LocalizedStringKey(
                    services.sourceManager.isGlobalOfflineMode
                        ? "offline_mode_turn_off_global" : "offline_mode_go_online_source"
                ))) {
                    self.leaveOfflineMode(for: source, services: services)
                }
            )
        }
    }
}

/// 详情页和 Mac 来源页弹下载提示的地方,顺带把这份状态放进环境给详情页那一行用。
/// 手机、平板的来源页不用它:那一页的提示和它自己的几种警告框共用一处(`SourcesContentView.coordinatedSourceAlert`)。
///
/// 提示一律排进 `AppAlertCoordinator`:明文连接、证书的提示也走那里,两张警告框不能一张没收完就弹另一张。每一处弹的地方各排各的号:
/// 正在退回列表时来了提示,这里让出去之后列表那一处接着弹,不会因为号被一起撤掉而再也不出来。
/// 从详情页往里走(子文件夹、标签状态)、或页面上开着「编辑」「登录」时只让出弹窗位,估算照常跑完,回来再弹(见 `SourceAlertQueue`)。
struct SourceOfflineDownloadPrompts: ViewModifier {
    let flow: SourceOfflineDownloadFlow

    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @State private var presenterID = UUID()

    func body(content: Content) -> some View {
        content
            .environment(flow)
            .sourceAlert(item: presentedPrompt) { prompt in
                flow.alert(for: prompt, services: SourceOfflineDownloadFlow.Services(
                    library: library, sourceManager: sourceManager, sourcesStore: sourcesStore
                ))
            }
            .sourceAlertQueue(flow.prompt.map { queueID(for: $0) })
    }

    private func queueID(for prompt: SourceOfflineDownloadPrompt) -> String {
        "\(prompt.id)@\(presenterID.uuidString)"
    }

    private var presentedPrompt: Binding<SourceOfflineDownloadPrompt?> {
        Binding(
            get: {
                guard let prompt = flow.prompt,
                      AppAlertCoordinator.shared.activeRequest == .sourceOperation(queueID(for: prompt)) else { return nil }
                return prompt
            },
            set: { newValue, _ in
                // 只收自己排的号:另一处可能已经接着弹了。
                guard newValue == nil,
                      case .sourceOperation(let id) = AppAlertCoordinator.shared.activeRequest,
                      id.hasSuffix(presenterID.uuidString) else { return }
                if let prompt = flow.prompt, queueID(for: prompt) == id {
                    flow.promptDidClose(id: prompt.id)
                }
                AppAlertCoordinator.shared.finish(.sourceOperation(id))
            }
        )
    }
}

extension View {
    func sourceOfflineDownloadPrompts(_ flow: SourceOfflineDownloadFlow) -> some View {
        modifier(SourceOfflineDownloadPrompts(flow: flow))
    }
}
