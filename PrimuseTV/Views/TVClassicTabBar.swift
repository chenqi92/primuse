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
        .background(
            LinearGradient(colors: [TVColor.chrome, TVColor.chrome.opacity(0.45), .clear],
                           startPoint: .top, endPoint: .bottom)
        )
        .background(TVColor.bg.ignoresSafeArea(edges: .top))
        .focusSection()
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
