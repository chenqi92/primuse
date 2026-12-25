import PrimuseKit
import SwiftUI

/// iPhone Duo 开着首页开合时，留在原来看的那一块（判定见 `HomeFoldPlacePolicy`）。
///
/// 各区块把自己在滚动内容里的位置报到这里，滚动区报滚到哪、有多大。宽窄一变，先按变之前的位置认下停在哪一块，
/// 等新排法落定再把它放回来。谁先报不一定，所以两边第一个报出新宽度的那一下就认，之后的新位置不再拿来认。
/// 认下的那一处开合完了也留着：展开看一眼又合上，中间没滑过，回到原来那一点，不拿展开后停的地方重新认。
/// 不是可观察对象：报位置只在这里记一笔，不会让首页重画。
@MainActor
final class HomeFoldPlaceKeeper {
    /// 滚动区此刻的样子：滚到哪、有多大、滚到底时 `y` 是多少。
    struct Viewport: Equatable, Sendable {
        var y: CGFloat
        var size: CGSize
        var bottomY: CGFloat
    }

    /// 一块报上来的位置，连同它所在滚动区此刻多宽：宽度变了就是换了排法，前面记的位置不再作数。
    struct Reading: Equatable, Sendable {
        var frame: CGRect
        var viewportWidth: CGFloat
    }

    /// 跟着区块的视图走：区块拆掉了，它报过的位置也就不算了。
    final class Owner: Sendable {}

    private struct Entry {
        var slot: HomeFoldPlacePolicy.Slot
        weak var owner: Owner?
    }

    private var entries: [String: Entry] = [:]
    private var entriesWidth: CGFloat = 0
    private var viewport: Viewport?
    /// 正在开合：从宽窄第一次变到把原来那一块放回来为止。
    private var isFolding = false
    private var widthChangedAt: TimeInterval = 0
    /// 最近一次开合认下的那一处。停在顶上时是 nil。
    private var place: HomeFoldPlacePolicy.Place?
    /// 那次开合以后页面该停在哪儿。还停在这儿就是人没滑过。
    private var restingY: CGFloat?
    /// 这一次开合里已经放回去过。之后人自己又滑了，就不再拽回来。
    private var hasRestored = false
    /// 上一次要求滚到哪儿。
    private var requestedY: CGFloat?

    /// 只有折叠屏要管。普通手机、平板转屏时的停留位置照旧。
    static var isAvailable: Bool {
        #if os(iOS)
        PMFoldableDevice.isFoldable
        #else
        false
        #endif
    }

    func record(_ id: String, _ reading: Reading, owner: Owner) {
        guard reading.viewportWidth > 0 else { return }
        if abs(reading.viewportWidth - entriesWidth) > 1 {
            if entriesWidth > 0 { beginFold() }
            entries = [:]
            entriesWidth = reading.viewportWidth
        }
        entries[id] = Entry(
            slot: .init(
                id: id, minX: Double(reading.frame.minX), minY: Double(reading.frame.minY), height: Double(reading.frame.height)
            ),
            owner: owner
        )
    }

    /// 返回 true：宽窄变了，等新排法落定后把原来那一块放回来（`target`），再调 `finishFold`。
    func viewportChanged(to next: Viewport) -> Bool {
        let changesWidth = viewport.map { abs($0.size.width - next.size.width) > 1 } ?? false
        if changesWidth { beginFold() }
        viewport = next
        return changesWidth
    }

    /// 该滚到哪儿；原来就在顶上、那一块没了、已经停在那儿、放回去以后人又滑了，都不用动。
    /// 新页面短、滚不到那么下面的，停在底上。
    func target() -> CGFloat? {
        guard isFolding, !hasRestored || isUntouched, let place, let viewport,
              let y = HomeFoldPlacePolicy.scrollY(for: place, slots: slots, viewportHeight: Double(viewport.size.height))
        else { return nil }
        let target = min(CGFloat(y), viewport.bottomY)
        restingY = target
        hasRestored = true
        guard abs(target - viewport.y) > 2 else { return nil }
        // 和上一次要求的一模一样时系统当成没变，不会再滚：中间被收到过短页面的底上，就回不来了。差一点点才会真的再滚一次。
        let request = target == requestedY ? target - 0.01 : target
        requestedY = request
        return request
    }

    func finishFold() {
        isFolding = false
    }

    /// 页面还停在上次开合以后的地方。页面变短时系统把位置收到底上的，也算没滑过。
    private var isUntouched: Bool {
        guard let restingY, let viewport else { return false }
        return abs(min(restingY, viewport.bottomY) - viewport.y) <= 2
    }

    private var slots: [HomeFoldPlacePolicy.Slot] {
        entries.values.filter { $0.owner != nil }.map(\.slot)
    }

    /// 一次开合会连着报几个宽度：途中认下的位置不变，只是放回去的那一步重来。隔得久了是又一次开合：上次放回去以后
    /// 没滑过的，还认上次那一处；滑过了才照眼前的位置重新认。
    private func beginFold() {
        let now = ProcessInfo.processInfo.systemUptime
        let isSameFold = isFolding && now - widthChangedAt < 2
        widthChangedAt = now
        isFolding = true
        hasRestored = false
        guard !isSameFold, !isUntouched else { return }
        place = viewport.flatMap { HomeFoldPlacePolicy.place(scrollY: Double($0.y), slots: slots) }
        restingY = viewport?.y
    }
}

extension EnvironmentValues {
    /// 首页各区块往这里报自己的位置；不是折叠屏、或者在编辑页里时是 nil。
    @Entry var homeFoldPlace: HomeFoldPlaceKeeper? = nil
}

extension View {
    /// 挂在首页的每一块上：把这一块的位置报给 `HomeFoldPlaceKeeping` 那个滚动区。
    func homeFoldSlot(_ id: String) -> some View {
        modifier(HomeFoldSlot(id: id))
    }
}

/// 挂在首页的滚动区上：接上滚动位置，iPhone Duo 开合后停在原来那一块。
struct HomeFoldPlaceKeeping: ViewModifier {
    let keeper: HomeFoldPlaceKeeper
    @Binding var position: ScrollPosition
    /// 编辑页、不是折叠屏的设备上只接滚动位置。同一个页面里不会变。
    let isEnabled: Bool
    /// 宽窄每变一次加一。开合途中连着报几个宽度时，只按最后一次排时间。
    @State private var folds = 0

    func body(content: Content) -> some View {
        if isEnabled {
            content
                .scrollPosition($position)
                .environment(\.homeFoldPlace, keeper)
                .onScrollGeometryChange(for: HomeFoldPlaceKeeper.Viewport.self) { geometry in
                    // 容器的高已经扣掉上下留白，内容的高减去它就是最远能滚到哪（同 `ScrollSettler`）。
                    HomeFoldPlaceKeeper.Viewport(
                        y: max(0, geometry.contentOffset.y + geometry.contentInsets.top),
                        size: geometry.containerSize,
                        bottomY: max(0, geometry.contentSize.height - geometry.containerSize.height)
                    )
                } action: { _, viewport in
                    if keeper.viewportChanged(to: viewport) { folds += 1 }
                }
                .task(id: folds) { await restorePlace() }
        } else {
            content.scrollPosition($position)
        }
    }

    /// 先等这一轮排版把各块的新位置报上来；区块滑到新位置的动画里高度还会变，落定后再校正一次。
    private func restorePlace() async {
        guard folds > 0 else { return }
        for delay in [Duration.milliseconds(30), .milliseconds(400)] {
            do { try await Task.sleep(for: delay) } catch { return }
            guard let y = keeper.target() else { continue }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { position.scrollTo(y: y) }
        }
        keeper.finishFold()
    }
}

private struct HomeFoldSlot: ViewModifier {
    let id: String
    @Environment(\.homeFoldPlace) private var keeper
    @State private var owner = HomeFoldPlaceKeeper.Owner()

    func body(content: Content) -> some View {
        if let keeper {
            content.onGeometryChange(for: HomeFoldPlaceKeeper.Reading.self) { proxy in
                HomeFoldPlaceKeeper.Reading(
                    frame: proxy.frame(in: .named(HomeFaceStaging.contentSpace)),
                    viewportWidth: proxy.bounds(of: .scrollView)?.width ?? 0
                )
            } action: { reading in
                keeper.record(id, reading, owner: owner)
            }
        } else {
            content
        }
    }
}
