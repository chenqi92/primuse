import Foundation
import PrimuseKit

// MARK: - 「为你推荐」的呈现只在输入变了时重算

extension HomeForYouPresentation {
    /// 不可观察的那几样输入:这一排候选、推荐单位、要不要让开情景推荐那张、选的场景(存在本机设置里)。
    /// 其余输入(专辑推荐、曲库里的专辑、智能服务的设置与结果)都是可观察的,由 `ObservedDerivation` 跟着。
    struct Inputs: Equatable {
        let results: [MusicDiscoveryResult]
        let unit: AIRecommendationUnit
        let excludesCurrentAlbumPick: Bool
        let scene: String?
    }

    /// 输入没变时给上次算好的那份:`body` 因为别的原因重跑(上层重画、后台里无关的属性变了)时不再重排、
    /// 不再逐张查专辑。显示的内容与顺序和每次现算的一样。
    static func cached(
        in derivation: ObservedDerivation<Inputs, HomeForYouPresentation>,
        results: [MusicDiscoveryResult],
        unit: AIRecommendationUnit,
        excludesCurrentAlbumPick: Bool,
        library: MusicLibrary,
        intelligence: MusicIntelligenceService,
        feed: HomeForYouAIFeed
    ) -> HomeForYouPresentation {
        let inputs = Inputs(
            results: results, unit: unit, excludesCurrentAlbumPick: excludesCurrentAlbumPick,
            scene: UserDefaults.standard.string(forKey: HomeForYouAIFeed.sceneKey)
        )
        return derivation.value(for: inputs) {
            // 曲库目录还答不了时专辑查不到、这一份里少了专辑;目录一有变化就重算(查得到之后补回来)。
            _ = library.catalogHost?.revisions.albums
            return HomeForYouPresentation(
                results: results, unit: unit, excludesCurrentAlbumPick: excludesCurrentAlbumPick,
                library: library, intelligence: intelligence, feed: feed
            )
        }
    }
}
