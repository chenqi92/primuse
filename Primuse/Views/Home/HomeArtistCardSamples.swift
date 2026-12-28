import MusicKit
import PrimuseKit
import SwiftUI

/// 一张人像卡片是什么样：颜色从哪来、图是什么形状。
struct HomeArtistCardSample: Equatable, Sendable {
    let source: HomeArtistCardTone.Source
    /// 图的宽除以高。一张图都没有时是 nil，卡片上写首字。
    let aspectRatio: Double?

    var hasPicture: Bool { aspectRatio != nil }
}

extension ArtworkImagePreference {
    /// 宽除以高。MusicKit 自己画的封面总是铺成方的；没有宽高的坏图等于没有图。
    var aspectRatio: Double? {
        guard let size = image?.size else { return 1 }
        return size.width > 0 && size.height > 0 ? Double(size.width / size.height) : nil
    }
}

/// 每位艺术家的人像卡片上次是什么样，在卡片外面记一份：滑出去的卡片、换过筛选的首页会整个重建，第一帧就照这一份画。
/// 没有图的也记，不然每次重建都先空一下再露出首字。
///
/// 取色和别处的封面色是同一套（`ThemeService.extractDominantColor`），量的就是卡片正在显示的那张图，不为它另外读盘、
/// 下载；在后台算，同一张图不重复算。最多记 64 位，首页最多摆 20 位。
@MainActor
final class HomeArtistCardSamples {
    static let shared = HomeArtistCardSamples()

    private struct Entry {
        var sample: HomeArtistCardSample?
        /// `sample` 是从哪张图量来的。只用来认是不是同一张图，不把照片留在内存里。
        weak var picture: PlatformImage?
        /// 最后报上来的是第几号，见 `beginReport`。
        var report = 0
    }

    private let capacity: Int
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var reports = 0

    init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    func sample(for artistID: String) -> HomeArtistCardSample? {
        entries[artistID]?.sample
    }

    /// 这位的卡片上刚摆出一张图：量它的颜色和形状，记下来。
    func sample(for artistID: String, picture: ArtworkImagePreference) async -> HomeArtistCardSample {
        let report = beginReport(for: artistID)
        if let image = picture.image, let entry = entries[artistID], entry.picture === image, let sample = entry.sample {
            return sample
        }
        let pixels = picture.image?.platformCGImage
        let artwork = picture.musicKit?.artwork
        let source = await Task.detached(priority: .utility) { () -> HomeArtistCardTone.Source in
            if let pixels { return Self.source(ofPixels: pixels) }
            return Self.source(ofMusicKit: artwork)
        }.value
        let sample = HomeArtistCardSample(source: source, aspectRatio: picture.aspectRatio)
        // 借来的封面先到、照片后到，先开始量的不一定先量完：记下的只能是最后报上来的那张。
        if entries[artistID]?.report == report {
            entries[artistID] = Entry(sample: sample, picture: picture.image, report: report)
        }
        return sample
    }

    /// 这位一张图都没有：颜色按名字定。还在量的那张已经不在了，量完也不记。
    func sampleWithoutPicture(for artistID: String, name: String) -> HomeArtistCardSample {
        let report = beginReport(for: artistID)
        let sample = HomeArtistCardSample(source: .name(name), aspectRatio: nil)
        entries[artistID] = Entry(sample: sample, report: report)
        return sample
    }

    /// 每报上来一次编一个号，后来的号大。记满了先扔最早的一位。
    private func beginReport(for artistID: String) -> Int {
        if entries[artistID] == nil {
            if order.count >= capacity { entries[order.removeFirst()] = nil }
            order.append(artistID)
        }
        reports &+= 1
        entries[artistID, default: Entry()].report = reports
        return reports
    }

    private nonisolated static func source(ofPixels pixels: CGImage) -> HomeArtistCardTone.Source {
        guard let result = ThemeService.extractDominantColor(from: PlatformImage.fromCGImage(pixels)),
              let color = ThemeService.liquidColor(from: result.accent) else { return .colorless }
        return .picture(color)
    }

    /// MusicKit 自己画的封面读不出像素，但随封面给了几种颜色，不用另外去要。背景色占得最多，排在最前；
    /// 资料库里的条目可能一种都没给，那就不上颜色。
    private nonisolated static func source(ofMusicKit artwork: MusicKit.Artwork?) -> HomeArtistCardTone.Source {
        let colors: [CGColor?] = [
            artwork?.backgroundColor, artwork?.primaryTextColor, artwork?.secondaryTextColor,
            artwork?.tertiaryTextColor, artwork?.quaternaryTextColor,
        ]
        return HomeArtistCardTone.Source(artworkColors: colors.compactMap { color -> LiquidBackdropColor? in
            guard let color else { return nil }
            return ThemeService.liquidColor(from: Color(cgColor: color))
        })
    }
}
