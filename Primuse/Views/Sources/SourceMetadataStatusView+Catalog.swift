import SwiftUI
import PrimuseKit

/// 「元数据状态」页在歌曲模型不在内存里时的数据(U12):待办列表、页面头上的计数、每行能不能「重读标签」从曲库目录算
/// (`MetadataBackfillService.catalogStatusDisplay`),页面不再占用模型。模型在内存里时一切照原来(整库数组、服务里的计数、
/// 逐行问服务)。目录答不了(读不了、读失败)时这一次占用模型、装回来按原来的算法算,装不回来就是 nil:页面留着上一份。
/// 第一份答案到之前页面盖一层加载(`sourceMetadataStatusPage`),不先摆「没有待办」。
@MainActor
@Observable
final class SourceMetadataCatalogStatus {
    /// 每个源最近一份目录的答案(页面开着时;页面走了就放掉)。
    @ObservationIgnored private var answers: [String: MetadataBackfillService.CatalogStatusDisplay] = [:]
    /// 这次打开以来答过的源(哪条路答的都算)。
    private(set) var answered: Set<String> = []
    /// 答案换了就加一:读计数、读「能不能重读」的行据此重画。
    private(set) var revision = 0

    init() {}
}

extension SourceMetadataCatalogStatus {
    static let shared = SourceMetadataCatalogStatus()

    /// 页面的待办列表。模型在内存里同原来(`loadStatusDisplayItems`);不在时从目录算;目录答不了时占用模型、装回来先对一次账
    /// 再按原来的算(同页面强制刷新那一步)。nil:答不了,页面留着上一份。
    func items(_ sourceID: String, backfill: MetadataBackfillService) async -> [MetadataBackfillStatusDisplayItem]? {
        let library = backfill.library
        if library.isReady { return record(sourceID, await backfill.loadStatusDisplayItems(forSource: sourceID), answer: nil) }
        if let answer = await backfill.catalogStatusDisplay(forSource: sourceID) {
            return record(sourceID, answer.items, answer: answer)
        }
        guard !Task.isCancelled, let hold = await SongModelArrayRead.hold(library) else { return nil }
        defer { hold.end() }
        await backfill.refreshStatusSnapshotOffMain()
        return record(sourceID, await backfill.loadStatusDisplayItems(forSource: sourceID), answer: nil)
    }

    /// 页面头上那几个数:有目录的答案时用它,否则同原来读服务里对过账的那一份。
    func summary(_ sourceID: String, backfill: MetadataBackfillService) -> MetadataBackfillSourceSummary {
        _ = revision
        if !backfill.library.isReady, let answer = answers[sourceID] { return answer.summary }
        return backfill.sourceStatusSummary(forSource: sourceID)
    }

    /// 这一行能不能「重读标签」:有目录的答案时查它(那一遍里定好的),否则同原来问服务。
    func canReread(songID: String, expectedSourceID: String, backfill: MetadataBackfillService) -> Bool {
        _ = revision
        if !backfill.library.isReady, let answer = answers[expectedSourceID] {
            return answer.rereadableSongIDs.contains(songID)
        }
        return backfill.canRereadTags(songID: songID, expectedSourceID: expectedSourceID)
    }

    /// 页面走了:这个源的答案放掉,下次打开重新答。
    func forget(_ sourceID: String) {
        answers[sourceID] = nil
        answered.remove(sourceID)
        revision &+= 1
    }

    private func record(
        _ sourceID: String, _ items: [MetadataBackfillStatusDisplayItem], answer: MetadataBackfillService.CatalogStatusDisplay?
    ) -> [MetadataBackfillStatusDisplayItem] {
        answers[sourceID] = answer
        answered.insert(sourceID)
        revision &+= 1
        return items
    }
}

extension View {
    /// 元数据状态页的外壳(三处打开它的地方共用):模型不在内存里、这个源还没答出来时盖一层加载;页面走了放掉答案。
    /// 不再替页面占用模型(U12;原来是 `.songModelPage(keepsInputOnRelease: true)`),答不了的那一次在取列表时占用。
    func sourceMetadataStatusPage(sourceID: String) -> some View {
        modifier(SourceMetadataStatusPageModifier(sourceID: sourceID))
    }
}

private struct SourceMetadataStatusPageModifier: ViewModifier {
    let sourceID: String
    @Environment(MusicLibrary.self) private var library
    @State private var status = SourceMetadataCatalogStatus.shared

    func body(content: Content) -> some View {
        content
            .overlay {
                if !library.isReady, !status.answered.contains(sourceID) {
                    ZStack {
                        Rectangle().fill(.background).ignoresSafeArea()
                        ProgressView()
                    }
                }
            }
            .onDisappear { status.forget(sourceID) }
    }
}
