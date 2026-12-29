import SwiftUI
import PrimuseKit

/// 播放页遮住首页时沿用最后一排卡片，不再让视图订阅播放变化。露出时重新读取已失效的派生值。
@MainActor
final class HomeShelfRows<Item> {
    private let cache = ObservedDerivation<Int, [Item]>()
    private var lastRows: [Item]?

    func value(for limit: Int, covered: Bool, compute: () -> [Item]) -> [Item] {
        if covered, let lastRows { return lastRows }
        let rows = cache.value(for: limit, compute: compute)
        lastRows = rows
        return rows
    }
}

/// 首页切换时用上次量到的高度给屏幕外的区块占位。普通 iPhone 和 iPad 首次展示也能用加载骨架估高，
/// 接近视口再构造，滑出后保留，防止高度变化反复触发卸载。折叠屏开合会改变栏数，保留完整排版。
/// 设置里的首页编辑页始终单栏，各种设备都用估高：操作条当场就在，框里的内容排队一块块建。
enum HomeFaceStaging {
    @MainActor static var loadsOnApproach: Bool {
        #if os(iOS)
        let idiom = UIDevice.current.userInterfaceIdiom
        return idiom == .pad || (idiom == .phone && !PMFoldableDevice.isFoldable)
        #else
        false
        #endif
    }

    /// 首页滚动内容的坐标系名字，见 `HomeScrollContentSpace`。
    static let contentSpace = "home.scrollContent"

    /// 「接着听」那一格在「全部」里排出两块，量不出一个整体的高度：不占位，总是当场建。
    static let alwaysBuilt: Set<HomeSectionKind> = [.continueSpaces]

    /// 换场动画（0.42 秒的弹簧）大约多久停稳。
    static let transitionDuration: TimeInterval = 0.5

    /// 顶上筛选胶囊选中的那一类存在本机的键（`HomeView` 的 `@AppStorage`），空串是「全部」。
    static let storedFilterKey = "primuse.home.filter"

    /// 设置里首页编辑页的名字。框里的内容比真首页窄一圈，量到的位置不能混着用。
    static let editorFace = "editor"

    /// 这一面重建时的情况：哪一面、要恢复到的滚动位置、视口高度和画布宽度。
    struct Context {
        var face: String
        var scrollOffset: CGFloat
        var viewportHeight: CGFloat
        var canvasWidth: CGFloat
        var isEnabled: Bool
        var estimatedHeight: (@MainActor (HomeSectionKind) -> CGFloat?)? = nil
        var tabOwner: HomeRefreshCoordinator? = nil
        /// 首页编辑页：排队的只是每块框里的内容（`HomeStagedSectionSlot.isPreview`），操作条不等；
        /// 屏幕外的也接着一块块补完，不用等滚到跟前。
        var stagesPreviews = false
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
    private let slots: [HomeSectionKind: Slot]
    let face: String
    let canvasWidth: CGFloat
    let viewportHeight: CGFloat
    let isEnabled: Bool
    let stagesPreviews: Bool
    /// 先占位的区块，按补建先后排。
    let deferredOrder: [HomeSectionKind]
    @ObservationIgnored private var placeholderHeights: [HomeSectionKind: CGFloat]
    @ObservationIgnored private var measured: [HomeSectionKind: CGRect] = [:]
    private let loadsOnApproach: Bool
    fileprivate var isPastTransition = false

    init(
        context: HomeFaceStaging.Context, sections: [HomeSectionKind],
        memory: HomeFaceStagingMemory = .shared, preserving previous: HomeFaceStagingSession? = nil
    ) {
        face = context.face
        canvasWidth = context.canvasWidth
        let estimate = context.isEnabled ? context.estimatedHeight : nil
        loadsOnApproach = estimate != nil
        let viewport = context.viewportHeight > 0 || estimate == nil
            ? context.viewportHeight : CGFloat(HomeLoadingSkeletonPolicy.unmeasuredViewportHeight)
        viewportHeight = viewport
        isEnabled = context.isEnabled
        stagesPreviews = context.stagesPreviews
        let frames = context.isEnabled && viewport > 0
            ? memory.frames(face: context.face, canvasWidth: context.canvasWidth) : [:]
        let bottom = Double(context.scrollOffset + viewport)
        var heights: [HomeSectionKind: CGFloat] = [:]
        var visibleCount = 0
        let tops = sections.map { section -> Double? in
            guard !HomeFaceStaging.alwaysBuilt.contains(section) else { return nil }
            if let estimate {
                guard let height = estimate(section), height.isFinite, height > 0 else { return nil }
                visibleCount += 1
                // 宽画布第一排最多两块。恢复到中途、原尺寸记录又已失效时，不能用估高挪动眼前的内容。
                guard visibleCount > 2, context.scrollOffset <= 0 || !frames.isEmpty else { return nil }
                heights[section] = height
            }
            if let frame = frames[section], frame.height > 0 {
                heights[section] = frame.height
                return Double(frame.minY)
            }
            return heights[section] == nil ? nil : bottom
        }
        let plan = HomeFaceStagingPolicy.plan(tops: tops, viewportBottom: bottom)
        deferredOrder = plan.deferred.map { sections[$0] }.filter {
            previous?.isBuilt($0) != true || $0.isCrossSpace
        }
        slots = deferredOrder.reduce(into: [:]) { $0[$1] = Slot() }
        placeholderHeights = heights
    }
}

extension HomeFaceStagingSession {
    /// 各占位独立通知。iPad 过渡后补上一个区块时，已经显示的区块不用跟着重建。
    @Observable fileprivate final class Slot {
        var isBuilt = false
    }

    func isBuilt(_ section: HomeSectionKind) -> Bool {
        slots[section]?.isBuilt ?? true
    }

    func placeholderHeight(_ section: HomeSectionKind) -> CGFloat {
        placeholderHeights[section] ?? 0
    }

    func record(_ section: HomeSectionKind, frame: CGRect, memory: HomeFaceStagingMemory = .shared) {
        guard isEnabled else { return }
        if loadsOnApproach, slots[section] != nil { measured[section] = frame }
        memory.record(face: face, canvasWidth: canvasWidth, section: section, frame: frame)
    }

    /// 仅在切走底栏标签时收回已经浏览过的远端区块。滚动期间保持挂载，
    /// 并保留当前页及其上方的所有内容，返回时滚动锚点和已量好的总高度不变。
    func leaveTab(scrollY: CGFloat) {
        guard loadsOnApproach, !slots.isEmpty, viewportHeight > 0, scrollY.isFinite else { return }
        let bottom = max(0, scrollY) + viewportHeight * (1 + CGFloat(HomeFaceStagingPolicy.approachFraction))
        for (section, slot) in slots where slot.isBuilt {
            guard let frame = measured[section], frame.minY.isFinite, frame.minY > bottom,
                  frame.height.isFinite, frame.height > 0 else { continue }
            placeholderHeights[section] = frame.height
            slot.isBuilt = false
        }
    }

    /// 这一面还是不是眼下选中的那一面。换到别的面之后，滚动位置跳到那一面记着的地方，正在退场的这一面的占位
    /// 可能滑进视口：那时不为一个马上就要拆掉的面去建区块。
    var isCurrentFace: Bool {
        let stored = UserDefaults.standard.string(forKey: HomeFaceStaging.storedFilterKey) ?? ""
        return (stored.isEmpty ? "overview" : stored) == face
    }

    func approach(_ section: HomeSectionKind) {
        // 系统筛选可能已不可用而回落到「全部」，此时存档值不代表当前页面。
        if loadsOnApproach || isCurrentFace { release(section) }
    }

    func release(_ section: HomeSectionKind) {
        guard let slot = slots[section], !slot.isBuilt else { return }
        slot.isBuilt = true
    }

    /// 换场停稳后，等滚动停下再从上到下逐块补建，一块一帧左右，不把几块挤进同一帧。
    func buildDeferredSections() async {
        guard !deferredOrder.isEmpty else { return }
        let startedAt = Date()
        UserScrollActivityMonitor.shared.recordInteraction(lasting: HomeFaceStaging.transitionDuration)
        try? await Task.sleep(for: .seconds(HomeFaceStaging.transitionDuration))
        guard !Task.isCancelled else { return }
        isPastTransition = true
        guard !loadsOnApproach || stagesPreviews else { return }
        #if DEBUG
        let builtEarly = slots.values.filter(\.isBuilt).count
        #endif
        for section in deferredOrder where !isBuilt(section) {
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
    private let staging: HomeFaceStaging.Context
    let wideSpan: (HomeSectionKind) -> Bool?
    private let row: (HomeSectionKind, HomeFaceStagingSession) -> Row
    @State private var session: HomeFaceStagingSession?

    init(
        layout: AnyLayout,
        sections: [HomeSectionKind],
        staging: HomeFaceStaging.Context,
        wideSpan: @escaping (HomeSectionKind) -> Bool? = { _ in nil },
        @ViewBuilder row: @escaping (HomeSectionKind) -> Row
    ) {
        self.layout = layout
        self.sections = sections
        self.staging = staging
        self.wideSpan = wideSpan
        self.row = { section, _ in row(section) }
    }

    /// 首页编辑页用：行里自己决定哪一部分排队（`HomeStagedSectionSlot.isPreview`）。
    init(
        layout: AnyLayout,
        sections: [HomeSectionKind],
        staging: HomeFaceStaging.Context,
        wideSpan: @escaping (HomeSectionKind) -> Bool? = { _ in nil },
        @ViewBuilder stagedRow: @escaping (HomeSectionKind, HomeFaceStagingSession) -> Row
    ) {
        self.layout = layout
        self.sections = sections
        self.staging = staging
        self.wideSpan = wideSpan
        row = stagedRow
    }

    var body: some View {
        // 页面身份保留时也要从首帧起按新筛选记位置，两个筛选各自恢复滚动高度。
        let current: HomeFaceStagingSession
        if let session, session.face == staging.face {
            current = session
        } else {
            current = HomeFaceStagingSession(context: staging, sections: sections, preserving: session)
        }
        return layout {
            ForEach(sections) { section in
                HomeStagedSectionSlot(section: section, session: current) {
                    row(section, current)
                }
                .layoutValue(key: HomeWideSpanLayoutKey.self, value: wideSpan(section))
            }
        }
        .onChange(of: staging.face, initial: true) { _, _ in
            session = current
            staging.tabOwner?.tabSections = current
        }
        .task(id: ObjectIdentifier(current)) { await current.buildDeferredSections() }
    }
}

/// 一块的位置：还没轮到的先画同高度的空白。真首页上整块排队；首页编辑页里外面的操作条不等，
/// 框里的内容（`isPreview`）排队。
struct HomeStagedSectionSlot<Content: View>: View {
    let section: HomeSectionKind
    let session: HomeFaceStagingSession
    var isPreview = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let waitsHere = isPreview == session.stagesPreviews
        if !waitsHere || session.isBuilt(section) {
            content()
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named(HomeFaceStaging.contentSpace))
                } action: { frame in
                    if waitsHere { session.record(section, frame: frame) }
                }
        } else {
            let viewport = Double(session.viewportHeight)
            let settled = session.isPastTransition
            Color.clear
                .frame(height: session.placeholderHeight(section))
                .accessibilityHidden(true)
                .onGeometryChange(for: Bool.self) { proxy in
                    HomeFaceStagingPolicy.buildsOnApproach(
                        distanceBelowViewport: Double(HomeFaceStaging.distanceBelowViewport(proxy)),
                        viewportHeight: viewport, isPastTransition: settled
                    )
                } action: { near in
                    if near { session.approach(section) }
                }
                .id(ObjectIdentifier(session))
        }
    }
}
