#if os(tvOS)
import SwiftUI
import PrimuseKit

extension EnvironmentValues {
    @Entry var tvHomeMainCover = false
}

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

/// 两种新风格主舞台的背景：光晕、封面、托字的暗晕画成整屏高的一层，钉在屏幕上不跟着滚（同 Viozi 首页的整屏背景）。
/// 舞台下沿不收边，一路淡进下面几排；往下滚时整层慢慢压暗。舞台的文字和按钮跟着滚。
/// 在布局里只占舞台那一段（上下都用负的内边距伸出去），外面的纵向滚动要不裁边（`scrollClipDisabled`）。
struct TVHomeStageBackdrop: View {
    let album: TVAlbum?
    let song: TVSong?
    var artist: TVArtist?
    /// 换了这个才交叉淡入换图。
    let artID: String
    let tint: Color
    let tint2: Color
    let width: CGFloat
    /// 舞台在滚动里的高度。
    let stageHeight: CGFloat
    let room: TVHomeStageRoom

    var body: some View {
        TVStageBackdrop(artID: artID, tint: tint, tint2: tint2, width: width, stageHeight: stageHeight, room: room) { canvas in
            ZStack(alignment: .top) {
                TVBorderlessArtwork(album: album, song: song, width: canvas.artworkWidth, height: canvas.height, showsPlaceholder: false)
                    .environment(\.tvHomeMainCover, true)
                    .opacity(artist != nil ? 0.52 : 1)

                if let artist {
                    TVArtistArtworkView(artist: artist, size: min(370, stageHeight * 0.66))
                        .shadow(color: .black.opacity(0.62), radius: 36, y: 16)
                        .frame(width: canvas.artworkWidth, height: canvas.band)
                        .offset(y: canvas.above / 2)
                }
            }
        }
    }
}

/// 舞台背景一层的画布：整屏高，舞台在里面的位置，靠右那块封面的宽度。
struct TVStageBackdropCanvas {
    let width: CGFloat
    let height: CGFloat
    /// 舞台上沿以上还有多少屏幕。
    let above: CGFloat
    /// 屏幕上沿到舞台下沿。
    let band: CGFloat
    /// 封面那块的宽度（靠右）。
    let artworkWidth: CGFloat
}

/// 首页和歌单页共用的全出血舞台背景：两团取自封面的光晕、靠右铺满整屏高并左缘羽化的封面、左边托字的柔暗晕，
/// 整层钉在屏幕上（舞台滚走多少就反向挪多少）、按滚动距离压暗、往下淡进页面底色。封面画什么由调用方给。
struct TVStageBackdrop<Artwork: View>: View {
    /// 换了这个才交叉淡入换图。
    let artID: String
    let tint: Color
    let tint2: Color
    let width: CGFloat
    /// 舞台在滚动里的高度。
    let stageHeight: CGFloat
    let room: TVHomeStageRoom
    /// 封面那块占整宽的比例。
    var artworkFraction: CGFloat = 0.68
    @ViewBuilder let artwork: (TVStageBackdropCanvas) -> Artwork

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let above = room.above
        let below = max(0, room.toBottom - stageHeight)
        let canvas = TVStageBackdropCanvas(
            width: width, height: above + stageHeight + below, above: above,
            band: above + stageHeight, artworkWidth: width * artworkFraction
        )
        ZStack(alignment: .topLeading) {
            ambientGlow(canvas: canvas.height, above: above)
            artworkLayer(canvas)
                .id(artID)
                .transition(.opacity)
            textAura(canvas: canvas.height, above: above)
        }
        .frame(width: width, height: canvas.height, alignment: .top)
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

    private static var coverHorizontalStops: [Gradient.Stop] {
        [
            .init(color: .clear, location: 0.0),
            .init(color: .white.opacity(0.38), location: 0.24),
            .init(color: .white.opacity(0.92), location: 0.50),
            .init(color: .white, location: 1.0)
        ]
    }

    private func artworkLayer(_ canvas: TVStageBackdropCanvas) -> some View {
        artwork(canvas)
            .frame(width: canvas.artworkWidth, height: canvas.height, alignment: .top)
            .mask { featherMask(horizontal: Self.coverHorizontalStops, vertical: topStops(above: canvas.above)) }
            .frame(width: width, height: canvas.height, alignment: .topTrailing)
    }

    /// 铺满整屏高的图：上沿铺到顶栏底下时只略压淡托住顶栏的字；下沿交给整层的淡出。
    private func topStops(above: CGFloat) -> [Gradient.Stop] {
        above > 0
            ? [.init(color: .white.opacity(0.62), location: 0), .init(color: .white, location: 0.12), .init(color: .white, location: 1)]
            : [.init(color: .clear, location: 0), .init(color: .white, location: 0.2), .init(color: .white, location: 1)]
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
