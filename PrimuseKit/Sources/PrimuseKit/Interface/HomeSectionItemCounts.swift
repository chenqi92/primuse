import Foundation

// 首页各区块摆几项。首页本体、加载骨架和编辑条上的数都从这里取：编辑条写的就是首页此刻摆的，加减也从它起步。

extension HomeSectionLayoutPolicy {
    /// 没单独调过条目数时，这一块照这种样式摆几项；按 iPad 那档排的，一行、一排都放得下更多。
    /// 铺成网格的在更宽的画布上还会把最后一行补满，见 `HomeGridPolicy.automaticItemCount`。
    public static func defaultItemCount(
        for section: HomeSectionKind, style: HomeSectionLayoutStyle, usesPadMetrics: Bool
    ) -> Int {
        switch (section, style) {
        case (.recentlyAdded, .grid), (.playlists, .grid): usesPadMetrics ? 12 : 6
        case (.recentlyAdded, .carousel), (.playlists, .carousel): usesPadMetrics ? 16 : 12
        case (.recentlyAdded, .list), (.recentlyAddedSongs, .list): usesPadMetrics ? 8 : 6
        case (.playlists, .list): usesPadMetrics ? 5 : 4
        // 网格三列三行；横排两行，铺一屏多一点。
        case (.recentlyAddedSongs, .grid): usesPadMetrics ? 12 : 9
        case (.topArtists, _): usesPadMetrics ? 16 : 8
        case (.continueListening, .list), (.forYou, .list): usesPadMetrics ? 8 : 5
        default: defaultItemCount(for: section)
        }
    }
}

extension HomeGridPolicy {
    /// 没单独调过条目数时，这一块在首页上此刻摆几项：编辑条上写的就是它。`gridWidth` 是它的网格在首页上多宽。
    public static func automaticItemCount(
        for section: HomeSectionKind, style: HomeSectionLayoutStyle, on canvas: HomeGridCanvas,
        gridWidth: Double, coverWidth: Double, artistStyle: HomeArtistStyle = .default
    ) -> Int {
        let base = HomeSectionLayoutPolicy.defaultItemCount(for: section, style: style, usesPadMetrics: canvas == .pad)
        // 「开始听」的网格连同第一张大卡一起凑整行，不走这里（`ListeningIntentShelfPolicy`）。
        guard style == .grid, section != .startListening,
              let range = HomeSectionLayoutPolicy.itemCountRange(for: section) else { return base }
        return tracks(for: section, on: canvas, coverWidth: coverWidth, artistStyle: artistStyle)
            .itemCount(chosen: nil, base: base, width: gridWidth, available: range.upperBound)
    }
}

extension HomeSectionLayoutConfiguration {
    /// 编辑条上的加减。`automatic` 是没调过时首页此刻摆几项；加减回这个数就删掉条目，首页又照屏幕宽度自己补满最后一行。
    public mutating func adjustItemCount(for section: HomeSectionKind, by delta: Int, automatic: Int) {
        guard let range = HomeSectionLayoutPolicy.itemCountRange(for: section) else { return }
        let next = min(max((itemCount(for: section) ?? automatic) + delta, range.lowerBound), range.upperBound)
        if next == automatic {
            clearItemCount(for: section)
        } else {
            setItemCount(next, for: section)
        }
    }
}
