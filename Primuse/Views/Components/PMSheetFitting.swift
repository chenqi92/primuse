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

private struct PMContentFittingSheetDetents: ViewModifier {
    /// 滚动内容完整显示要多高（内容本身 + 滚动视图上下让出的那几段：导航栏、底部按钮区）。
    /// 用滚动视图报上来的内容高度算，不用它的容器高度：列表在面板改变高度时不一定跟着报新的容器尺寸。
    @State private var requiredHeight: CGFloat = 0
    /// 面板这一层的可见高度(连同上下安全区)。
    @State private var visibleHeight: CGFloat = 0
    /// 面板底部的安全区(home 指示条)。`.height` 这一档量的是它之上的高度。
    @State private var bottomSafeArea: CGFloat = 0
    /// 改停的高度。nil 时还是原来的半屏 / 全屏两档。
    @State private var fittedHeight: CGFloat?
    /// 内容比整屏还高，直接用系统的全屏档。`.height` 要一个超过上限的高度时会被压成和 `.large` 一样高，
    /// 量到的差值却一直补不上，于是接连改档，面板停在两个重合的档位之间。
    @State private var fillsHeight = false
    /// 面板此刻停在哪一档。只在停在最矮那一档时才按量出来的差值调整：拉到全屏时量到的空白
    /// 与改停的高度无关。
    @State private var selection: PresentationDetent = .medium
    /// 最多调几次：`.height` 量的高度含不含底部安全区因系统版本而异，第一次按差值加上去，
    /// 还差的那一点下一次补齐；再往后内容自己变化（比如按钮排法变了）也只再跟几次，不会来回抖。
    @State private var adjustments = 0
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
            .environment(\.pmSheetContentOverflowed, fillsHeight || fittedHeight != nil)
            .presentationDetents(
                fillsHeight ? [.large] : fittedHeight.map { [.height($0), .large] } ?? [.medium, .large],
                selection: $selection
            )
    }

    private func fit() {
        // 内容还没量出来（第一帧是 0）、面板还没进窗口时不动；进了窗口探针会再叫一次。
        guard visibleHeight > 0, requiredHeight > 1, adjustments < 4,
              let limit = localWindow.fullSheetHeight else { return }
        let overflow = requiredHeight - visibleHeight
        if fillsHeight {
            // 内容变矮，或转屏后装得下了，才离开全屏档。
            guard requiredHeight < limit - 1 else { return }
            adjustments += 1
            settle(at: max((requiredHeight - bottomSafeArea).rounded(.up), 1), limit: limit)
        } else if let fittedHeight {
            // 已经改停过、此刻也停在这一档：还差就补，多出来的空白也收回。
            guard selection == .height(fittedHeight), abs(overflow) > 1 else { return }
            adjustments += 1
            settle(at: max(fittedHeight + overflow.rounded(.up), 1), limit: limit)
        } else {
            // 还停在半屏：只有真的装不下才改停。
            guard selection == .medium, overflow > 1 else { return }
            adjustments += 1
            settle(at: max((requiredHeight - bottomSafeArea).rounded(.up), 1), limit: limit)
        }
    }

    private func settle(at height: CGFloat, limit: CGFloat) {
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

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // 可能落在 SwiftUI 的更新过程里，推到下一拍再改状态。
            Task { @MainActor [weak self] in self?.onAttach?() }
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
