#if os(tvOS)
import PrimuseKit
import SwiftUI
import UIKit

// MARK: - 这次启动怎么定导航样式

/// 这次启动由谁来定导航样式(`TVNavigationStyle`)。
enum TVNavigationLaunch {
    /// App 启动:按存盘值和 `TVNavigationStylePolicy` 决定,升级上来的用户问一次。
    /// `isFreshInstall`:这台电视上第一次跑 Primuse,即 `ListeningDiscoveryDefaults.initializeIfNeeded`
    /// 这一次播了种(它只看我们自己的偏好键在不在,系统写的不算)。
    case launch(isFreshInstall: Bool)
    /// 测试、预览:固定用这一套,不看存盘、不问。
    case fixed(TVNavigationStyle)
}

extension TVNavigationLaunch {
    /// 系统够不够新、能不能用系统侧栏:tvOS 26 起。更早的系统上侧栏进了内容就展不开。
    static var systemSupportsSidebar: Bool {
        if #available(tvOS 26.0, *) { return true }
        return false
    }

    /// 这次启动的决定;固定样式时是 nil。跑单元测试时宿主 App 也不做决定、不弹提示:
    /// 它弹的提示会在测试窗口之上多压一层播放页宿主,测试里开播就会盖到别处去。
    func decision(defaults: UserDefaults) -> TVNavigationStylePolicy.Decision? {
        guard case let .launch(isFreshInstall) = self,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return nil }
        #if DEBUG
        if Self.debugForcesPrompt {
            return TVNavigationStylePolicy.Decision(style: .classic, storesStyle: nil, marksPrompted: false, shouldPrompt: true)
        }
        #endif
        return TVNavigationStylePolicy.decide(
            storedRawValue: defaults.string(forKey: TVNavigationStyle.storageKey),
            hasBeenPrompted: defaults.bool(forKey: TVNavigationStyle.promptedKey),
            supportsSidebar: Self.systemSupportsSidebar,
            isExistingUser: !isFreshInstall
        )
    }

    /// 此刻该画哪一套:固定的照固定的;否则按存盘值,没存过时按这次启动的决定。
    func resolvedStyle(stored: String?, decision: TVNavigationStylePolicy.Decision?) -> TVNavigationStyle {
        switch self {
        case let .fixed(style):
            return style
        case .launch:
            #if DEBUG
            if let forced = Self.debugStyleOverride {
                return TVNavigationStyle.resolved(forced.rawValue, supportsSidebar: Self.systemSupportsSidebar)
            }
            #endif
            return TVNavigationStyle.resolved(stored ?? decision?.style.rawValue, supportsSidebar: Self.systemSupportsSidebar)
        }
    }

    #if DEBUG
    /// 截图用:`TV_NAV_STYLE=sidebar|classic` 强制一套(不写存盘)。
    static var debugStyleOverride: TVNavigationStyle? {
        ProcessInfo.processInfo.environment["TV_NAV_STYLE"].flatMap(TVNavigationStyle.init(rawValue:))
    }

    /// 截图用:`TV_NAV_PROMPT=1` 启动后照样弹换样式提示。
    static var debugForcesPrompt: Bool {
        ProcessInfo.processInfo.environment["TV_NAV_PROMPT"] == "1"
    }
    #endif
}

/// 换样式提示一次启动最多弹一次;弹之前看一眼窗口上有没有别的东西盖着。
@MainActor
enum TVNavigationStylePromptGate {
    private(set) static var didPrompt = false

    static func markPrompted() { didPrompt = true }

    /// 两个首次选择器共享一次启动的展示机会。等待期间有可能已在设置选过,弹出前再读一次。
    static func presentWhenReady(
        defaults: UserDefaults, navigation: Bool?,
        ready: () -> Bool, present: (TVLaunchStylePrompt) -> Void
    ) async {
        func pending() -> TVLaunchStylePrompt? {
            #if DEBUG
            if navigation != nil, TVNavigationLaunch.debugForcesPrompt { return .navigation }
            if TVDebugLaunch.screen != nil || TVNavigationLaunch.debugStyleOverride != nil { return nil }
            #endif
            return TVLaunchStylePrompt.pending(defaults: defaults, navigation: navigation)
        }
        guard !didPrompt, let initial = pending() else { return }
        do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
        for _ in 0..<60 {
            guard !Task.isCancelled, !didPrompt, pending() == initial else { return }
            if ready() {
                markPrompted()
                present(initial)
                return
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    /// 窗口上此刻有弹出的控制器(SwiftUI 之外弹的也算,例如传输层的证书确认)。
    static var windowHasPresentation: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { $0.keyWindow?.rootViewController?.presentedViewController != nil }
    }
}

// MARK: - 提示

/// 升级上来的用户:要不要换成新版菜单(系统侧栏)。
///
/// 电视的弹层约定:封面色氛围背景 + 半透明底 + 居中的 `tvPanel` 卡片。两张可聚焦的选项卡各带一张示意图,
/// 默认焦点在新版;按 Menu 等于保持经典。选了以后由根视图写存盘、记成问过。
struct TVNavigationStylePrompt: View {
    var onChoose: (TVNavigationStyle) -> Void
    @Namespace private var scope

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.4)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 18) {
                Text(PMString("ext.tv.navStyle.prompt.title"))
                    .tvFont(.pageTitle)
                    .foregroundStyle(TVColor.text)
                Text(PMString("ext.tv.navStyle.prompt.message", Self.settingsPath))
                    .tvFont(.body)
                    .foregroundStyle(TVColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1000, alignment: .leading)
                HStack(alignment: .top, spacing: 48) {
                    option(.sidebar)
                        .prefersDefaultFocus(true, in: scope)
                    option(.classic)
                }
                .padding(.top, 18)
                .focusSection()
            }
            .padding(.horizontal, 56)
            .padding(.vertical, 48)
            .tvPanel(radius: 28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .focusScope(scope)
        }
        .onExitCommand { onChoose(.classic) }
        .accessibilityIdentifier("tv.navigationStylePrompt")
    }

    /// 「设置 › 通用 › 导航样式」:分类名与行名用设置页(D 包)自己的键,改名时跟着走。
    private static var settingsPath: String {
        [
            PMString("ext.tv.settings.eyebrow"),
            PMString("ext.tv.settings.general"),
            PMString("ext.tv.settings.navigationStyle"),
        ].joined(separator: " › ")
    }

    private func option(_ style: TVNavigationStyle) -> some View {
        let title = PMString(style == .sidebar
            ? "ext.tv.settings.navigationStyle.sidebar"
            : "ext.tv.settings.navigationStyle.classic")
        let detail = PMString(style == .sidebar
            ? "ext.tv.navStyle.prompt.sidebarDetail"
            : "ext.tv.navStyle.prompt.classicDetail")
        return TVFocusButton(radius: 22, scale: 1.05, lift: 4, action: { onChoose(style) }) { focused in
            VStack(alignment: .leading, spacing: 14) {
                TVNavigationStyleDiagram(style: style, highlighted: focused)
                    .frame(width: 420, height: 236)
                Text(title)
                    .tvFont(.cardTitle)
                    .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                Text(detail)
                    .tvFont(.caption)
                    .foregroundStyle(focused ? TVColor.onFocusFill.opacity(0.75) : TVColor.textMuted)
                    .lineLimit(2)
                    .frame(width: 420, alignment: .leading)
            }
            .padding(22)
            .background(
                focused ? AnyShapeStyle(TVColor.focusFill) : AnyShapeStyle(TVColor.surface),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint(Text(verbatim: detail))
        .accessibilityIdentifier("tv.navigationStylePrompt." + style.rawValue)
    }
}

/// 示意图:一块 16:9 的屏幕。侧栏样式左边一列圆角栏、里面几条胶囊(其中一条亮着),右边两排海报;
/// 顶栏样式上面一排胶囊、右上角一枚迷你播放器和一个齿轮,下面两排海报。只用形状画,不用图片。
private struct TVNavigationStyleDiagram: View {
    let style: TVNavigationStyle
    let highlighted: Bool

    var body: some View {
        let ink = highlighted ? TVColor.onFocusFill : TVColor.text
        GeometryReader { proxy in
            let size = proxy.size
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(TVColor.bgDeep)
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ink.opacity(0.25), lineWidth: 2)
                if style == .sidebar {
                    sidebarLayout(size: size, ink: ink)
                } else {
                    topBarLayout(size: size, ink: ink)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func sidebarLayout(size: CGSize, ink: Color) -> some View {
        let inset: CGFloat = 12
        let railWidth = size.width * 0.26
        let contentX = inset * 2 + railWidth
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(ink.opacity(0.14))
                .frame(width: railWidth, height: size.height - inset * 2)
                .offset(x: inset, y: inset)
            VStack(alignment: .leading, spacing: 9) {
                ForEach(0..<5, id: \.self) { index in
                    Capsule()
                        .fill(index == 1 ? TVColor.brand : ink.opacity(0.35))
                        .frame(width: railWidth - 24 - CGFloat(index % 2) * 18, height: 10)
                }
            }
            .offset(x: inset + 12, y: inset + 16)
            posterRows(origin: CGPoint(x: contentX, y: inset + 8),
                       width: size.width - contentX - inset, height: size.height - inset * 2 - 8, ink: ink)
        }
    }

    private func topBarLayout(size: CGSize, ink: Color) -> some View {
        let inset: CGFloat = 12
        return ZStack(alignment: .topLeading) {
            HStack(spacing: 8) {
                ForEach(0..<4, id: \.self) { index in
                    Capsule()
                        .fill(index == 0 ? TVColor.brand : ink.opacity(0.35))
                        .frame(width: 44, height: 10)
                }
                Spacer(minLength: 0)
                Capsule()
                    .fill(ink.opacity(0.5))
                    .frame(width: 58, height: 16)
                Circle()
                    .fill(ink.opacity(0.35))
                    .frame(width: 16, height: 16)
            }
            .frame(width: size.width - inset * 2)
            .offset(x: inset, y: inset + 4)
            posterRows(origin: CGPoint(x: inset, y: inset + 36),
                       width: size.width - inset * 2, height: size.height - inset * 2 - 36, ink: ink)
        }
    }

    private func posterRows(origin: CGPoint, width: CGFloat, height: CGFloat, ink: Color) -> some View {
        let columns = 4
        let gap: CGFloat = 8
        let cell = (width - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let rowHeight = min(cell, (height - gap) / 2)
        return VStack(alignment: .leading, spacing: gap) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: gap) {
                    ForEach(0..<columns, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(ink.opacity(0.22))
                            .frame(width: cell, height: rowHeight)
                    }
                }
            }
        }
        .offset(x: origin.x, y: origin.y)
    }
}
#endif
