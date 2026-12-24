import Foundation

/// 菜单里点一下就会换掉整页（连同挂着这颗菜单的那一层）时，等菜单收起来再换。
///
/// 菜单收起动画还没做完、挂着它的那一层就被拆掉，系统会去访问已经释放的视图，1.9.7 在歌曲行上
/// 因此闪退过。同一个对象连着选几次只做最后一次，对象没了也照样做完；`change` 在真正换的那一刻才跑，
/// 读到的是那时的存档，中间经 iCloud 传来的改动不会被盖掉。
@MainActor
public final class DeferredMenuChange {
    /// 顶栏上的系统菜单收回按钮里大约要 0.35 秒，留一点余量。
    public nonisolated static let menuDismissal: Duration = .milliseconds(380)

    private let delay: Duration
    private var pending: Task<Void, Never>?

    public init(delay: Duration = DeferredMenuChange.menuDismissal) {
        self.delay = delay
    }

    public func run(_ change: @escaping @MainActor () -> Void) {
        pending?.cancel()
        let delay = self.delay
        pending = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            change()
        }
    }
}
