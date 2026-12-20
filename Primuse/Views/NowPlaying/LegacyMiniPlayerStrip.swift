#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// iOS 18 标签栏上方那条全宽迷你条的外壳。磨砂底和条上的内容各是一个 `UIView`：播放页展开、收起时
/// `PlayerOverlayMorphStageView` 把两层都借过去，底垫在卡片下面、内容骑在卡片顶边，条和播放页就是同一块；
/// 停下再还回来。从头到尾只有这一份，没有第二份来接替，看不出换层。
///
/// 内容由 `UIHostingConfiguration` 承载，不带视图控制器。根控制器下面多一个子控制器，系统就会去问它状态栏
/// 听谁的，播放页和下层导航栏都管不着了（见 `PlayerStatusBarOwnershipPolicy`）。
struct LegacyMiniPlayerStrip<Content: View>: UIViewRepresentable {
    let content: Content
    /// 条上的内容自成一棵视图树，外面的环境整份带进去；深浅外观、字号变了都会再来更新一次。
    @Environment(\.self) private var environment

    func makeUIView(context: Context) -> LegacyStripSurface {
        let tint = LegacyStripTint()
        return LegacyStripSurface(content: configuration(tint: tint).makeContentView(), tint: tint)
    }

    func updateUIView(_ surface: LegacyStripSurface, context: Context) {
        surface.content.configuration = configuration(tint: surface.tint)
    }

    static func dismantleUIView(_ surface: LegacyStripSurface, coordinator: ()) {
        surface.borrower?.returnStrip()
    }

    private func configuration(tint: LegacyStripTint) -> some UIContentConfiguration {
        UIHostingConfiguration {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 跟着卡片走的时候会经过屏幕上下的安全区，内容不跟着让。
                .ignoresSafeArea()
                .modifier(LegacyStripTintModifier(tint: tint))
                .environment(\.self, environment)
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
    }
}

/// 条上的主题色。根上换主题色（切歌取封面的颜色）时 SwiftUI 只改外壳视图的 `tintColor`，不会再更新一次，
/// 由外壳把新颜色转进来。
@MainActor
@Observable
final class LegacyStripTint {
    var color = Color.accentColor
}

private struct LegacyStripTintModifier: ViewModifier {
    let tint: LegacyStripTint

    func body(content: Content) -> some View {
        content.tint(tint.color)
    }
}

final class LegacyStripSurface: UIView {
    private static let surfaces = NSHashTable<LegacyStripSurface>.weakObjects()

    /// 和 SwiftUI 的 `.ultraThinMaterial` 同一种材质，降低透明度时由系统换成实色。
    let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    let foreground = UIView()
    let content: any UIView & UIContentView
    let tint: LegacyStripTint
    private(set) weak var borrower: PlayerOverlayMorphStageView?

    /// 这个窗口里停在 `bar` 的那一条。
    static func resting(in window: UIWindow?, at bar: CGRect) -> LegacyStripSurface? {
        guard let window else { return nil }
        return surfaces.allObjects.first { surface in
            guard surface.window === window, surface.borrower == nil else { return false }
            let frame = surface.convert(surface.bounds, to: nil)
            return abs(frame.minY - bar.minY) < 2 && abs(frame.width - bar.width) < 2
        }
    }

    init(content: any UIView & UIContentView, tint: LegacyStripTint) {
        self.content = content
        self.tint = tint
        super.init(frame: .zero)
        backgroundColor = .clear
        // 弹出提示框时系统把 `tintColor` 调灰，条上的按钮不跟着灰。
        tintAdjustmentMode = .normal
        material.isUserInteractionEnabled = false
        material.clipsToBounds = true
        material.layer.cornerCurve = .continuous
        material.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        foreground.backgroundColor = .clear
        foreground.clipsToBounds = true
        foreground.addSubview(content)
        addSubview(material)
        addSubview(foreground)
        Self.surfaces.add(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard borrower == nil else { return }
        layoutRestingStrip()
    }

    private func layoutRestingStrip() {
        material.frame = bounds
        foreground.bounds = CGRect(origin: .zero, size: bounds.size)
        foreground.center = CGPoint(x: bounds.midX, y: bounds.midY)
        content.frame = foreground.bounds
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        // 和根上换主题色同样的快慢（`ThemeService`）。
        withAnimation(window == nil ? nil : .easeInOut(duration: 0.6)) { tint.color = Color(uiColor: tintColor) }
    }

    /// 借出去的时候原处是空的。点在原处的照样交给条上的内容：还差最后一点回弹时也点得动。
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard borrower != nil else { return super.hitTest(point, with: event) }
        return bounds.contains(point) ? foreground.hitTest(point, with: event) : nil
    }

    func lend(to stage: PlayerOverlayMorphStageView, around card: UIView) {
        borrower = stage
        // 播放页可以一直是深色的。借过去时深浅照原处的来，不跟着播放页变；本来就一样时不动，
        // 免得条上的内容为此重算一遍。
        let style = traitCollection.userInterfaceStyle
        if stage.traitCollection.userInterfaceStyle != style {
            for layer: UIView in [material, foreground] { layer.overrideUserInterfaceStyle = style }
        }
        stage.insertSubview(material, belowSubview: card)
        stage.insertSubview(foreground, aboveSubview: card)
    }

    /// 照卡片这一帧的样子摆：底和卡片同一个外框，内容贴着卡片顶边。`covered` 是正盖着缩略图的大封面落点
    /// （条里的坐标），飞着的时候条上那一列先裁掉，免得同时看见两张封面。
    func follow(_ sheet: PlayerOverlayMorphGeometry, covered: CGRect?) {
        let size = bounds.size
        // 卡片还不透明时底全被挡住，藏起来省一层实时模糊。
        let hidesMaterial = sheet.cardOpacity >= 0.999
        if material.isHidden != hidesMaterial { material.isHidden = hidesMaterial }
        if !hidesMaterial {
            material.frame = CGRect(x: 0, y: sheet.cardTop, width: size.width, height: sheet.clipHeight)
            material.layer.cornerRadius = sheet.cornerRadius
        }
        let hidesForeground = sheet.stripOpacity <= 0.001
        if foreground.isHidden != hidesForeground { foreground.isHidden = hidesForeground }
        guard !hidesForeground else { return }
        var shown = CGRect(origin: .zero, size: size)
        if let covered {
            if covered.midX < size.width / 2 {
                shown.origin.x = covered.maxX + 3
                shown.size.width = size.width - shown.minX
            } else {
                shown.size.width = covered.minX - 3
            }
        }
        foreground.bounds = shown
        foreground.center = CGPoint(x: shown.midX, y: sheet.cardTop + size.height / 2)
        foreground.alpha = CGFloat(sheet.stripOpacity)
    }

    func takeBack() {
        guard borrower != nil else { return }
        borrower = nil
        // 回到原来的深浅环境再解除覆盖，避免条里的按钮在同一帧切换两次外观。
        insertSubview(material, at: 0)
        addSubview(foreground)
        for layer: UIView in [material, foreground] {
            if layer.overrideUserInterfaceStyle != .unspecified { layer.overrideUserInterfaceStyle = .unspecified }
            layer.isHidden = false
            layer.alpha = 1
        }
        material.layer.cornerRadius = 0
        // 归位这一帧就要能点到整条，但不必在显示回调里同步排版托管的 SwiftUI 子树。
        layoutRestingStrip()
    }
}

extension PlayerOverlayMorphStageView {
    /// 卡片竖着动的时候带上停在 `bar` 的迷你条。铺满停稳、收完、横滑时都还回底栏。
    func carryStrip(_ geometry: PlayerOverlayMorphGeometry, restingAt bar: CGRect, around card: UIView,
                    isCoverInFlight: Bool, isIdle: Bool) {
        guard geometry.carriesStrip, !(isIdle && geometry.coversContainerOpaque) else {
            returnStrip()
            stripAttempted = false
            return
        }
        // 只在这一程的第一帧找一次，找不到（批量选择、CarPlay 编辑时迷你条藏着）就只有卡片自己淡出。
        if borrowedStrip == nil, !stripAttempted {
            stripAttempted = true
            borrowedStrip = LegacyStripSurface.resting(in: window, at: bar)
            borrowedStrip?.lend(to: self, around: card)
        }
        let hidesThumbnail = isCoverInFlight && geometry.artworkProgress > 0
        borrowedStrip?.follow(
            geometry, covered: hidesThumbnail ? miniArtworkFrame.offsetBy(dx: -bar.minX, dy: -bar.minY) : nil
        )
    }

    func returnStrip() {
        guard let strip = borrowedStrip else { return }
        borrowedStrip = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.takeBack()
        CATransaction.commit()
    }
}
#endif
