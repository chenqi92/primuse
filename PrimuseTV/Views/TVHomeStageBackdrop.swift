#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 首页主舞台在纵向滚动里那一段之外，往上、往下还有多少屏幕（由 `TVHomeView` 按滚动区的安全区量出来）。
struct TVHomeStageRoom: Equatable {
    /// 滚动区上沿到屏幕上沿：顶栏、侧栏标签让出的安全区。
    var above: CGFloat = 0
    /// 滚动区上沿到屏幕下沿。
    var toBottom: CGFloat = 0

    init(above: CGFloat = 0, toBottom: CGFloat = 0) {
        self.above = max(0, above)
        self.toBottom = max(0, toBottom)
    }

    init(_ geo: GeometryProxy) {
        self.init(above: geo.safeAreaInsets.top, toBottom: geo.size.height + geo.safeAreaInsets.bottom)
    }
}

/// 智能推荐舞台拼贴里陪衬主封面的两张。
enum TVHomeStageCompanion: Identifiable {
    case album(TVAlbum)
    case song(TVSong)

    var id: String {
        switch self {
        case .album(let a): "a." + a.id
        case .song(let s): "s." + s.id
        }
    }
}

/// 主舞台背景一层的几条曲线。
enum TVHomeStageBackdropPolicy {
    /// 往下滚这么多，背景压到最暗。
    static let dimDistance: CGFloat = 480
    /// 压到最暗时还剩多少：留一点海报的颜色，下面几排的卡片和字不和海报抢。
    static let dimmedOpacity: Double = 0.28

    static func opacity(scrolled: CGFloat) -> Double {
        let progress = Double(min(1, max(0, scrolled) / dimDistance))
        return 1 - progress * (1 - dimmedOpacity)
    }

    /// 背景一层的竖向淡出（位置都按整屏高算）：舞台七成高以上不淡，舞台下沿还剩一半，
    /// 再往下过半段剩下的屏幕淡完。下面几排压在淡出的那一段上，看不出舞台和首页底色的分界。
    static func fade(above: CGFloat, stage: CGFloat, below: CGFloat) -> [(location: CGFloat, opacity: Double)] {
        let total = max(1, above + stage + below)
        let solid = (above + stage * 0.7) / total
        let edge = (above + stage) / total
        let clear = below > 0 ? min(1, (above + stage + below * 0.55) / total) : 1
        return [(0, 1), (solid, 1), (max(solid, edge), below > 0 ? 0.5 : 0.25), (max(edge, clear), 0)]
    }
}

/// 两种新风格主舞台的背景：光晕、海报（或拼贴）、托字的暗晕画成整屏高的一层，钉在屏幕上不跟着滚（同 Viozi 首页的整屏背景）。
/// 舞台下沿不收边，一路淡进下面几排；往下滚时整层慢慢压暗。舞台的文字、按钮、前三名小榜单照旧跟着滚。
/// 在布局里只占舞台那一段（上下都用负的内边距伸出去），外面的纵向滚动要不裁边（`scrollClipDisabled`）。
struct TVHomeStageBackdrop: View {
    enum Art {
        case collage(album: TVAlbum, heroSong: TVSong?, companions: [TVHomeStageCompanion])
        case champion(TVHomeChartSlide)
    }

    let art: Art
    /// 换了这个才交叉淡入换图。
    let artID: String
    let tint: Color
    let tint2: Color
    let width: CGFloat
    /// 舞台在滚动里的高度。
    let stageHeight: CGFloat
    let room: TVHomeStageRoom

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let above = room.above
        let below = max(0, room.toBottom - stageHeight)
        let canvas = above + stageHeight + below
        ZStack(alignment: .topLeading) {
            ambientGlow(canvas: canvas, above: above)
            artwork(canvas: canvas, band: above + stageHeight, above: above)
                .id(artID)
                .transition(.opacity)
            textAura(canvas: canvas, above: above)
        }
        .frame(width: width, height: canvas, alignment: .top)
        .mask {
            LinearGradient(stops: TVHomeStageBackdropPolicy.fade(above: above, stage: stageHeight, below: below)
                .map { Gradient.Stop(color: .black.opacity($0.opacity), location: $0.location) },
                           startPoint: .top, endPoint: .bottom)
        }
        .drawingGroup()
        .allowsHitTesting(false)
        .padding(.top, -above)
        .padding(.bottom, -below)
        // 舞台往上滚多少，这一层就往下挪多少：看着钉在屏幕上，同时按滚动的距离压暗。只改这一层的位置和透明度，不重排。
        .visualEffect { content, proxy in
            let scrolled = max(0, -proxy.frame(in: .scrollView).minY)
            return content
                .offset(y: scrolled)
                .opacity(TVHomeStageBackdropPolicy.opacity(scrolled: scrolled))
        }
        .accessibilityHidden(true)
    }

    // MARK: - 光晕与托字的暗晕

    /// 圆心按舞台那一段定位，画在整屏高的画布上：不会在舞台底边被切出一道线。
    private func ambientGlow(canvas: CGFloat, above: CGFloat) -> some View {
        ZStack {
            RadialGradient(
                colors: [tint.opacity(colorScheme == .dark ? 0.46 : 0.24), .clear],
                center: UnitPoint(x: 0.70, y: (above + stageHeight * 0.42) / canvas),
                startRadius: 10,
                endRadius: width * 0.56
            )
            RadialGradient(
                colors: [tint2.opacity(colorScheme == .dark ? 0.36 : 0.18), .clear],
                center: UnitPoint(x: 0.36, y: (above + stageHeight * 0.24) / canvas),
                startRadius: 10,
                endRadius: width * 0.44
            )
        }
        .frame(width: width, height: canvas)
    }

    /// 仅在左侧排版核心区垫一团径向柔暗光晕托住文字对比度，不画满幅纯黑矩形框。
    private func textAura(canvas: CGFloat, above: CGFloat) -> some View {
        RadialGradient(
            colors: [
                TVColor.bg.opacity(colorScheme == .dark ? 0.68 : 0.82),
                TVColor.bg.opacity(colorScheme == .dark ? 0.34 : 0.46),
                .clear
            ],
            center: UnitPoint(x: 0.22, y: (above + stageHeight * 0.52) / canvas),
            startRadius: 20,
            endRadius: width * 0.46
        )
        .frame(width: width, height: canvas)
    }

    // MARK: - 海报与拼贴

    @ViewBuilder
    private func artwork(canvas: CGFloat, band: CGFloat, above: CGFloat) -> some View {
        switch art {
        case let .collage(album, heroSong, companions):
            collage(album: album, heroSong: heroSong, companions: companions, canvas: canvas, band: band, above: above)
        case .champion(let slide):
            champion(slide: slide, canvas: canvas, band: band, above: above)
        }
    }

    private static let collageHorizontalStops: [Gradient.Stop] = [
        .init(color: .clear, location: 0.0),
        .init(color: .white.opacity(0.32), location: 0.18),
        .init(color: .white.opacity(0.88), location: 0.36),
        .init(color: .white, location: 0.52),
        .init(color: .white, location: 1.0)
    ]

    private static let championHorizontalStops: [Gradient.Stop] = [
        .init(color: .clear, location: 0.0),
        .init(color: .white.opacity(0.38), location: 0.24),
        .init(color: .white.opacity(0.92), location: 0.50),
        .init(color: .white, location: 1.0)
    ]

    /// 智能推荐：主封面 + 右翼两张陪衬封面拼在舞台那一段，底下垫一张淡的大封面铺满整屏高。
    /// 拼贴自己在下半段就淡完，方块的下沿不会留在画面上。
    private func collage(
        album: TVAlbum, heroSong: TVSong?, companions: [TVHomeStageCompanion],
        canvas: CGFloat, band: CGFloat, above: CGFloat
    ) -> some View {
        let canvasW = width * 0.66
        let gap: CGFloat = 6
        let subSide = (band - gap) / 2
        return ZStack(alignment: .topTrailing) {
            cover(album: album, song: heroSong, width: canvasW, height: canvas, maxSampleSide: 280)
                .opacity(colorScheme == .dark ? 0.30 : 0.18)
                .frame(width: canvasW, height: canvas)
                .mask { featherMask(horizontal: Self.collageHorizontalStops, vertical: topStops(above: above)) }

            HStack(alignment: .center, spacing: gap) {
                cover(album: album, song: heroSong, width: band, height: band)
                if !companions.isEmpty {
                    VStack(spacing: gap) {
                        ForEach(companions) { companion in
                            Group {
                                switch companion {
                                case .album(let compAlbum):
                                    TVBorderlessArtwork(album: compAlbum, width: subSide + 54, height: subSide)
                                case .song(let compSong):
                                    TVBorderlessArtwork(song: compSong, width: subSide + 54, height: subSide)
                                }
                            }
                            .opacity(0.92)
                        }
                        if companions.count == 1 {
                            TVBorderlessArtwork(album: album, width: subSide + 54, height: subSide)
                                .opacity(0.50)
                        }
                    }
                }
            }
            .frame(width: canvasW, height: band, alignment: .trailing)
            .mask { featherMask(horizontal: Self.collageHorizontalStops, vertical: tileStops(above: above)) }
        }
        .frame(width: width, height: canvas, alignment: .topTrailing)
    }

    /// 听歌榜：冠军的封面铺满整屏高（艺人榜上叠一枚圆形肖像，居中在舞台那一段里）。
    private func champion(slide: TVHomeChartSlide, canvas: CGFloat, band: CGFloat, above: CGFloat) -> some View {
        let canvasW = width * 0.68
        return ZStack(alignment: .top) {
            TVBorderlessArtwork(album: slide.album, song: slide.song, width: canvasW, height: canvas, showsPlaceholder: false)
                .opacity(slide.artist != nil ? 0.52 : 0.94)

            if let artist = slide.artist {
                TVArtistArtworkView(artist: artist, size: min(370, stageHeight * 0.66))
                    .shadow(color: .black.opacity(0.62), radius: 36, y: 16)
                    .frame(width: canvasW, height: band)
                    .offset(x: slide.podium.count >= 2 ? -110 : 20, y: above / 2)
            }
        }
        .frame(width: canvasW, height: canvas, alignment: .top)
        .mask { featherMask(horizontal: Self.championHorizontalStops, vertical: topStops(above: above)) }
        .frame(width: width, height: canvas, alignment: .topTrailing)
    }

    @ViewBuilder
    private func cover(album: TVAlbum, song: TVSong?, width: CGFloat, height: CGFloat, maxSampleSide: CGFloat? = nil) -> some View {
        if let song {
            TVBorderlessArtwork(song: song, width: width, height: height, showsPlaceholder: maxSampleSide == nil, maxSampleSide: maxSampleSide)
        } else {
            TVBorderlessArtwork(album: album, width: width, height: height, showsPlaceholder: maxSampleSide == nil, maxSampleSide: maxSampleSide)
        }
    }

    /// 铺满整屏高的图：上沿铺到顶栏底下时只略压淡托住顶栏的字；下沿交给整层的淡出。
    private func topStops(above: CGFloat) -> [Gradient.Stop] {
        above > 0
            ? [.init(color: .white.opacity(0.62), location: 0), .init(color: .white, location: 0.12), .init(color: .white, location: 1)]
            : [.init(color: .clear, location: 0), .init(color: .white, location: 0.2), .init(color: .white, location: 1)]
    }

    /// 拼贴的方块：上沿同上，下半段自己淡完。
    private func tileStops(above: CGFloat) -> [Gradient.Stop] {
        [.init(color: above > 0 ? .white.opacity(0.62) : .clear, location: 0),
         .init(color: .white, location: above > 0 ? 0.12 : 0.2),
         .init(color: .white, location: 0.6),
         .init(color: .white.opacity(0.35), location: 0.84),
         .init(color: .clear, location: 1)]
    }

    /// 水平渐隐与垂直羽化合成单层 Canvas 遮罩，不嵌套两层 `.mask`（各要一套 4K 离屏纹理）。
    private func featherMask(horizontal: [Gradient.Stop], vertical: [Gradient.Stop]) -> some View {
        Canvas(rendersAsynchronously: false) { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(rect), with: .linearGradient(
                Gradient(stops: horizontal), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
            context.blendMode = .destinationIn
            context.fill(Path(rect), with: .linearGradient(
                Gradient(stops: vertical), startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        }
    }
}
#endif
