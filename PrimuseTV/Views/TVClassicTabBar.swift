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
    /// 设置齿轮左边放迷你播放器(正在放东西时才出现)。
    var showsMiniPlayer = false
    var onOpenPlayer: () -> Void = {}
    @FocusState private var focusedTarget: TVTabBarFocusTarget?
    @State private var pendingProgrammaticFocusTarget: TVTabBarFocusTarget?
    @State private var selectionIntentRevision = 0
    @State private var suppressedSelectionSnapshot: (active: TVRoot.Tab, focused: TVTabBarFocusTarget?)?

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
        HStack(spacing: 40) {
            HStack(spacing: 14) {
                Image((AppIconService.shared.availableOptions.first { $0.id == iconID }?.alternateName ?? "AppIcon") + "Mark")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 50, height: 50)
                    .accessibilityHidden(true)
                Text(verbatim: PMString("ext.tv.appName"))
                    .tvFont(.eyebrow)
                    .lineLimit(1)
                    .foregroundStyle(TVColor.text)
            }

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
                        [item: $0]
                    }
                    .onMoveCommand { direction in
                        if direction == .down {
                            selectionIntentRevision &+= 1
                            onContentDown(item)
                        }
                    }
                }
            }
            .backgroundPreferenceValue(TVTabBoundsPreferenceKey.self) { anchors in
                GeometryReader { proxy in
                    TVTabFocusHighlight(
                        focusFrame: focusedTarget?.tab.flatMap { anchors[$0] }.map { proxy[$0] },
                        reduceMotion: reduceMotion
                    )
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .focusSection()

            Spacer(minLength: 0)

            HStack(spacing: 0) {
                // 页签往右依次是迷你播放器、齿轮;两者都不是页签,焦点落上去不换页。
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
                }
                // 设置入口(原账户头像改为设置按钮)
                TVSettingsButton(
                    isFocused: focusedTarget == .settings,
                    action: onSettings
                )
                .focused($focusedTarget, equals: .settings)
            }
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
        .onChange(of: focusRequest) {
            selectionIntentRevision &+= 1
            focusedTarget = .tab(active)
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
    static var defaultValue: [TVRoot.Tab: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [TVRoot.Tab: Anchor<CGRect>], nextValue: () -> [TVRoot.Tab: Anchor<CGRect>]) {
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
