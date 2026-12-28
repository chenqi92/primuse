import PrimuseKit
import SwiftUI

/// 首页艺术家的「人像卡片」（折影破界）：方形卡片，顶栏是取自照片色相的几何斜切色带，
/// 左上印粗体艺人名与专辑数、右上带出血序号暗纹，下方照片中的人像头顶可立体越过斜切线，卡片外下方只留曲目数。
///
/// 默认首页（iPhone、iPad）和自由排版用的是这一张；Mac 首页的字号不一样，只用里面那块画面（`HomeArtistCardFace`）。
struct HomeArtistPortraitCard: View {
    let artist: Artist
    /// 横着排时的固定边长。不给就跟着所在格子的宽度（铺成网格时）。
    var side: CGFloat? = nil
    let detail: String
    var rank: Int? = nil
    var cardStyle: HomeArtistStyle = .portraitCard
    var cornerRadius: CGFloat = HomeCoverCardMetrics.cornerRadius

    static func carouselRowHeight(width: CGFloat) -> CGFloat { width + 24 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HomeArtistCardFace(
                artist: artist,
                side: side,
                cornerRadius: cornerRadius,
                rank: rank,
                cardStyle: cardStyle
            )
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

/// 人像卡片那一块方形画面（支持折影破界、品牌顶栏与 THIS IS 撞色三种样式）。
struct HomeArtistCardFace: View {
    let artist: Artist
    var side: CGFloat? = nil
    let cornerRadius: CGFloat
    var rank: Int? = nil
    var cardStyle: HomeArtistStyle = .portraitCard

    var body: some View {
        Group {
            if let side {
                HomeArtistCardPicture(artist: artist, side: side, rank: rank, cardStyle: cardStyle)
                    .frame(width: side, height: side)
            } else {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        GeometryReader { proxy in
                            HomeArtistCardPicture(artist: artist, side: proxy.size.width, rank: rank, cardStyle: cardStyle)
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

/// 斜切顶栏形状：左边落到 `bandLeadingHeight`，右边扬起到 `bandTrailingHeight`。
struct HomeArtistDiagonalBandShape: Shape {
    let leadingHeight: CGFloat
    let trailingHeight: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: min(rect.maxY, rect.minY + trailingHeight)))
        path.addLine(to: CGPoint(x: rect.minX, y: min(rect.maxY, rect.minY + leadingHeight)))
        path.closeSubpath()
        return path
    }
}

/// 斜切顶栏报头、照片、3D 破界人像层和没有照片时的首字，按 `HomeArtistCardLayout` 摆。
///
/// 照片和圆形头像走同一条路（`ArtistArtworkView`）：用户自己选的图、歌手照片、借来的专辑封面，依次往下退，
/// 不多发请求。三样都没有时底下写着名字的第一个字，颜色按名字定，不会露出一张空卡片。
private struct HomeArtistCardPicture: View {
    let artist: Artist
    let side: CGFloat
    var rank: Int? = nil
    var cardStyle: HomeArtistStyle = .portraitCard

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    /// 这张卡片现在的样子。还没有时用 `HomeArtistCardSamples` 里记着的，重建出来的卡片第一帧就是原来的样子。
    @State private var sample: HomeArtistCardSample?
    @State private var cutout: CGImage?
    @State private var presence = HomeArtistCardPresence()

    private var resolvedStyle: HomeArtistStyle { cardStyle.resolvedCardStyle }
    private var hasAlbumSubtitle: Bool { artist.albumCount > 0 }

    private var known: HomeArtistCardSample? {
        sample ?? HomeArtistCardSamples.shared.sample(for: artist.id)
    }

    private var activeCutout: CGImage? {
        guard resolvedStyle == .portraitCard else { return nil }
        return cutout ?? HomeArtistCardSamples.shared.cachedCutout(for: artist.id, hasAlbumSubtitle: hasAlbumSubtitle)
    }

    var body: some View {
        let layout = HomeArtistCardLayout(side: Double(side))
        let known = known
        let tone = HomeArtistCardTone.tone(for: known?.source ?? .pending, isDark: colorScheme == .dark)
        let pictureSide = HomeArtistCardLayout.pictureSide(cardSide: Double(side), displayScale: Double(displayScale))

        Group {
            switch resolvedStyle {
            case .brandBand:
                brandBandBody(layout: layout, known: known, tone: tone, pictureSide: pictureSide)
            case .thisIs:
                thisIsBody(layout: layout, known: known, tone: tone, pictureSide: pictureSide)
            case .portraitCard, .round:
                diagonalPortraitBody(layout: layout, known: known, tone: tone, pictureSide: pictureSide)
            }
        }
        .frame(width: side, height: side)
        .onScreenPresence {
            presence.isOnScreen = true
            confirmMissingPicture()
        } left: {
            presence.isOnScreen = false
        }
    }

    @ViewBuilder
    private func diagonalPortraitBody(
        layout: HomeArtistCardLayout,
        known: HomeArtistCardSample?,
        tone: HomeArtistCardTone,
        pictureSide: Double
    ) -> some View {
        let picture = layout.pictureFrame(aspectRatio: known?.aspectRatio)
        let bandShape = HomeArtistDiagonalBandShape(
            leadingHeight: CGFloat(layout.bandLeadingHeight),
            trailingHeight: CGFloat(layout.bandTrailingHeight)
        )

        ZStack(alignment: .top) {
            HomeArtistCardGround(
                name: artist.name,
                tone: tone,
                bandMidHeight: CGFloat(layout.bandHeight),
                letterSize: CGFloat((layout.side - layout.bandHeight) * 0.52),
                // 有图就不写字：抠了底的照片盖不住它。
                showsLetter: known?.hasPicture == false
            )
            .frame(width: side, height: side)

            artworkLayer(pictureSide: pictureSide, width: side, frame: picture, viewportHeight: CGFloat(layout.pictureHeight))
                .padding(.top, CGFloat(layout.photoTopY))

            bandShape
                .fill(tone.band.swiftUIColor)
                .frame(width: side, height: side)
                .overlay(alignment: .topLeading) {
                    HomeArtistCardMasthead(
                        artist: artist,
                        rank: rank,
                        layout: layout,
                        tone: tone
                    )
                    .clipShape(bandShape)
                }
                .pmAnimation(.ambient, value: tone)
                .allowsHitTesting(false)

            if known?.hasPicture == true, let popOut = activeCutout {
                Image(decorative: popOut, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: side, height: CGFloat(picture.height))
                    .clipped()
                    .offset(y: CGFloat(picture.offset))
                    .frame(width: side, height: CGFloat(layout.pictureHeight), alignment: .top)
                    .shadow(color: .black.opacity(0.16), radius: 2, x: 0, y: -1)
                    .padding(.top, CGFloat(layout.photoTopY))
                    .mask(alignment: .top) {
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: HomeArtistCardLayout.bandLeadingShare + 0.01),
                                .init(color: .clear, location: HomeArtistCardLayout.bandLeadingShare + 0.09),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(width: side, height: side)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    /// 品牌顶栏样式（TR-6GOST4MA）：顶部三分之一水平色带，左下粗体艺人名、右上 Primuse 音符标识，下方铺满照片。
    @ViewBuilder
    private func brandBandBody(
        layout: HomeArtistCardLayout,
        known: HomeArtistCardSample?,
        tone: HomeArtistCardTone,
        pictureSide: Double
    ) -> some View {
        let bandH = CGFloat(layout.flatBandHeight)
        let picH = CGFloat(layout.flatPictureHeight)
        let picture = layout.pictureFrame(aspectRatio: known?.aspectRatio, viewportHeight: layout.flatPictureHeight)
        let padX = max(6, (side * 0.068).rounded())

        ZStack(alignment: .top) {
            HomeArtistCardGround(
                name: artist.name,
                tone: tone,
                bandMidHeight: bandH,
                letterSize: CGFloat(layout.flatPictureHeight * 0.52),
                showsLetter: known?.hasPicture == false
            )
            .frame(width: side, height: side)

            artworkLayer(pictureSide: pictureSide, width: side, frame: picture, viewportHeight: picH)
                .padding(.top, bandH)

            ZStack {
                tone.band.swiftUIColor

                if side >= 64 {
                    HStack(spacing: max(2, (side * 0.016).rounded())) {
                        Image("AppIconMark")
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(width: max(9, (side * 0.112).rounded()), height: max(9, (side * 0.112).rounded()))
                        Text(verbatim: "Primuse")
                            .font(.system(size: min(12.5, max(8, (side * 0.080).rounded())), weight: .bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(tone.ink.swiftUIColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, max(4, (side * 0.048).rounded()))
                    .padding(.trailing, padX)

                    Text(verbatim: artist.name)
                        .font(.system(size: min(16.5, max(10.5, (side * 0.115).rounded())), weight: .heavy))
                        .foregroundStyle(tone.ink.swiftUIColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(.horizontal, padX)
                        .padding(.bottom, max(4, (side * 0.044).rounded()))
                }
            }
            .frame(width: side, height: bandH)
            .clipped()
            .pmAnimation(.ambient, value: tone)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// THIS IS 撞色海报样式（TR-3EBSAH7V）：上白下彩双色分割，顶部印音符标识与 THIS IS，居中内嵌方图，底部彩底居中印艺人名。
    @ViewBuilder
    private func thisIsBody(
        layout: HomeArtistCardLayout,
        known: HomeArtistCardSample?,
        tone: HomeArtistCardTone,
        pictureSide: Double
    ) -> some View {
        let splitY = CGFloat(layout.thisIsSplitY)
        let insetSide = CGFloat(layout.thisIsInsetSide)
        let insetTopY = CGFloat(layout.thisIsInsetTopY)
        let bottomStripHeight = max(0, side - (insetTopY + insetSide))
        let topPaper = Color(white: colorScheme == .dark ? 0.965 : 0.992)
        let topInk = Color(white: 0.08)
        let insetLayout = HomeArtistCardLayout(side: Double(insetSide))
        let insetFrame = insetLayout.pictureFrame(aspectRatio: known?.aspectRatio, viewportHeight: Double(insetSide))

        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                topPaper.frame(width: side, height: splitY)
                tone.posterBlock.swiftUIColor.frame(width: side, height: max(0, side - splitY))
            }
            .pmAnimation(.ambient, value: tone)

            if side >= 64 {
                ZStack {
                    Image("AppIconMark")
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: max(11, (side * 0.140).rounded()), height: max(11, (side * 0.140).rounded()))
                        .foregroundStyle(topInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, max(6, (side * 0.062).rounded()))

                    Text(verbatim: "THIS IS")
                        .font(.system(size: min(16, max(9.5, (side * 0.106).rounded())), weight: .black))
                        .tracking(0.6)
                        .foregroundStyle(topInk)
                        .lineLimit(1)
                        .padding(.leading, (side * 0.10).rounded())
                }
                .frame(width: side, height: insetTopY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }

            ZStack {
                HomeArtistCardGround(
                    name: artist.name,
                    tone: tone,
                    bandMidHeight: 0,
                    letterSize: insetSide * 0.50,
                    showsLetter: known?.hasPicture == false
                )
                .frame(width: insetSide, height: insetSide)

                artworkLayer(pictureSide: pictureSide, width: insetSide, frame: insetFrame, viewportHeight: insetSide)
            }
            .frame(width: insetSide, height: insetSide)
            .clipped()
            .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
            .padding(.top, insetTopY)

            if side >= 64 {
                Text(verbatim: artist.name)
                    .font(.system(size: min(16, max(10, (side * 0.110).rounded())), weight: .heavy))
                    .foregroundStyle(tone.posterInk.swiftUIColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.70)
                    .padding(.horizontal, max(6, (side * 0.065).rounded()))
                    .frame(width: side, height: bottomStripHeight)
                    .padding(.top, insetTopY + insetSide)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func artworkLayer(
        pictureSide: Double,
        width: CGFloat,
        frame: HomeArtistCardLayout.PictureFrame,
        viewportHeight: CGFloat
    ) -> some View {
        ArtistArtworkView(
            artist: artist,
            size: CGFloat(pictureSide),
            cornerRadius: 0,
            showsPlaceholder: false,
            fillsProposedSize: true
        )
        .environment(\.reportsArtworkImage, true)
        .onPreferenceChange(ArtworkImagePreferenceKey.self) { pictureDidChange($0) }
        .frame(width: width, height: CGFloat(frame.height))
        .offset(y: CGFloat(frame.offset))
        .frame(width: width, height: viewportHeight, alignment: .top)
        .clipped()
        // 裁掉的那截看不见，却还接得到点按；点哪都由整张卡片接。
        .allowsHitTesting(false)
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
        let arrived = HomeArtistCardSample(source: known?.source ?? .pending, aspectRatio: aspectRatio)
        if arrived != sample { sample = arrived }
        // 新图刚换上来时先清掉上一张图的破界层，避免借来的专辑封面与真照片切换时叠错人影。
        let subtitleFlag = hasAlbumSubtitle
        let needsCutout = resolvedStyle == .portraitCard
        cutout = needsCutout ? HomeArtistCardSamples.shared.cachedCutout(for: artist.id, hasAlbumSubtitle: subtitleFlag) : nil

        presence.latest &+= 1
        let latest = presence.latest
        let artistID = artist.id
        Task {
            let measured = await HomeArtistCardSamples.shared.sample(for: artistID, picture: picture)
            guard latest == presence.latest else { return }
            if measured != sample { sample = measured }
            guard needsCutout else { return }
            let extracted = await HomeArtistCardSamples.shared.cutout(
                for: artistID,
                picture: picture,
                hasAlbumSubtitle: subtitleFlag
            )
            guard latest == presence.latest else { return }
            cutout = extracted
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
            cutout = nil
        }
    }
}

/// 斜切顶栏报头：左上第一行放粗体艺人名、第二行放专辑数；有真实排名时右上印半透明出血大号序号暗纹。
private struct HomeArtistCardMasthead: View {
    let artist: Artist
    let rank: Int?
    let layout: HomeArtistCardLayout
    let tone: HomeArtistCardTone

    var body: some View {
        let masthead = layout.masthead
        if masthead.titleFontSize > 0 {
            let formattedRank = masthead.showsMetaRow ? HomeArtistCardLayout.rankText(rank) : nil
            let albumText = masthead.showsMetaRow && artist.albumCount > 0
                ? LibraryCountText.albums(artist.albumCount)
                : nil

            ZStack(alignment: .topLeading) {
                if let formattedRank {
                    Text(verbatim: formattedRank)
                        .font(.system(size: CGFloat(masthead.watermarkFontSize), weight: .black, design: .monospaced))
                        .foregroundStyle(tone.ink.swiftUIColor.opacity(0.18))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .topTrailing)
                        .padding(.trailing, CGFloat(max(4, masthead.horizontalPadding * 0.75)))
                        .offset(y: -2)
                }

                VStack(alignment: .leading, spacing: CGFloat(masthead.lineSpacing)) {
                    Text(verbatim: artist.name)
                        .font(.system(size: CGFloat(masthead.titleFontSize), weight: .heavy))
                        .foregroundStyle(tone.ink.swiftUIColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.80)
                        .padding(.trailing, formattedRank == nil ? 0 : CGFloat(masthead.watermarkReserve))

                    if let albumText {
                        Text(verbatim: albumText)
                            .font(.system(size: CGFloat(masthead.metaFontSize), weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(tone.secondaryInk.swiftUIColor)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, CGFloat(masthead.horizontalPadding))
                .padding(.top, CGFloat(masthead.topPadding))
            }
            .frame(width: CGFloat(layout.side), height: CGFloat(layout.side), alignment: .topLeading)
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

/// 照片底下垫着的那一层：一种浅底色，加名字的第一个字（居中落在斜切色带下方的留白区）。
private struct HomeArtistCardGround: View {
    let name: String
    let tone: HomeArtistCardTone
    let bandMidHeight: CGFloat
    let letterSize: CGFloat
    let showsLetter: Bool

    var body: some View {
        tone.ground.swiftUIColor
            .overlay {
                VStack(spacing: 0) {
                    Color.clear.frame(height: bandMidHeight)
                    Group {
                        if let letter = HomeArtistCardTone.monogram(for: name) {
                            Text(verbatim: letter)
                        } else {
                            Image(systemName: "music.mic")
                        }
                    }
                    .font(.system(size: letterSize, weight: .semibold, design: .rounded))
                    .foregroundStyle(tone.letter.swiftUIColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(showsLetter ? 1 : 0)
                }
            }
            .pmAnimation(.ambient, value: tone)
    }
}
