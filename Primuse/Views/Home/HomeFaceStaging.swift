import SwiftUI
import PrimuseKit

/// 首页顶部换了一面（全部、音乐、电台……）后那一面整块重建时，首屏以下的区块先放同高度的空白，
/// 换场停稳、滚动停下后再从上到下逐块补建，滚到占位跟前时当场建（规则见 `HomeFaceStagingPolicy`）。
///
/// 依据是上次显示这一面时各区块在滚动内容里的位置（`HomeFaceStagingMemory`）。没量过（冷启动第一次、画布宽度变了、
/// 新打开的区块）就照旧一次建完；编辑版面时不分批。占位只是同高度的空白，滚动记忆照旧落在原处。
enum HomeFaceStaging {
    /// 首页滚动内容的坐标系名字，见 `HomeScrollContentSpace`。
    static let contentSpace = "home.scrollContent"

    /// 「接着听」那一格在「全部」里排出两块，量不出一个整体的高度：不占位，总是当场建。
    static let alwaysBuilt: Set<HomeSectionKind> = [.continueSpaces]

    /// 换场动画（0.42 秒的弹簧）大约多久停稳。
    static let transitionDuration: TimeInterval = 0.5

    /// 顶上筛选胶囊选中的那一类存在本机的键（`HomeView` 的 `@AppStorage`），空串是「全部」。
    static let storedFilterKey = "primuse.home.filter"

    /// 这一面重建时的情况：哪一面、要恢复到的滚动位置、视口高度和画布宽度。
    struct Context {
        var face: String
        var scrollOffset: CGFloat
        var viewportHeight: CGFloat
        var canvasWidth: CGFloat
        var isEnabled: Bool
    }

    /// 占位离视口下沿还有多远（点，负数是已经露出来了）。不在滚动视图里时当作已经露出来。
    static func distanceBelowViewport(_ proxy: GeometryProxy) -> CGFloat {
        guard let viewport = proxy.bounds(of: .scrollView) else { return -1 }
        return (-viewport.maxY / 4).rounded() * 4
    }
}

/// 首页滚动内容的根：留出底部间距（原来那一处 `.padding(.bottom, …)`），并给出各区块记位置用的坐标系。
/// 写成一个修饰符，不在首页本来就很长的修饰链上再加一层。
struct HomeScrollContentSpace: ViewModifier {
    let bottomPadding: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.bottom, bottomPadding)
            .coordinateSpace(.named(HomeFaceStaging.contentSpace))
    }
}

/// 各面上次量到的区块位置（滚动内容坐标），只在这次运行里记着；首页页面重建后照样用。
/// 量的时候画布宽度不一样就整面作废。一面十来块，几面加起来几十个矩形。
@MainActor
final class HomeFaceStagingMemory {
    static let shared = HomeFaceStagingMemory()

    private struct Face {
        var canvasWidth: CGFloat
        var frames: [HomeSectionKind: CGRect]
    }

    private var faces: [String: Face] = [:]

    func frames(face: String, canvasWidth: CGFloat) -> [HomeSectionKind: CGRect] {
        guard let record = faces[face], abs(record.canvasWidth - canvasWidth) < 0.5 else { return [:] }
        return record.frames
    }

    func record(face: String, canvasWidth: CGFloat, section: HomeSectionKind, frame: CGRect) {
        guard canvasWidth > 0, frame.minY.isFinite, frame.height.isFinite else { return }
        if faces[face].map({ abs($0.canvasWidth - canvasWidth) >= 0.5 }) ?? true {
            faces[face] = Face(canvasWidth: canvasWidth, frames: [:])
        }
        faces[face]?.frames[section] = frame
    }
}

/// 一面的这一次重建：哪些区块先占位、已经补建了哪些。跟着那一面的视图走，换场途中旧的一面保留自己的那一份。
@MainActor
@Observable
final class HomeFaceStagingSession {
    /// 已经补建的区块（换场停稳后按顺序，或滚到跟前时）。
    private(set) var released: Set<HomeSectionKind> = []
    let face: String
    let canvasWidth: CGFloat
    let viewportHeight: CGFloat
    let isEnabled: Bool
    /// 先占位的区块，按补建先后排。
    let deferredOrder: [HomeSectionKind]
    private let placeholderHeights: [HomeSectionKind: CGFloat]
    @ObservationIgnored fileprivate var isPastTransition = false

    init(context: HomeFaceStaging.Context, sections: [HomeSectionKind], memory: HomeFaceStagingMemory = .shared) {
        face = context.face
        canvasWidth = context.canvasWidth
        viewportHeight = context.viewportHeight
        isEnabled = context.isEnabled
        let frames = context.isEnabled && context.viewportHeight > 0
            ? memory.frames(face: context.face, canvasWidth: context.canvasWidth) : [:]
        let plan = HomeFaceStagingPolicy.plan(
            tops: sections.map { section in
                HomeFaceStaging.alwaysBuilt.contains(section) ? nil : frames[section].map { Double($0.minY) }
            },
            viewportBottom: Double(context.scrollOffset + context.viewportHeight)
        )
        let deferred = plan.deferred.map { sections[$0] }
        deferredOrder = deferred
        placeholderHeights = Dictionary(
            deferred.compactMap { section in frames[section].map { (section, $0.height) } },
            uniquingKeysWith: { first, _ in first }
        )
    }
}

extension HomeFaceStagingSession {
    /// 先占位的区块在补建之前是 false。读的时候才登记 `released`：当场建的区块不跟着补建重画。
    func isBuilt(_ section: HomeSectionKind) -> Bool {
        guard deferredOrder.contains(section) else { return true }
        return released.contains(section)
    }

    func placeholderHeight(_ section: HomeSectionKind) -> CGFloat {
        placeholderHeights[section] ?? 0
    }

    func record(_ section: HomeSectionKind, frame: CGRect, memory: HomeFaceStagingMemory = .shared) {
        guard isEnabled else { return }
        memory.record(face: face, canvasWidth: canvasWidth, section: section, frame: frame)
    }

    /// 这一面还是不是眼下选中的那一面。换到别的面之后，滚动位置跳到那一面记着的地方，正在退场的这一面的占位
    /// 可能滑进视口：那时不为一个马上就要拆掉的面去建区块。
    var isCurrentFace: Bool {
        let stored = UserDefaults.standard.string(forKey: HomeFaceStaging.storedFilterKey) ?? ""
        return (stored.isEmpty ? "overview" : stored) == face
    }

    func approach(_ section: HomeSectionKind, distanceBelowViewport: CGFloat) {
        guard isCurrentFace, HomeFaceStagingPolicy.buildsOnApproach(
            distanceBelowViewport: Double(distanceBelowViewport),
            viewportHeight: Double(viewportHeight),
            isPastTransition: isPastTransition
        ) else { return }
        release(section)
    }

    func release(_ section: HomeSectionKind) {
        guard !released.contains(section) else { return }
        released.insert(section)
    }

    /// 换场停稳后，等滚动停下再从上到下逐块补建，一块一帧左右，不把几块挤进同一帧。
    func buildDeferredSections() async {
        guard !deferredOrder.isEmpty else { return }
        let startedAt = Date()
        UserScrollActivityMonitor.shared.recordInteraction(lasting: HomeFaceStaging.transitionDuration)
        try? await Task.sleep(for: .seconds(HomeFaceStaging.transitionDuration))
        guard !Task.isCancelled else { return }
        isPastTransition = true
        let builtEarly = released.count
        for section in deferredOrder where !released.contains(section) {
            await UserScrollActivityMonitor.shared.waitUntilSettled()
            guard !Task.isCancelled else { return }
            release(section)
            try? await Task.sleep(for: .milliseconds(50))
        }
        #if DEBUG
        let elapsed = Int((Date().timeIntervalSince(startedAt) * 1000).rounded())
        plog("🏠 face staging \(face) deferred=\(deferredOrder.count) builtOnScroll=\(builtEarly) done=\(elapsed)ms")
        #endif
    }
}

/// 首页各区块的排布外层：照 `layout` 排，每块套一层，先占位的先画同高度的空白。
///
/// `wideSpan` 给出每块在宽画布上占整行(true)还是半栏(false),nil 是不标。标记打在每块这一层
/// (排布容器的直接子视图)上:打在区块内容里的话,隔着外面这层套子和量尺寸的修饰符,排布容器读不到。
struct HomeStagedSections<Row: View>: View {
    let layout: AnyLayout
    let sections: [HomeSectionKind]
    let wideSpan: (HomeSectionKind) -> Bool?
    @ViewBuilder let row: (HomeSectionKind) -> Row
    @State private var session: HomeFaceStagingSession

    init(
        layout: AnyLayout,
        sections: [HomeSectionKind],
        staging: HomeFaceStaging.Context,
        wideSpan: @escaping (HomeSectionKind) -> Bool? = { _ in nil },
        @ViewBuilder row: @escaping (HomeSectionKind) -> Row
    ) {
        self.layout = layout
        self.sections = sections
        self.wideSpan = wideSpan
        self.row = row
        // 只在这一面第一次建出来时用到；之后首页重画传进来的新值被 SwiftUI 丢掉，这一面一直用最初那一份。
        _session = State(initialValue: HomeFaceStagingSession(context: staging, sections: sections))
    }

    var body: some View {
        #if os(iOS)
        if session.isEnabled && UIDevice.current.userInterfaceIdiom == .phone && !PMFoldableDevice.isFoldable {
            // 普通手机始终是单栏，切回首页时只挂载视口附近的封面。折叠屏沿用同一棵可转为双栏的视图树。
            HomePhoneSections(sections: sections) { section in
                HomeStagedSectionSlot(section: section, session: session) { row(section) }
            }
            .task { await session.buildDeferredSections() }
        } else {
            adaptiveSections
        }
        #else
        adaptiveSections
        #endif
    }

    private var adaptiveSections: some View {
        layout {
            ForEach(sections) { section in
                HomeStagedSectionSlot(section: section, session: session) {
                    row(section)
                }
                .layoutValue(key: HomeWideSpanLayoutKey.self, value: wideSpan(section))
            }
        }
        .task { await session.buildDeferredSections() }
    }
}

/// 惰性列表的行会随滚动卸载。将跳转状态和目标留在列表外，复用原来的详情页和缩放来源。
struct HomeSectionNavigation {
    let album: Binding<Album?>
    let allIntents: Binding<Bool>
    let songs: Binding<ListeningIntent?>
}

extension EnvironmentValues {
    @Entry var homeSectionNavigation: HomeSectionNavigation? = nil
}

extension View {
    func homeSectionAlbumDestination(_ album: Binding<Album?>, parent: HomeSectionNavigation?) -> some View {
        self.if(parent == nil) { view in
            view.navigationDestination(item: album) { value in
                AlbumDetailView(album: value).mediaZoomDestination(.album, id: value.id)
            }
        }
    }
}

#if os(iOS)
struct HomePhoneSections<Row: View>: View {
    let sections: [HomeSectionKind]
    @ViewBuilder let row: (HomeSectionKind) -> Row
    @State private var album: Album?
    @State private var showsAllIntents = false
    @State private var songs: ListeningIntent?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(sections, content: cell)
        }
        .padding(.bottom, -HomePhoneSectionLayout.spacing)
        .frame(minHeight: 0)
        .environment(\.homeSectionNavigation, HomeSectionNavigation(album: $album, allIntents: $showsAllIntents, songs: $songs))
        .homeSectionAlbumDestination($album, parent: nil)
        .navigationDestination(isPresented: $showsAllIntents) { ListeningIntentsPage() }
        .navigationDestination(item: $songs) { ListeningIntentSongsView(intent: $0) }
    }

    nonisolated private func cell(_ section: HomeSectionKind) -> some View {
        LazyItemCell { HomePhoneSectionLayout { row(section) } }
    }
}

/// LazyVStack 会给零高度的区块也留间距。只让有内容的行带下间距，末尾统一扣掉一次。
private struct HomePhoneSectionLayout: Layout {
    static let spacing: CGFloat = 24
    private let column = HomeSingleColumnSectionsLayout(spacing: spacing)

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        var size = column.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
        if size.height > 0 { size.height += Self.spacing }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        column.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
    }
}
#endif

private struct HomeStagedSectionSlot<Content: View>: View {
    let section: HomeSectionKind
    let session: HomeFaceStagingSession
    @ViewBuilder let content: () -> Content

    var body: some View {
        if session.isBuilt(section) {
            content()
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named(HomeFaceStaging.contentSpace))
                } action: { frame in
                    session.record(section, frame: frame)
                }
        } else {
            Color.clear
                .frame(height: session.placeholderHeight(section))
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    HomeFaceStaging.distanceBelowViewport(proxy)
                } action: { distance in
                    session.approach(section, distanceBelowViewport: distance)
                }
        }
    }
}
