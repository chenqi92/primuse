#if os(tvOS)
import SwiftUI
import PrimuseKit

extension TVAlbum {
    var releaseDateText: String? { ArtistReleaseDate(tag: year)?.text }

    var artistAndReleaseDate: String {
        [artist, releaseDateText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

enum TVArtworkCardLayout {
    /// 系统 .card 聚焦后，放大和视差会让封面下沿越过原本的边界。
    static func captionTopPadding(forArtworkWidth width: CGFloat) -> CGFloat {
        max(24, (width * 0.085).rounded(.up))
    }
}

/// 专辑卡片(`TVAlbumCard`)上的专辑名与艺人怎么摆。
enum TVAlbumCardCaptionStyle {
    /// 封面下两行标题(留足两行的高度)加一行艺人:首页、搜索、艺人页这些横排照旧用它。
    case standard
    /// 经典首页推荐排的小方封面，专辑名和艺人排在右侧。
    case homePreview
    /// 封面下标题、艺人各一行:资料库专辑墙选了「始终显示」。
    case singleLine
    /// 封面下不写字,焦点落在哪张就在那张封面底部浮出:资料库专辑墙的「聚焦时显示」。
    case onFocus
    /// 分页时把常显文字叠在封面上,三行都能完整放下。
    case pageOverlay

    /// 资料库专辑墙(含年份墙)按「封面文字」的设置用哪一种。
    init(wallMode: TVLibraryCoverTitleMode) {
        switch wallMode {
        case .onFocus: self = .onFocus
        case .always: self = .singleLine
        }
    }
}

/// 卡片的封面。`.onFocus` 时封面底部多一层浮字(`TVAlbumCardFocusCaption`):它一直在视图树里,
/// 只按焦点改透明度,不占布局、不推开相邻的卡片;和封面一起被圆角裁、一起放大、随盒盖一起转。
/// 封面确定没有图、或者取了 `pendingCaptionDelay` 还没取到(只有音符占位)时浮字常显,一面墙的占位才分得出
/// 是哪张;源连不上时每张都要等很久才算取失败,以前这段时间整面墙都是没字的音符。
struct TVAlbumCardArtwork: View {
    static let pendingCaptionDelay: Duration = .milliseconds(450)

    let album: TVAlbum
    let width: CGFloat
    let style: TVAlbumCardCaptionStyle
    let focused: Bool
    let title: String
    let subtitle: String
    /// 封面取到了没有;nil 是还在取。
    @State private var hasArtwork: Bool?
    /// 还在取的封面已经等过 `pendingCaptionDelay`:快速滑过时有图的卡片不会先闪一下字。
    @State private var pendingLongEnough = false

    var body: some View {
        if style == .pageOverlay {
            TVArtworkView(album: album, size: width)
                .overlay {
                    TVAlbumCardFocusCaption(title: title, subtitle: subtitle, size: width, isVisible: true, compact: true)
                }
        } else if style == .onFocus {
            TVArtworkView(album: album, size: width, onResolutionChange: { resolved in
                if hasArtwork != resolved { hasArtwork = resolved }
            })
            .overlay {
                TVAlbumCardFocusCaption(
                    title: title, subtitle: subtitle, size: width,
                    isVisible: focused || hasArtwork == false || (hasArtwork == nil && pendingLongEnough)
                )
            }
            .task(id: album.id) {
                pendingLongEnough = false
                try? await Task.sleep(for: Self.pendingCaptionDelay)
                if !Task.isCancelled { pendingLongEnough = true }
            }
        } else {
            TVArtworkView(album: album, size: width)
        }
    }
}

/// 封面下面的字:`.standard` 是两行标题加一行艺人(没有两行时也留着两行的高度,一排卡片对得齐),
/// `.singleLine` 标题只占一行,`.onFocus` 封面下不写字。
struct TVAlbumCardCaption: View {
    let title: String
    let subtitle: String
    let style: TVAlbumCardCaptionStyle
    let width: CGFloat

    var body: some View {
        if style == .singleLine {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .tvFont(size: 24, weight: .semibold, relativeTo: .headline)
                    .lineLimit(1, reservesSpace: true)
                    .truncationMode(.middle)
                Text(subtitle)
                    .tvFont(size: 21, relativeTo: .caption)
                    .lineLimit(1, reservesSpace: true)
                    .foregroundStyle(.white.opacity(0.76))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 13).padding(.vertical, 8)
            .frame(width: width, alignment: .leading)
            .background(Color(white: 0.105))
            .clipShape(.rect(bottomLeadingRadius: TVRadius.cover, bottomTrailingRadius: TVRadius.cover))
        } else if style == .standard {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(2, reservesSpace: true)
                Text(subtitle)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint).lineLimit(1)
            }
            .padding(.top, TVArtworkCardLayout.captionTopPadding(forArtworkWidth: width)).padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
    }
}

struct TVAlbumLidFrame: ViewModifier {
    let style: TVAlbumCardCaptionStyle

    func body(content: Content) -> some View {
        if style == .singleLine {
            content.clipShape(.rect(topLeadingRadius: TVRadius.cover, topTrailingRadius: TVRadius.cover))
        } else {
            content.clipShape(RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous))
        }
    }
}

struct TVAlbumCardFrame: ViewModifier {
    let style: TVAlbumCardCaptionStyle

    func body(content: Content) -> some View {
        if style == .singleLine {
            let shape = RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous)
            content
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
        } else {
            content
        }
    }
}

/// 浮在封面底部的专辑名与艺人:下面一截由透明到深的渐变压着两行白字。不论浅色还是深色外观都压在封面上,
/// 所以用固定的黑底白字。无障碍读的是卡片自己的标签,这一层藏起来、也不接触控。
private struct TVAlbumCardFocusCaption: View {
    let title: String
    let subtitle: String
    let size: CGFloat
    let isVisible: Bool
    var compact = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0), location: 0),
                    .init(color: .black.opacity(0.55), location: 0.45),
                    .init(color: .black.opacity(0.82), location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: size * 0.55)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .tvFont(size: compact ? 23 : TVFont.cardTitle.size, weight: .semibold, relativeTo: .headline)
                    .foregroundStyle(.white)
                    .lineLimit(compact ? 1 : 2)
                Text(subtitle)
                    .tvFont(.caption)
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .frame(width: size, height: size, alignment: .bottom)
        .opacity(isVisible ? 1 : 0)
        .animation(.easeOut(duration: 0.2), value: isVisible)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    @Entry var tvAlbumPagePixels: Int? = nil
}
#endif
