import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 首页顶上点选换一面的「同向横推」（规则见 `HomeFaceSwitchTransitionPolicy`）：旧的一面截图盖住、朝离开的方向
/// 移着淡掉（`PageSwitchCover`），新的一面出现时从另一侧推进来。只管点选；手指横滑翻页仍是整页跟手滑。
/// 普通引用（非 `@Observable`）：记录与认领不触发重算。
@MainActor
final class HomeFaceSwitchMotion {
    #if os(iOS)
    private weak var anchor: UIView?
    #endif
    /// 新的一面（`face`）出现时从多远推进来（点，带方向）；认领一次就清掉。
    private var pendingEntry: (face: String, offset: CGFloat)?
    /// 这一次是点选、旧的一面已经截图盖住：两面都不再做 SwiftUI 的过渡（见 `HomeFaceSwitchTransition.transition`）。
    private(set) var isCovering = false
    private var musicPageGeneration: UInt = 0

    enum PageID: Hashable {
        case face(ListeningSpace?)
        case sharedMusic(UInt)
    }

    /// iPad 的「全部」和「音乐」共用主视觉和音乐区块。点选时旧画面已有截图，保留宽布局里这些区块的视图身份。
    /// 横滑需要同时摆出新旧两面，仍然分开建。
    func pageID(for selection: ListeningSpace?, isPhone: Bool) -> PageID {
        #if os(iOS)
        if !isPhone, selection == nil || selection == .music {
            return .sharedMusic(musicPageGeneration)
        }
        #endif
        return .face(selection)
    }

    /// 换面之前调用。横滑（`swipeDirection` 不为空）不盖，照旧走整页横滑。
    func begin(from: ListeningSpace?, to: ListeningSpace?, spaces: [ListeningSpace], swipeDirection: CGFloat?,
               isRightToLeft: Bool, reduceMotion: Bool) {
        pendingEntry = nil
        isCovering = false
        #if os(iOS)
        defer {
            if !isCovering { musicPageGeneration &+= 1 }
        }
        guard swipeDirection == nil else { return }
        let side = reduceMotion ? nil : HomeFaceSwitchTransitionPolicy.entrySide(
            from: from, to: to, in: spaces, isRightToLeft: isRightToLeft
        ).map { CGFloat($0) }
        let travel = CGFloat(HomeFaceSwitchTransitionPolicy.travel)
        guard let cover = coverVisibleFace() else { return }
        isCovering = true
        if let side { pendingEntry = (to?.rawValue ?? "overview", side * travel) }
        // 下一拍再走：这一拍里换面、建新的一面，淡出跟新的一面的第一帧一起提交。
        Task { @MainActor in
            PageSwitchCover.fade(cover, duration: HomeFaceSwitchTransitionPolicy.duration, slide: -(side ?? 0) * travel)
        }
        #endif
    }

    /// 新的一面出现时认领进场的位移，一次换面只给一回。
    func takeEntry(for face: String) -> CGFloat? {
        guard let entry = pendingEntry, entry.face == face else { return nil }
        pendingEntry = nil
        return entry.offset
    }

    #if os(iOS)
    func attach(_ view: UIView) {
        anchor = view
    }

    /// 截下这一面此刻看得见的部分：从这一面的顶（顶部已经滚出去时从可见区的顶）到可见区的底，
    /// 上面的筛选胶囊和底下标签栏、迷你播放条那一截不盖。
    private func coverVisibleFace() -> UIView? {
        guard let anchor, let window = anchor.window else { return nil }
        var visible = window.bounds
        if let scroll = anchor.pageSwitchEnclosingScrollView {
            visible = scroll.convert(scroll.bounds, to: window).inset(by: UIEdgeInsets(
                top: scroll.safeAreaInsets.top, left: 0, bottom: scroll.safeAreaInsets.bottom, right: 0
            ))
        }
        let top = max(anchor.convert(anchor.bounds, to: window).minY, visible.minY)
        return PageSwitchCover.cover(
            CGRect(x: visible.minX, y: top, width: visible.width, height: visible.maxY - top), in: window
        )
    }
    #endif
}

enum HomeFaceSwitchTransition {
    /// 首页换面时新旧两面的过渡。点选已经截图盖住时两面都不动（旧的那张截图在淡、新的一面由 `HomeFaceSwitchEntry` 推进来）；
    /// 横滑时旧的一面顺着手指退出、新的从另一侧进来；盖不上（预览）时照旧淡入并上浮一点。
    static func transition(swipeDirection: CGFloat?, width: CGFloat, reduceMotion: Bool, isCovered: Bool) -> AnyTransition {
        if isCovered { return .identity }
        guard !reduceMotion else { return .opacity }
        if let direction = swipeDirection {
            let distance = max(width, 320)
            return .asymmetric(insertion: .offset(x: -direction * distance), removal: .offset(x: direction * distance))
        }
        return .asymmetric(insertion: .opacity.combined(with: .offset(y: 10)), removal: .opacity)
    }
}

/// 挂在首页每一面上：记下这一面在窗口里的位置（换面时截图用），点选换来的这一面从所点那一侧推进来。
/// 只是绘制位移，不动布局；先在起点画一帧，下一拍再推到位（同 `MinimalPageEntryNudge`）。
struct HomeFaceSwitchEntry: ViewModifier {
    let motion: HomeFaceSwitchMotion
    let face: String
    @State private var offset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .offset(x: offset)
            #if os(iOS)
            .background { PageSwitchAnchor { [motion] in motion.attach($0) } }
            #endif
            .onAppear(perform: enter)
            .onChange(of: face) { _, _ in enter() }
    }

    private func enter() {
        guard let start = motion.takeEntry(for: face) else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { offset = start }
        Task { @MainActor in
            withAnimation(.easeOut(duration: HomeFaceSwitchTransitionPolicy.duration)) { offset = 0 }
        }
    }
}
