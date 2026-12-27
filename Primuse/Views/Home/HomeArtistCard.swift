import MusicKit
import PrimuseKit
import SwiftUI

/// 首页艺术家的「人像卡片」：方形卡片，上面三分之一是从照片里取的一种颜色，下面是照片，名字在卡片外面。
///
/// 默认首页（iPhone、iPad）和自由排版用的是这一张；Mac 首页的字号不一样，只用里面那块画面（`HomeArtistCardFace`）。
struct HomeArtistPortraitCard: View {
    let artist: PrimuseKit.Artist
    /// 横着排时的固定边长。不给就跟着所在格子的宽度（铺成网格时）。
    var side: CGFloat? = nil
    let detail: String
    var cornerRadius: CGFloat = HomeCoverCardMetrics.cornerRadius

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HomeArtistCardFace(artist: artist, side: side, cornerRadius: cornerRadius)
                .mediaZoomSource(.artist, id: artist.id, shape: .roundedRect(cornerRadius))

            VStack(alignment: .leading, spacing: 2) {
                Text(artist.name)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: side, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// 人像卡片那一块方形画面，不带文字。
struct HomeArtistCardFace: View {
    let artist: PrimuseKit.Artist
    var side: CGFloat? = nil
    let cornerRadius: CGFloat

    var body: some View {
        Group {
            if let side {
                HomeArtistCardPicture(artist: artist, side: side)
                    .frame(width: side, height: side)
            } else {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        GeometryReader { proxy in
                            HomeArtistCardPicture(artist: artist, side: proxy.size.width)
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
        .accessibilityHidden(true)
    }
}

/// 颜色、照片和没有照片时的首字，按 `HomeArtistCardLayout` 摆。
///
/// 照片和圆形头像走同一条路（`ArtistArtworkView`）：用户自己选的图、歌手照片、借来的专辑封面，依次往下退，
/// 不多发请求。三样都没有时底下写着名字的第一个字，颜色按名字定，不会露出一张空卡片。
private struct HomeArtistCardPicture: View {
    let artist: PrimuseKit.Artist
    let side: CGFloat

    @Environment(MusicLibrary.self) private var library: MusicLibrary?
    @Environment(SourceManager.self) private var sourceManager: SourceManager?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    /// 这张卡片现在的样子。还没有时用 `HomeArtistCardSamples` 里记着的，重建出来的卡片第一帧就是原来的样子。
    @State private var sample: HomeArtistCardSample?
    @State private var presence = HomeArtistCardPresence()
    @State private var resolvedDiscography: [HomeArtistDiscographyCover]?
    @State private var resolvedDiscographyKey: String?
    @State private var borrowedMusicKitItemID: String?
    @State private var discographyReload = 0
    @State private var discographyInvalidation = 0

    private var known: HomeArtistCardSample? {
        sample ?? HomeArtistCardSamples.shared.sample(for: artist.id)
    }

    var body: some View {
        let layout = HomeArtistCardLayout(side: Double(side))
        let stack = layout.discographyStack
        let tileSide = CGFloat(stack.coverSide)
        let known = known
        let tone = HomeArtistCardTone.tone(for: known?.source ?? .pending, isDark: colorScheme == .dark)
        let picture = layout.pictureFrame(aspectRatio: known?.aspectRatio)
        let pictureSide = HomeArtistCardLayout.pictureSide(cardSide: Double(side), displayScale: Double(displayScale))
        let cacheKey = HomeArtistDiscographyMemo.cacheKey(artistID: artist.id, tileSide: tileSide)
        let seededCovers = (library != nil && stack.coverSide > 0)
            ? HomeArtistDiscographyMemo.shared.seededCovers(artistID: artist.id, tileSide: tileSide, library: library!)
            : []
        let covers = stack.coverSide > 0
            ? ((resolvedDiscographyKey == cacheKey ? resolvedDiscography : nil) ?? seededCovers)
            : []
        let discographyRevision = discographyRevisionToken(
            library: library,
            hasPicture: known?.hasPicture == true,
            stackEnabled: stack.coverSide > 0
        )
        let discographyTaskKey = "\(cacheKey)#\(discographyRevision)#\(discographyReload)"

        VStack(spacing: 0) {
            tone.band.swiftUIColor
                .frame(height: CGFloat(layout.bandHeight))
                .overlay(alignment: .trailing) {
                    if !covers.isEmpty, stack.coverSide > 0 {
                        HomeArtistDiscographyStack(
                            covers: covers,
                            stack: stack,
                            bandColor: tone.band.swiftUIColor
                        )
                        .padding(.trailing, CGFloat(stack.trailingInset))
                    }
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
        .task(id: discographyTaskKey) {
            guard let library, stack.coverSide > 0 else {
                if resolvedDiscography != nil { resolvedDiscography = nil }
                if resolvedDiscographyKey != nil { resolvedDiscographyKey = nil }
                return
            }
            if discographyInvalidation == 0,
               let exact = HomeArtistDiscographyMemo.shared.exactEntry(
                artistID: artist.id, tileSide: tileSide, revision: discographyRevision, library: library
               ) {
                if resolvedDiscographyKey != cacheKey { resolvedDiscographyKey = cacheKey }
                if resolvedDiscography != exact.covers { resolvedDiscography = exact.covers }
                return
            }
            let discriminator = discographyInvalidation > 0 ? String(discographyInvalidation) : ""
            guard let entry = await HomeArtistDiscographyMemo.shared.resolve(
                artist: artist,
                tileSide: tileSide,
                pictureSide: CGFloat(pictureSide),
                borrowedMusicKitItemID: borrowedMusicKitItemID,
                revision: discographyRevision,
                invalidationDiscriminator: discriminator,
                library: library,
                sourceManager: sourceManager
            ), !Task.isCancelled else { return }
            if resolvedDiscographyKey != cacheKey { resolvedDiscographyKey = cacheKey }
            if resolvedDiscography != entry.covers { resolvedDiscography = entry.covers }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            guard presence.isOnScreen, let library, stack.coverSide > 0 else { return }
            if HomeArtistDiscographyMemo.shared.retryAfterArtworkCachedIfNeeded(
                artistID: artist.id, tileSide: tileSide, notification: note, library: library
            ) {
                discographyReload &+= 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            guard presence.isOnScreen, let library, stack.coverSide > 0 else { return }
            if HomeArtistDiscographyMemo.shared.invalidateIfAffected(
                artistID: artist.id, tileSide: tileSide, notification: note, library: library
            ) {
                discographyInvalidation &+= 1
                discographyReload &+= 1
            }
        }
    }

    private func discographyRevisionToken(
        library: MusicLibrary?,
        hasPicture: Bool,
        stackEnabled: Bool
    ) -> String {
        guard let library, stackEnabled else { return "off" }
        let lookupRevision = library.artworkLookupToken(for: .artist(artist.id)).revision
        let readable = library.artworkCatalogIsReadable ? 1 : 0
        let pictureFlag = hasPicture ? 1 : 0
        return "\(lookupRevision)#\(library.artworkOverrideRevision)#\(readable)#\(pictureFlag)#\(borrowedMusicKitItemID ?? "")"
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
        let amID = picture.musicKit?.itemID
        if amID != borrowedMusicKitItemID { borrowedMusicKitItemID = amID }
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

/// 顶栏右上角叠放的代表专辑微缩封面：左边第一张完整在前，后面的依次往右露出边沿，相邻处以顶栏同色描边切开。
private struct HomeArtistDiscographyStack: View {
    let covers: [HomeArtistDiscographyCover]
    let stack: HomeArtistCardLayout.DiscographyStack
    let bandColor: Color

    var body: some View {
        let shown = Array(covers.prefix(HomeArtistCardLayout.maximumDiscographyCovers))
        let coverSide = CGFloat(stack.coverSide)
        let radius = CGFloat(stack.cornerRadius)
        let rim = CGFloat(stack.rimWidth)

        ZStack(alignment: .leading) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, cover in
                coverContent(cover, side: coverSide)
                    .frame(width: coverSide, height: coverSide)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    }
                    .background {
                        RoundedRectangle(cornerRadius: radius + rim, style: .continuous)
                            .fill(bandColor)
                            .padding(-rim)
                    }
                    .offset(x: CGFloat(Double(index) * stack.step))
                    .zIndex(Double(shown.count - index))
            }
        }
        .frame(width: CGFloat(stack.totalWidth(count: shown.count)), height: coverSide, alignment: .leading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func coverContent(_ cover: HomeArtistDiscographyCover, side: CGFloat) -> some View {
        switch cover {
        case .image(let image):
            Image(platformImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        case .musicKit(_, let artwork):
            ArtworkImage(artwork, width: side, height: side)
        }
    }
}
