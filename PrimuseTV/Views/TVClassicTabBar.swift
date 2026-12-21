#if os(tvOS)
import SwiftUI
import UIKit
import PrimuseKit

private struct TVTabSelectionIntent: Equatable {
    let selection: TVRoot.Tab?
    let revision: Int
}

struct TVTabBar: View {
    /// 顶栏的高度。顶栏叠在页面上面,一般的页按它让出顶部(`TVTabContent`)。
    static let height: CGFloat = 110

    @AppStorage(AppIconService.storageKey) private var iconID = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: TVRoot.Tab
    /// 当前该出现的页(电台 / 有声按有无内容增减),顺序即显示顺序。
    var tabs: [TVRoot.Tab] = [.home, .library, .playlists, .sources, .search]
    var onSelect: (TVRoot.Tab) -> Void
    var onContentDown: (TVRoot.Tab) -> Void
    var focusRequest: Int
    var allowsFocusDrivenSelection = true
    var onFocusChanged: (Bool) -> Void
    var onSettings: () -> Void
    /// 页签末尾放「正在播放」(正在放东西时才出现):按下把播放页盖在当前页上,焦点落上去不换页。
    var showsMiniPlayer = false
    var onOpenPlayer: () -> Void = {}
    @FocusState private var focusedTarget: TVTabBarFocusTarget?
    @State private var pendingProgrammaticFocusTarget: TVTabBarFocusTarget?
    @State private var selectionIntentRevision = 0
    @State private var suppressedSelectionSnapshot: (active: TVRoot.Tab, focused: TVTabBarFocusTarget?)?

    /// 标志和应用名;放不下时只留标志。
    private var brandMark: some View {
        let mark = Image((AppIconService.shared.availableOptions.first { $0.id == iconID }?.alternateName ?? "AppIcon") + "Mark")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                brandImage(mark)
                Text(verbatim: PMString("ext.tv.appName"))
                    .tvFont(.eyebrow)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(TVColor.text)
            }
            brandImage(mark)
        }
    }

    private func brandImage(_ image: Image) -> some View {
        image
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: 50, height: 50)
            .accessibilityHidden(true)
    }

    private var pendingSelection: TVRoot.Tab? {
        TVTabFocusSelectionPolicy.selection(
            focused: focusedTarget?.tab, active: active, allowsFocusDrivenSelection: allowsFocusDrivenSelection
        )
    }

    private var debugFocusTab: TVRoot.Tab? {
        #if DEBUG
        // rawValue 与原来的截图参数一一对应:home / library / radio / spokenWord / ...
        ProcessInfo.processInfo.environment["TV_FOCUS_TAB"].flatMap(TVRoot.Tab.init(rawValue:))
        #else
        return nil
        #endif
    }

    var body: some View {
        // 宽度先给页签和末尾的「正在播放」(实在放不下才缩),标志其次(放不下只留图标),空白最后。
        HStack(spacing: 40) {
            brandMark
                .layoutPriority(1)

            HStack(spacing: 8) {
                ForEach(tabs, id: \.self) { item in
                    TVTabItem(
                        label: item.tvTitle,
                        isActive: item == active,
                        isFocused: focusedTarget == .tab(item)
                    ) {
                        selectionIntentRevision &+= 1
                        onSelect(item)
                    }
                    .accessibilityIdentifier("tv.tab.\(item.rawValue)")
                    .focused($focusedTarget, equals: .tab(item))
                    .anchorPreference(key: TVTabBoundsPreferenceKey.self, value: .bounds) {
                        [.tab(item): $0]
                    }
                    .onMoveCommand { direction in
                        if direction == .down {
                            selectionIntentRevision &+= 1
                            onContentDown(item)
                        }
                    }
                }
                // 和页签同一种字、同一块滑动高亮,但不是页签:焦点落上去不换页。
                if showsMiniPlayer {
                    TVMiniPlayerSlot(
                        isFocused: focusedTarget == .miniPlayer,
                        focus: $focusedTarget,
                        onContentDown: {
                            selectionIntentRevision &+= 1
                            onContentDown(active)
                        },
                        action: onOpenPlayer
                    )
                    .anchorPreference(key: TVTabBoundsPreferenceKey.self, value: .bounds) {
                        [.miniPlayer: $0]
                    }
                }
            }
            .backgroundPreferenceValue(TVTabBoundsPreferenceKey.self) { anchors in
                GeometryReader { proxy in
                    TVTabFocusHighlight(
                        focusFrame: focusedTarget.flatMap { anchors[$0] }.map { proxy[$0] },
                        reduceMotion: reduceMotion
                    )
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .focusSection()
            .layoutPriority(2)

            Spacer(minLength: 0)

            // 设置入口(原账户头像改为设置按钮)
            TVSettingsButton(
                isFocused: focusedTarget == .settings,
                action: onSettings
            )
            .focused($focusedTarget, equals: .settings)
        }
        .onChange(of: focusedTarget) { previous, focused in
            selectionIntentRevision &+= 1
            pdiag("TV tab focus \(String(describing: previous))→\(String(describing: focused)) active=\(active.rawValue)")
            onFocusChanged(focused != nil)
            let bypassesEntryCorrection = focused != nil
                && focused == pendingProgrammaticFocusTarget
            pendingProgrammaticFocusTarget = nil
            if allowsFocusDrivenSelection, !bypassesEntryCorrection,
               let corrected = TVTabBarEntryFocusPolicy.correctedTarget(
                previous: previous,
                focused: focused,
                active: active
            ) {
                focusedTarget = corrected
                return
            }
        }
        .task(id: TVTabSelectionIntent(selection: pendingSelection, revision: selectionIntentRevision)) {
            let revision = selectionIntentRevision
            guard let selection = await TVTabFocusSelectionPolicy.settledSelection(pendingSelection),
                  revision == selectionIntentRevision,
                  focusedTarget?.tab == selection else { return }
            onSelect(selection)
        }
        .onChange(of: allowsFocusDrivenSelection) { _, allowsSelection in
            selectionIntentRevision &+= 1
            if !allowsSelection {
                suppressedSelectionSnapshot = (active, focusedTarget)
                return
            }
            let snapshot = suppressedSelectionSnapshot
            suppressedSelectionSnapshot = nil
            if let restored = TVTabFocusSelectionPolicy.restoredFocusAfterSuppression(
                active: active, focused: focusedTarget,
                suppressedActive: snapshot?.active, suppressedFocused: snapshot?.focused
            ) {
                focusedTarget = restored
            }
        }
        .task(id: focusRequest) {
            guard focusRequest > 0 else { return }
            selectionIntentRevision &+= 1
            let target = TVTabBarFocusTarget.tab(active)
            pendingProgrammaticFocusTarget = target
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedTarget = target
            for _ in 0..<8 where !Task.isCancelled && focusedTarget != target {
                try? await Task.sleep(for: .milliseconds(35))
                guard !Task.isCancelled,
                      pendingProgrammaticFocusTarget == target || focusedTarget == nil else { break }
                pendingProgrammaticFocusTarget = target
                focusedTarget = target
            }
        }
        .onAppear {
            #if DEBUG
            if let debugFocusTab {
                let target = TVTabBarFocusTarget.tab(debugFocusTab)
                pendingProgrammaticFocusTarget = target
                focusedTarget = target
            }
            #endif
        }
        .padding(.horizontal, TVSpace.pageH)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        // 和全宽首页、曲库共用一份横向边距，保留系统的上方安全区。
        .ignoresSafeArea(.container, edges: .horizontal)
        .background(TVTabBarBackdrop(style: TVHomeTopChromePolicy.hasStage(active)
            ? .home(stageAtTop: TVHomeTopChrome.shared.stageAtTop(active)) : .solid))
        .focusSection()
    }
}

/// 顶栏的底。平时是实底加一道往下淡开的渐变。首页新风格的主舞台停在最上面时只留从屏幕上沿往下淡开的一层浅压暗；
/// 滚离主舞台后顶栏那段不透（滚上来的标题不从页签底下透出来），再往下淡出一段：背景一直钉在屏幕上，
/// 实底收在顶栏底边会切出一道分界。
/// 左右也铺满：首页新风格滚动不裁边，滚上来的卡片会从左右安全区里露出来。
private struct TVTabBarBackdrop: View {
    enum Style: Equatable {
        case solid
        /// 首页：nil 是没有主舞台（经典首页、曲库还没好），照实底。
        case home(stageAtTop: Bool?)
    }

    let style: Style
    /// 渐变在顶栏文字下方收尾，避免浅色封面把末尾的播放入口和齿轮淹没。
    private static let scrolledTail: CGFloat = 80

    var body: some View {
        let blended = style == .home(stageAtTop: true)
        let scrolled = style == .home(stageAtTop: false)
        let solid = !blended && !scrolled
        ZStack {
            TVColor.bg
                .ignoresSafeArea(edges: [.top, .horizontal])
                .opacity(solid ? 1 : 0)
            LinearGradient(colors: [TVColor.chrome, TVColor.chrome.opacity(0.45), .clear],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .horizontal)
                .opacity(solid ? 1 : 0)
            LinearGradient(stops: [.init(color: TVColor.bg.opacity(0.72), location: 0),
                                   .init(color: TVColor.bg.opacity(0.68), location: 0.50),
                                   .init(color: TVColor.bg.opacity(0.54), location: 0.60),
                                   .init(color: TVColor.bg.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .padding(.bottom, -Self.scrolledTail)
                .ignoresSafeArea(edges: [.top, .horizontal])
                .opacity(solid ? 0 : 1)
            LinearGradient(stops: [.init(color: TVColor.bg, location: 0),
                                   .init(color: TVColor.bg, location: 0.66),
                                   .init(color: TVColor.bg.opacity(0.55), location: 0.82),
                                   .init(color: TVColor.bg.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .padding(.bottom, -Self.scrolledTail)
                .ignoresSafeArea(edges: [.top, .horizontal])
                .opacity(scrolled ? 1 : 0)
        }
        .animation(scrolled ? .easeOut(duration: 0.08) : .easeInOut(duration: 0.25), value: style)
        .allowsHitTesting(false)
    }
}

// MARK: - 首页铺到顶上

/// 首页两种新风格（听歌榜优先、智能推荐优先）的主舞台停在最上面时，光晕和海报一直铺到屏幕上沿（同 Viozi 首页），
/// 经典顶栏不垫底色（`TVTabBarBackdrop`）；往下滚离开主舞台后顶栏换成深压暗，卡片不和页签叠在一起，
/// 侧栏模式下则在屏幕上沿压暗一道（`TVHomeTopScrim`）。
@MainActor @Observable
final class TVHomeTopChrome {
    /// nil：首页现在没有主舞台（经典首页、曲库还没好、首页不在）；true：主舞台停在最上面；false：往下滚走了。
    var stageAtTop: Bool? = nil
    /// 歌单页的主舞台，取值同上。两页各报各的：换页时退场那页的 onDisappear 晚到，不会把刚进来那页的值冲掉。
    var playlistsStageAtTop: Bool? = nil
}

extension TVHomeTopChrome {
    static let shared = TVHomeTopChrome()

    func stageAtTop(_ tab: TVRoot.Tab) -> Bool? {
        tab == .playlists ? playlistsStageAtTop : stageAtTop
    }

    func setStageAtTop(_ value: Bool?, for tab: TVRoot.Tab) {
        if tab == .playlists { playlistsStageAtTop = value } else { stageAtTop = value }
    }
}

enum TVHomeTopChromePolicy {
    /// 主舞台往上滚过这么多就算离开：再往上，舞台上的眉标和标题就钻到页签底下了。
    static let scrolledAwayThreshold: CGFloat = 24

    /// 这一页的背景和主舞台铺到顶栏、侧栏标签底下（首页的两种新风格、歌单页）。
    static func bleedsUnderTopChrome(_ item: TVRoot.Tab, style: TVHomeStyle) -> Bool {
        item == .playlists || (item == .home && style != .classic)
    }

    /// 顶栏的底跟着这一页的主舞台变（首页没有主舞台时报 nil，照实底）。
    static func hasStage(_ item: TVRoot.Tab) -> Bool {
        item == .home || item == .playlists
    }

    /// `stageMinY` 是主舞台在纵向滚动里的上沿，没滚动时是 0。
    static func isAtTop(stageMinY: CGFloat) -> Bool {
        stageMinY > -scrolledAwayThreshold
    }
}

/// 一级页给经典顶栏让出顶部。首页的两种新风格让的是安全区：内容照旧排在顶栏下面，
/// 背景和主舞台能往上铺到顶栏底下；别的页照旧留内边距，页面里忽略安全区的写法不受影响。
struct TVTabBarClearance: ViewModifier {
    let item: TVRoot.Tab
    @AppStorage(TVHomeStyle.storageKey) private var homeStyleRaw: String?

    func body(content: Content) -> some View {
        let bleeds = TVHomeTopChromePolicy.bleedsUnderTopChrome(item, style: .resolved(homeStyleRaw))
        content
            .padding(.top, bleeds ? 0 : TVTabBar.height)
            .safeAreaPadding(.top, bleeds ? TVTabBar.height : 0)
    }
}

/// 挂在首页（或歌单页）的主舞台上：报告它是不是还停在最上面（`TVHomeTopChrome`）。
struct TVHomeStageTopTracking: ViewModifier {
    var tab: TVRoot.Tab = .home
    @State private var atTop = true

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { proxy in
                TVHomeTopChromePolicy.isAtTop(stageMinY: proxy.frame(in: .scrollView).minY)
            } action: { atTop = $0 }
            .onChange(of: atTop) { _, top in TVHomeTopChrome.shared.setStageAtTop(top, for: tab) }
            // 侧栏换页不拆首页，回来时只有 onAppear：在这里重新报一次。
            .onAppear { TVHomeTopChrome.shared.setStageAtTop(atTop, for: tab) }
            .onDisappear { TVHomeTopChrome.shared.setStageAtTop(nil, for: tab) }
    }
}

/// 侧栏模式下首页往下滚离开主舞台时，屏幕上沿压暗一道（同 Viozi 首页）：卡片滚到侧栏标签底下时不和它叠在一起。
/// 挂在首页纵向滚动的顶边上，`safeAreaTop` 是滚动区上沿到屏幕上沿的距离。经典顶栏下不画：那里由顶栏自己垫回底色。
struct TVHomeTopScrim: View {
    let safeAreaTop: CGFloat
    var tab: TVRoot.Tab = .home
    @Environment(\.tvUsesSystemSidebar) private var usesSystemSidebar

    var body: some View {
        if usesSystemSidebar { scrim }
    }

    private var scrim: some View {
        LinearGradient(stops: [
            .init(color: TVColor.bg.opacity(0.82), location: 0),
            .init(color: TVColor.bg.opacity(0.5), location: 0.55),
            .init(color: .clear, location: 1),
        ], startPoint: .top, endPoint: .bottom)
        .frame(height: safeAreaTop + 50)
        .offset(y: -safeAreaTop)
        .ignoresSafeArea(edges: .horizontal)
        .opacity(TVHomeTopChrome.shared.stageAtTop(tab) == false ? 1 : 0)
        .animation(.easeInOut(duration: 0.3), value: TVHomeTopChrome.shared.stageAtTop(tab))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct TVTabBoundsPreferenceKey: PreferenceKey {
    static var defaultValue: [TVTabBarFocusTarget: Anchor<CGRect>] { [:] }

    static func reduce(
        value: inout [TVTabBarFocusTarget: Anchor<CGRect>],
        nextValue: () -> [TVTabBarFocusTarget: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct TVTabFocusHighlight: UIViewRepresentable {
    var focusFrame: CGRect?
    var reduceMotion: Bool

    func makeUIView(context: Context) -> TVTabFocusHighlightView {
        TVTabFocusHighlightView()
    }

    func updateUIView(_ view: TVTabFocusHighlightView, context: Context) {
        view.highlight.backgroundColor = TVColor.uiColor(TVColor.text)
        view.highlight.layer.shadowColor = TVColor.uiColor(TVColor.focusShadow).resolvedColor(with: view.traitCollection).cgColor
        view.move(to: focusFrame, reduceMotion: reduceMotion)
    }
}

/// 单一高亮由合成动画移动；切页期间 SwiftUI 重建内容时，不逐帧重算其位置。
final class TVTabFocusHighlightView: UIView {
    let highlight = UIView()
    private var targetFrame: CGRect?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        highlight.isHidden = true
        highlight.layer.cornerRadius = 16
        highlight.layer.cornerCurve = .continuous
        highlight.layer.shadowOpacity = 0.45
        highlight.layer.shadowRadius = 10
        highlight.layer.shadowOffset = CGSize(width: 0, height: 4)
        addSubview(highlight)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func move(to frame: CGRect?, reduceMotion: Bool) {
        guard let frame else {
            targetFrame = nil
            highlight.layer.removeAllAnimations()
            highlight.isHidden = true
            return
        }
        let animates = targetFrame != nil && !reduceMotion && window != nil
        let changed = targetFrame != frame
        targetFrame = frame
        highlight.isHidden = false
        if !animates {
            highlight.layer.removeAllAnimations()
            UIView.performWithoutAnimation { highlight.frame = frame }
        } else if changed {
            UIView.animate(
                withDuration: TVTabFocusSelectionPolicy.highlightDuration,
                delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]
            ) {
                self.highlight.frame = frame
            }
        }
    }
}

private struct TVSettingsButton: View {
    let isFocused: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape.fill").font(.system(size: 24, weight: .semibold))
                .foregroundStyle(isFocused ? TVColor.onBrand : TVColor.text)
                .frame(width: 56, height: 56)
                .background(isFocused ? AnyShapeStyle(TVColor.brand) : AnyShapeStyle(TVColor.surfaceStrong), in: Circle())
                .tvFocusRing(isFocused, radius: 28, scale: 1.08, lift: 0)
        }
        .buttonStyle(TVBareButtonStyle())
        .focusEffectDisabled()
        .accessibilityLabel(Text("settings_title"))
    }
}

private struct TVTabItem: View {
    let label: String
    let isActive: Bool
    let isFocused: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .tvFont(.rowTitle, weight: .semibold)
                .lineLimit(1).minimumScaleFactor(0.85)
                .foregroundStyle(isFocused ? TVColor.bg : (isActive ? TVColor.text : TVColor.textMuted))
                .padding(.horizontal, 24).padding(.vertical, 10)
        }
        .buttonStyle(TVBareButtonStyle())
        .focusEffectDisabled()
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
    }
}
#endif
