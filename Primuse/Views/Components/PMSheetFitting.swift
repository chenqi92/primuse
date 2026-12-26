import SwiftUI

#if os(iOS)
extension View {
    /// 固定内容的面板（确认框、小编辑器）默认停在半屏；矮屏上（iPhone SE、iPhone Duo 外屏）半屏装不下
    /// 全部内容时，改停在刚好装下内容的高度（最多拉满）。挂在面板里真正滚动的那块内容上（ScrollView / List）。
    ///
    /// 普通 iPhone 半屏装得下的面板，detent 原样是 `[.medium, .large]`，外观不变。只给「内容就该一眼看全」
    /// 的面板用；队列、加入歌单这类本来就是半屏先露一截、往上拉看全的列表不要挂。
    func pmFitsContentInSheet() -> some View {
        modifier(PMContentFittingSheetDetents())
    }

    /// 系统竖栏（iPhone Duo）那一侧，面板里的内容不必再让出竖栏的宽度：面板本身已经铺满屏宽，
    /// 竖栏那一段被面板盖住了。只要面板没有伸进竖排状态栏与摄像头那块遮挡区，左右边距就取对称。
    /// 没有竖栏的设备原样返回。
    func pmSheetSymmetricMargins() -> some View {
        modifier(PMSheetSymmetricMargins())
    }
}

/// 面板自适应高度的状态机：最多连调 4 次，但在屏幕旋转、iPad 分屏调宽或动态字号变更后重置计数，
/// 避免耗尽配额后永久拒绝重算导致内容裁切。
struct PMSheetFittingState: Equatable {
    static let maxAdjustments = 4

    var fittedHeight: CGFloat?
    var fillsHeight = false
    var selection: PresentationDetent = .medium
    private(set) var adjustments = 0
    private(set) var lastFullSheetHeight: CGFloat?

    mutating func resetBudget() {
        adjustments = 0
    }

    @discardableResult
    mutating func fit(
        requiredHeight: CGFloat,
        visibleHeight: CGFloat,
        bottomSafeArea: CGFloat,
        fullSheetHeight: CGFloat
    ) -> Bool {
        guard visibleHeight > 0, requiredHeight > 1, fullSheetHeight > 0 else { return false }
        if let previous = lastFullSheetHeight, abs(previous - fullSheetHeight) > 1 {
            adjustments = 0
        }
        lastFullSheetHeight = fullSheetHeight
        guard adjustments < Self.maxAdjustments else { return false }
        let overflow = requiredHeight - visibleHeight
        if fillsHeight {
            guard requiredHeight < fullSheetHeight - 1 else { return false }
            adjustments += 1
            settle(at: max((requiredHeight - bottomSafeArea).rounded(.up), 1), limit: fullSheetHeight, bottomSafeArea: bottomSafeArea)
            return true
        } else if let currentFitted = fittedHeight {
            guard selection == .height(currentFitted), abs(overflow) > 1 else { return false }
            adjustments += 1
            settle(at: max(currentFitted + overflow.rounded(.up), 1), limit: fullSheetHeight, bottomSafeArea: bottomSafeArea)
            return true
        } else {
            guard selection == .medium, overflow > 1 else { return false }
            adjustments += 1
            settle(at: max((requiredHeight - bottomSafeArea).rounded(.up), 1), limit: fullSheetHeight, bottomSafeArea: bottomSafeArea)
            return true
        }
    }

    private mutating func settle(at height: CGFloat, limit: CGFloat, bottomSafeArea: CGFloat) {
        if height + bottomSafeArea >= limit {
            fittedHeight = nil
            fillsHeight = true
            selection = .large
        } else {
            fillsHeight = false
            fittedHeight = height
            selection = .height(height)
        }
    }
}

private struct PMContentFittingSheetDetents: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// 滚动内容完整显示要多高（内容本身 + 滚动视图上下让出的那几段：导航栏、底部按钮区）。
    /// 用滚动视图报上来的内容高度算，不用它的容器高度：列表在面板改变高度时不一定跟着报新的容器尺寸。
    @State private var requiredHeight: CGFloat = 0
    /// 面板这一层的可见高度(连同上下安全区)。
    @State private var visibleHeight: CGFloat = 0
    /// 面板底部的安全区(home 指示条)。`.height` 这一档量的是它之上的高度。
    @State private var bottomSafeArea: CGFloat = 0
    @State private var fitting = PMSheetFittingState()
    /// 面板自己所在的那扇窗。iPad 多窗口下前台不止一扇，不能按场景去全局里找。
    @State private var localWindow = PMSheetLocalWindow()

    func body(content: Content) -> some View {
        content
            .background { PMSheetWindowProbe(localWindow: localWindow, onAttach: fit) }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
            } action: { _, value in
                requiredHeight = value
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                // 与滚动视图的内容高度同一口径：连上下伸进去的安全区(导航栏、home 指示条)一起算。
                proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
            } action: { height in
                visibleHeight = height
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.safeAreaInsets.bottom
            } action: { inset in
                bottomSafeArea = inset
            }
            .onChange(of: requiredHeight) { _, _ in
                fit()
            }
            .onChange(of: visibleHeight) { _, _ in
                fit()
            }
            .onChange(of: dynamicTypeSize) { _, _ in
                fitting.resetBudget()
                fit()
            }
            .environment(\.pmSheetContentOverflowed, fitting.fillsHeight || fitting.fittedHeight != nil)
            .presentationDetents(
                fitting.fillsHeight ? [.large] : fitting.fittedHeight.map { [.height($0), .large] } ?? [.medium, .large],
                selection: $fitting.selection
            )
    }

    private func fit() {
        guard let limit = localWindow.fullSheetHeight else { return }
        fitting.fit(
            requiredHeight: requiredHeight,
            visibleHeight: visibleHeight,
            bottomSafeArea: bottomSafeArea,
            fullSheetHeight: limit
        )
    }
}

@MainActor
private final class PMSheetLocalWindow {
    weak var probe: UIView?

    /// 全屏档大约有多高：所在窗口的高度减去顶部安全区。用到时现读，窗口改了大小也是新的。
    var fullSheetHeight: CGFloat? {
        guard let window = probe?.window else { return nil }
        return window.bounds.height - window.safeAreaInsets.top
    }
}

/// 垫在面板内容背后、不接触摸的探针，只为拿到面板所在的窗口。
private struct PMSheetWindowProbe: UIViewRepresentable {
    let localWindow: PMSheetLocalWindow
    let onAttach: () -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.onAttach = onAttach
        localWindow.probe = view
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onAttach = onAttach
        localWindow.probe = uiView
    }

    final class ProbeView: UIView {
        var onAttach: (() -> Void)?
        private var lastWindowHeight: CGFloat?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window else { return }
            lastWindowHeight = window.bounds.height
            // 可能落在 SwiftUI 的更新过程里，推到下一拍再改状态。
            Task { @MainActor [weak self] in self?.onAttach?() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let height = window?.bounds.height else { return }
            if let previous = lastWindowHeight, abs(previous - height) > 1 {
                lastWindowHeight = height
                Task { @MainActor [weak self] in self?.onAttach?() }
            } else {
                lastWindowHeight = height
            }
        }
    }
}

private struct PMSheetContentOverflowedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 这个面板在半屏里装不下、已经改停到按内容算的高度。面板里的排版可以据此收紧一档
    /// （比如两颗按钮改成并排）；普通 iPhone 上半屏装得下时恒为 false。
    var pmSheetContentOverflowed: Bool {
        get { self[PMSheetContentOverflowedKey.self] }
        set { self[PMSheetContentOverflowedKey.self] = newValue }
    }
}

private struct PMSheetSymmetricMargins: ViewModifier {
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    /// 面板这块区域里没有正在生效的遮挡区（竖排状态栏、前置摄像头）。
    @State private var isClearOfOcclusion = false

    func body(content: Content) -> some View {
        content
            .ignoresSafeArea(
                .container,
                edges: verticalBarEdge != nil && isClearOfOcclusion ? .horizontal : []
            )
            .onGeometryChange(for: Bool.self) { proxy in
                let height = Double(proxy.size.height)
                return PMReservedRegions.activeOcclusions(in: proxy).allSatisfy { region in
                    region.maxY <= 0 || region.minY >= height
                }
            } action: { isClear in
                isClearOfOcclusion = isClear
            }
    }
}
#endif
