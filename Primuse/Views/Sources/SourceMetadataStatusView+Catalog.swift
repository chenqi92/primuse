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

    func items(_ sourceID: String, backfill: MetadataBackfillService) async -> [MetadataBackfillStatusDisplayItem]? {
        guard let answer = await backfill.catalogStatusDisplay(forSource: sourceID) else { return nil }
        return record(sourceID, answer.items, answer: answer)
    }

    func summary(_ sourceID: String, backfill: MetadataBackfillService) -> MetadataBackfillSourceSummary {
        _ = revision
        if let answer = answers[sourceID] { return answer.summary }
        return backfill.sourceStatusSummary(forSource: sourceID)
    }

    func canReread(songID: String, expectedSourceID: String, backfill: MetadataBackfillService) -> Bool {
        _ = revision
        if let answer = answers[expectedSourceID] {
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
    /// 元数据状态页的外壳(三处打开它的地方共用):这个源还没答出来时盖一层加载;页面走了放掉答案。
    func sourceMetadataStatusPage(sourceID: String) -> some View {
        modifier(SourceMetadataStatusPageModifier(sourceID: sourceID))
    }
}

private struct SourceMetadataStatusPageModifier: ViewModifier {
    let sourceID: String
    @State private var status = SourceMetadataCatalogStatus.shared

    func body(content: Content) -> some View {
        content
            .overlay {
                if !status.answered.contains(sourceID) {
                    ZStack {
                        Rectangle().fill(.background).ignoresSafeArea()
                        ProgressView()
                    }
                }
            }
            .onDisappear { status.forget(sourceID) }
    }
}
