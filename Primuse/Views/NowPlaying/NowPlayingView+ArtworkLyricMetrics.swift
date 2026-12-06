import PrimuseKit
import SwiftUI

/// 竖屏封面下那几行歌词的排版数值。播放页与设置里的样式预览共用。
extension NowPlayingView {
    /// 封面下歌词的字号:`.callout`(跟着系统字体大小)乘上设置里的倍数。
    static func artworkLyricFontSize(base: CGFloat, scale: Double) -> CGFloat {
        base * CGFloat(PlayerAppearancePreferences.artworkLyricsFontScale(scale))
    }

    /// 封面下歌词每一行的高度,字号的 1.5 倍(默认 16 号字、24 高)。
    static func artworkLyricLineHeight(fontSize: CGFloat) -> CGFloat {
        max(1, (fontSize * 1.5).rounded())
    }

    /// 封面下的歌词选了「自动」时最多排几行。
    static let artworkLyricMaximumRows = 8

    /// 封面下的歌词与上面歌名那几行之间至少空多少。
    static let artworkLyricHeadingGap: CGFloat = 14

    /// 「自动」时这块高度能排下几行,至少一行。
    static func artworkLyricRowCount(fitting height: CGFloat, lineHeight: CGFloat) -> Int {
        guard lineHeight > 0 else { return 1 }
        return min(max(1, (height / lineHeight).rounded(.down).finiteInt(or: 1)), artworkLyricMaximumRows)
    }
}
