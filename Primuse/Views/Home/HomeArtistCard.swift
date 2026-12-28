import PrimuseKit
import SwiftUI

/// 首页艺术家的「人像卡片」：方形卡片，上面三分之一是从照片里取的一种颜色并印有艺人报头（专辑数、序号与艺人名），
/// 下面是照片，卡片外下方只留曲目数。
///
/// 默认首页（iPhone、iPad）和自由排版用的是这一张；Mac 首页的字号不一样，只用里面那块画面（`HomeArtistCardFace`）。
struct HomeArtistPortraitCard: View {
    let artist: Artist
    /// 横着排时的固定边长。不给就跟着所在格子的宽度（铺成网格时）。
    var side: CGFloat? = nil
    let detail: String
    var rank: Int? = nil
    var cornerRadius: CGFloat = HomeCoverCardMetrics.cornerRadius

    static func carouselRowHeight(width: CGFloat) -> CGFloat { width + 24 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HomeArtistCardFace(artist: artist, side: side, cornerRadius: cornerRadius, rank: rank)
                .mediaZoomSource(.artist, id: artist.id, shape: .roundedRect(cornerRadius))

            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: side, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// 人像卡片那一块方形画面（含顶栏报头与下方人物照片）。
struct HomeArtistCardFace: View {
    let artist: Artist
    var side: CGFloat? = nil
    let cornerRadius: CGFloat
    var rank: Int? = nil

    var body: some View {
        Group {
            if let side {
                HomeArtistCardPicture(artist: artist, side: side, rank: rank)
                    .frame(width: side, height: side)
            } else {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        GeometryReader { proxy in
                            HomeArtistCardPicture(artist: artist, side: proxy.size.width, rank: rank)
                        }
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        // 白底的照片在白色页面上也看得出边。
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: artist.name))
    }
}

/// 顶栏报头、照片和没有照片时的首字，按 `HomeArtistCardLayout` 摆。
///
/// 照片和圆形头像走同一条路（`ArtistArtworkView`）：用户自己选的图、歌手照片、借来的专辑封面，依次往下退，
/// 不多发请求。三样都没有时底下写着名字的第一个字，颜色按名字定，不会露出一张空卡片。
private struct HomeArtistCardPicture: View {
    let artist: Artist
    let side: CGFloat
    var rank: Int? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    /// 这张卡片现在的样子。还没有时用 `HomeArtistCardSamples` 里记着的，重建出来的卡片第一帧就是原来的样子。
    @State private var sample: HomeArtistCardSample?
    @State private var presence = HomeArtistCardPresence()

    private var known: HomeArtistCardSample? {
        sample ?? HomeArtistCardSamples.shared.sample(for: artist.id)
    }

    var body: some View {
        let layout = HomeArtistCardLayout(side: Double(side))
        let known = known
        let tone = HomeArtistCardTone.tone(for: known?.source ?? .pending, isDark: colorScheme == .dark)
        let picture = layout.pictureFrame(aspectRatio: known?.aspectRatio)
        let pictureSide = HomeArtistCardLayout.pictureSide(cardSide: Double(side), displayScale: Double(displayScale))
        VStack(spacing: 0) {
            tone.band.swiftUIColor
                .frame(height: CGFloat(layout.bandHeight))
                .overlay {
                    HomeArtistCardMasthead(
                        artist: artist,
                        rank: rank,
                        layout: layout,
                        tone: tone
                    )
                }
                .pmAnimation(.ambient, value: tone)

            ZStack(alignment: .top) {
                HomeArtistCardGround(
                    name: artist.name, tone: tone,
                    letterSize: CGFloat(layout.pictureHeight * 0.5),
                    // 有图就不写字：抠了底的照片盖不住它。
                    showsLetter: known?.hasPicture == false
                )

                ArtistArtworkView(
                    artist: artist,
                    size: CGFloat(pictureSide),
                    cornerRadius: 0,
                    showsPlaceholder: false,
                    fillsProposedSize: true
                )
                .environment(\.reportsArtworkImage, true)
                .onPreferenceChange(ArtworkImagePreferenceKey.self) { pictureDidChange($0) }
                .frame(width: side, height: CGFloat(picture.height))
                .offset(y: CGFloat(picture.offset))
            }
            .frame(width: side, height: CGFloat(layout.pictureHeight), alignment: .top)
            .clipped()
            // 裁掉的那截看不见，却还接得到点按；点哪都由整张卡片接。
            .allowsHitTesting(false)
        }
        .onScreenPresence {
            presence.isOnScreen = true
            confirmMissingPicture()
        } left: {
            presence.isOnScreen = false
        }
    }

    /// 来了一张图，或者图没了（nil）。
    ///
    /// 滑出屏幕、页面藏到别的标签后面时照片会被放掉，报上来的也是 nil：那不是没有照片，什么状态也不改。
    /// 在那时跟着改状态，藏着的页面会和封面的释放互相触发，停不下来（PM-DJWBYT）。
    private func pictureDidChange(_ picture: ArtworkImagePreference?) {
        guard let picture, let aspectRatio = picture.aspectRatio else {
            presence.hasPicture = false
            confirmMissingPicture()
            return
        }
        presence.hasPicture = true
        // 图一到就按它的形状摆，等颜色量好再摆，照片会当着人的面挪一下。颜色先留着原来的。
        let arrived = HomeArtistCardSample(source: known?.source ?? .pending, aspectRatio: aspectRatio)
        if arrived != sample { sample = arrived }
        // 借来的封面先到、照片后到。先开始量的不一定先量完，只认最后来的那张。
        presence.latest &+= 1
        let latest = presence.latest
        let artistID = artist.id
        Task {
            let measured = await HomeArtistCardSamples.shared.sample(for: artistID, picture: picture)
            guard latest == presence.latest, measured != sample else { return }
            sample = measured
        }
    }

    /// 在屏幕上等一会儿还是没有图，就写上首字，颜色按名字定。
    ///
    /// 冷启动时照片都要从盘上读，几十毫秒就回来，首字晚一点再露，不然满屏先闪一遍字。原来有图的再多等一会儿，
    /// 不然回到首页时读得慢一点，颜色就先换掉、又换回来。
    private func confirmMissingPicture() {
        presence.unlessPictureArrives(within: known?.hasPicture == true ? .milliseconds(800) : .milliseconds(260)) {
            presence.latest &+= 1
            let missing = HomeArtistCardSamples.shared.sampleWithoutPicture(for: artist.id, name: artist.name)
            if missing != sample { sample = missing }
        }
    }
}

/// 顶栏报头：第一行左上放专辑数、右上放常听序号（无专辑数时序号落左上），底下左对齐放粗体艺人名。
private struct HomeArtistCardMasthead: View {
    let artist: Artist
    let rank: Int?
    let layout: HomeArtistCardLayout
    let tone: HomeArtistCardTone

    var body: some View {
        let masthead = layout.masthead
        if masthead.titleFontSize > 0 {
            let albumText = artist.albumCount > 0 ? LibraryCountText.albums(artist.albumCount) : nil
            let topRow = HomeArtistCardLayout.mastheadTopRow(
                albumText: albumText,
                rank: masthead.showsMetaRow ? rank : nil
            )
            VStack(alignment: .leading, spacing: 0) {
                if masthead.showsMetaRow, topRow.leading != nil || topRow.trailing != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if let leading = topRow.leading {
                            Text(verbatim: leading)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if let trailing = topRow.trailing {
                            Text(verbatim: trailing)
                                .lineLimit(1)
                        }
                    }
                    .font(.system(size: CGFloat(masthead.metaFontSize), weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(tone.secondaryInk.swiftUIColor)
                }
                Spacer(minLength: 0)
                Text(verbatim: artist.name)
                    .font(.system(size: CGFloat(masthead.titleFontSize), weight: .bold))
                    .foregroundStyle(tone.ink.swiftUIColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(.horizontal, CGFloat(masthead.horizontalPadding))
            .padding(.top, CGFloat(masthead.topPadding))
            .padding(.bottom, CGFloat(masthead.bottomPadding))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// 一张卡片此刻在不在屏幕上、上面有没有图。变了不该让卡片重画，所以放在引用里。
@MainActor
private final class HomeArtistCardPresence {
    var isOnScreen = false {
        didSet { if !isOnScreen { wait?.cancel() } }
    }
    var hasPicture = false
    /// 第几次有了结果（来了图，或者认定没有图）。
    var latest = 0
    private var wait: Task<Void, Never>?

    /// 过了 `time` 还没有图时做 `action`。不在屏幕上不等，等的时候离开了、来了图都不做。
    func unlessPictureArrives(within time: Duration, _ action: @escaping @MainActor () -> Void) {
        wait?.cancel()
        guard isOnScreen, !hasPicture else { return }
        wait = Task { [weak self] in
            do { try await Task.sleep(for: time) } catch { return }
            guard let self, self.isOnScreen, !self.hasPicture else { return }
            action()
        }
    }
}

/// 照片底下垫着的那一层：一种浅底色，加名字的第一个字。
private struct HomeArtistCardGround: View {
    let name: String
    let tone: HomeArtistCardTone
    let letterSize: CGFloat
    let showsLetter: Bool

    var body: some View {
        tone.ground.swiftUIColor
            .overlay {
                Group {
                    if let letter = HomeArtistCardTone.monogram(for: name) {
                        Text(verbatim: letter)
                    } else {
                        Image(systemName: "music.mic")
                    }
                }
                .font(.system(size: letterSize, weight: .semibold, design: .rounded))
                .foregroundStyle(tone.letter.swiftUIColor)
                .opacity(showsLetter ? 1 : 0)
            }
            .pmAnimation(.ambient, value: tone)
    }
}
