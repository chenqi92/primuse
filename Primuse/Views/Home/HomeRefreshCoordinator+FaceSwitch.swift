import SwiftUI

/// 大标题收放过程中，竖屏手机的可用高度可能逐帧变化。保留最近一次测量，
/// 避免刷新所有首页区块。初次布局、转屏和分栏宽度变化立即生效。
struct HomeCanvasMeasurement: ViewModifier {
    @Binding var size: CGSize
    let coalescesHeight: Bool
    @State private var pending: CGSize?

    enum Update: Equatable {
        case unchanged, immediate, afterMotion
    }

    static func update(from old: CGSize, to new: CGSize, coalescesHeight: Bool) -> Update {
        guard new.width > 0, new.height > 0 else { return .unchanged }
        guard old.height > 0, abs(new.width - old.width) <= 0.5 else { return .immediate }
        let delta = abs(new.height - old.height)
        guard delta > 0.5 else { return .unchanged }
        return coalescesHeight && old.height > old.width && new.height > new.width && delta <= 96
            ? .afterMotion : .immediate
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { next in
                switch Self.update(from: size, to: next, coalescesHeight: coalescesHeight) {
                case .unchanged: pending = nil
                case .immediate: pending = nil; size = next
                case .afterMotion: pending = next
                }
            }
            .task(id: pending) {
                guard let latest = pending else { return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard !Task.isCancelled, pending == latest else { return }
                pending = nil
                size = latest
            }
    }
}

extension HomeRefreshCoordinator {
    /// 首页顶部换了一面（全部、音乐、电台……）时调用：只停掉还在等的去抖与歌单刷新。
    ///
    /// 已经在后台跑的顶部封面、最近添加与为你推荐的整库重算让它跑完：它们写回前各自核对签名
    /// （`homeSnapshotSignature == signature`），跑完记下签名，之后切回音乐那一面时 `needsRefresh(for:)` 为假、
    /// `pendingSignature` 也对得上，不再从头重算。以前切走就整套取消，大曲库上一轮要算二十来秒，来回切时永远算不完，
    /// 每次切回来都重开一轮。首页看不见、播放页盖住、退到后台时仍走 `cancelAll()`。
    func cancelPendingRefreshes() {
        debounceTask?.cancel()
        debounceTask = nil
        playlistRefreshTask?.cancel()
        playlistRefreshTask = nil
    }

    /// 离开这一面时记下滚到哪了。
    func rememberScroll(on page: HomeScrollPage) {
        scrollOffsets[page.key] = scrollY
    }

    /// 换到 `page` 以后从哪里开始。同一套排版里换面，回到那一面离开时的位置；换了一套排版就从顶上开始，
    /// 记着的位置都是照另一套排版量的，一并作废。
    func scrollStart(on page: HomeScrollPage, comingFrom previous: HomeScrollPage) -> CGFloat {
        if page.scheme != previous.scheme { scrollOffsets = [:] }
        return scrollOffsets[page.key] ?? 0
    }
}

/// 首页此刻显示的是哪一页：顶上筛选的那一面，加上用的哪一套排版。
struct HomeScrollPage: Equatable {
    /// 顶上筛选的那一面，「全部」是 `overview`。
    var face: String
    /// 自由排版方案的编号，默认首页是 nil。
    var scheme: String?

    /// 默认首页只用面的名字；自由排版的每一套各记各的，刚换过来时不会读到另一套排版留下的位置。
    var key: String { scheme.map { "\(face)@\($0)" } ?? face }
}

/// 换面、换排版以后把首页滚到该开始的地方。不带动画：新的一页刚建出来，不该看着它从旧位置滑过去。
struct HomeScrollRestoration: ViewModifier {
    let page: HomeScrollPage
    let coordinator: HomeRefreshCoordinator
    @Binding var position: ScrollPosition

    func body(content: Content) -> some View {
        content.onChange(of: page) { previous, page in
            let start = coordinator.scrollStart(on: page, comingFrom: previous)
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { position.scrollTo(y: start) }
        }
    }
}
