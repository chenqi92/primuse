#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 整个转轮共用一份空闲计时。各页的提示与操作键由所在页面带着走。
struct NowPlayingCarouselTopBarHost: ViewModifier {
    let state: NowPlayingCarouselState
    let lyricsPresentation: NowPlayingLyricsPresentation?
    let pageCount: Int
    let isActive: Bool
    let isSurfaceExposed: Bool
    let safeInsets: EdgeInsets

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    @State private var idleClock = NowPlayingCarouselTopBarIdleClock()
    @State private var hideSequenceTask: Task<Void, Never>?
    @State private var wakeGeneration: UInt = 0

    private struct CountdownKey: Equatable {
        let mayAutoHide: Bool
        let settledPage: NowPlayingCarouselPage
        let wakeGeneration: UInt
    }

    func body(content: Content) -> some View {
        let isLyricsOverlayVisible = lyricsPresentation?.isVisible ?? false
        let conditions = NowPlayingCarouselTopBarPolicy.Conditions(
            settledPage: state.settledPage,
            pageCount: pageCount,
            isActive: isActive,
            isSurfaceExposed: isSurfaceExposed,
            isLyricsOverlayVisible: isLyricsOverlayVisible,
            isDragging: state.isDragging,
            isSettling: state.isSettling,
            isControlEditing: state.isControlEditing,
            isVoiceOverRunning: voiceOverEnabled
        )
        let tracksActivity = NowPlayingCarouselTopBarPolicy.tracksActivity(conditions)
        let mayAutoHide = NowPlayingCarouselTopBarPolicy.mayAutoHide(conditions)

        content.overlay(alignment: .topLeading) {
            if tracksActivity, state.settledPage != .player, state.topBarStage.isFullyHidden {
                Color.clear
                    .frame(width: 56, height: NowPlayingCarouselDial.rowHeight + 12)
                    .contentShape(Rectangle())
                    .onTapGesture { wakeTopBar(animated: true) }
                    .padding(.top, max(safeInsets.top + NowPlayingCarouselDial.topInset - 6, 0))
                    .padding(.leading, max(safeInsets.leading + NowPlayingCarouselDial.edgeInset - 8, 0))
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: tracksActivity, initial: true) { _, tracks in
            configureTouchObserver(enabled: tracks)
            if !tracks {
                cancelHideSequence()
                state.topBarStage = .visible
            }
        }
        .onChange(of: state.isDragging) { _, dragging in
            if dragging { wakeTopBar(animated: true) }
        }
        .onChange(of: state.isSettling) { _, settling in
            if settling { wakeTopBar(animated: true) }
        }
        .onChange(of: state.settledPage) { _, _ in
            wakeTopBar(animated: true)
        }
        .onChange(of: isSurfaceExposed) { _, exposed in
            if exposed { wakeTopBar(animated: false) }
        }
        .onChange(of: voiceOverEnabled) { _, running in
            if running { wakeTopBar(animated: false) }
        }
        .onAppear {
            configureTouchObserver(enabled: tracksActivity)
            wakeTopBar(animated: false)
        }
        .onDisappear {
            cancelHideSequence()
            idleClock.setObservesTouches(false)
            idleClock.onTouchActivity = nil
        }
        .task(id: CountdownKey(
            mayAutoHide: mayAutoHide,
            settledPage: state.settledPage,
            wakeGeneration: wakeGeneration
        )) {
            guard mayAutoHide else { return }
            idleClock.noteActivity()
            while !Task.isCancelled {
                let isBusy = idleClock.isTouching || state.isControlEditing
                let remaining = NowPlayingCarouselTopBarPolicy.remainingDelay(
                    sinceLastActivity: idleClock.idleSeconds,
                    isInteracting: isBusy
                )
                guard remaining > 0 else { break }
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            guard !state.isDragging, !state.isSettling, !state.isControlEditing, !voiceOverEnabled else { return }
            beginAutoHide(for: state.settledPage)
        }
    }

    private func configureTouchObserver(enabled: Bool) {
        idleClock.onTouchActivity = {
            // 收球中途手指落下则立刻弹回可见；已彻底隐藏时不打扰正常滚动与播放操作。
            if NowPlayingCarouselTopBarPolicy.shouldAbortHideOnGeneralTouch(stage: state.topBarStage) {
                wakeTopBar(animated: true)
            } else if state.isControlEditing, state.topBarStage != .visible {
                wakeTopBar(animated: true)
            }
        }
        idleClock.setObservesTouches(enabled)
    }

    private func cancelHideSequence() {
        hideSequenceTask?.cancel()
        hideSequenceTask = nil
    }

    private func wakeTopBar(animated: Bool) {
        cancelHideSequence()
        idleClock.noteActivity()
        wakeGeneration &+= 1
        guard state.topBarStage != .visible else { return }
        if animated {
            let animation: Animation = reduceMotion
                ? .easeInOut(duration: 0.2)
                : .spring(response: 0.38, dampingFraction: 0.74)
            withAnimation(animation) {
                state.topBarStage = .visible
            }
        } else {
            state.topBarStage = .visible
        }
    }

    private func beginAutoHide(for page: NowPlayingCarouselPage) {
        cancelHideSequence()
        let presentation = NowPlayingCarouselTopBarPolicy.hiddenPresentation(for: page)
        guard presentation.isHidden else { return }

        if !NowPlayingCarouselTopBarPolicy.usesBallTuckAnimation(for: presentation, reduceMotion: reduceMotion) {
            let fadeDuration = reduceMotion ? 0.24 : 0.45
            withAnimation(.easeInOut(duration: fadeDuration)) {
                switch presentation {
                case .visible:
                    state.topBarStage = .visible
                case .fadedOnPlayer:
                    state.topBarStage = .fadedOnPlayer
                case .tuckedToEdge(let edge):
                    state.topBarStage = .tuckedOffEdge(edge: edge)
                }
            }
            return
        }

        guard case .tuckedToEdge(let edge) = presentation else { return }
        // 第一段：胶囊带弹性收拢为圆形玻璃球。
        withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) {
            state.topBarStage = .collapsedToBall(edge: edge)
        }
        // 第二段：短暂停顿后弹入侧边边缘并淡出。
        hideSequenceTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(NowPlayingCarouselTopBarPolicy.ballCollapseDuration))
            } catch {
                return
            }
            guard !Task.isCancelled, state.topBarStage == .collapsedToBall(edge: edge) else { return }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.80)) {
                state.topBarStage = .tuckedOffEdge(edge: edge)
            }
        }
    }
}

/// 一页一份固定排版。主播放页的两组图标各自从把手向外排，侧页的选中标题与右侧操作键同排。
/// 拖动只平移外层整页，标题不跟着手指逐帧重新测量或挤压图标。
struct NowPlayingCarouselDial: View {
    let page: NowPlayingCarouselPage
    let pages: [NowPlayingCarouselPage]
    let state: NowPlayingCarouselState
    let lyricsPresentation: NowPlayingLyricsPresentation?
    let appearance: NowPlayingAppearance
    let safeInsets: EdgeInsets
    let width: CGFloat
    var cards: [NowPlayingCarouselCard] = []
    @AppStorage(QueueStyleButton.key) private var rack = false
    @Environment(AudioPlayerService.self) private var player
    private var darkBackdrop: Bool {
        cards.contains(.karaoke) || (cards.contains(.queue) && rack && !player.queueEntries.isEmpty)
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let topInset: CGFloat = 4
    static let edgeInset: CGFloat = 16
    static let rowHeight: CGFloat = 34
    static let buttonSpacing: CGFloat = 8

    private var tint: Color { darkBackdrop ? .white : appearance.primary }

    var body: some View {
        let stage = state.settledPage == page ? state.topBarStage : .visible
        let lyricsVisible = lyricsPresentation?.isVisible ?? false
        let collapsed = !reduceMotion && stage != .visible && page != .player
        let hidden = stage.isFullyHidden || lyricsVisible
        let edge = Self.edgeInset + safeInsets.leading
        let shift: CGFloat = {
            guard !reduceMotion, case .tuckedOffEdge(let side) = stage else { return 0 }
            return NowPlayingCarouselTopBarPolicy.tuckOffsetX(
                edge: side, barLeadingInset: edge, ballDiameter: Self.rowHeight,
                isRightToLeft: layoutDirection == .rightToLeft
            )
        }()

        Group {
            if page == .player {
                playerHints
                    .padding(.top, safeInsets.top)
            } else {
                panelBar(collapsed: collapsed)
                    .scaleEffect(shift == 0 ? 1 : 0.45, anchor: .leading)
                    .offset(x: shift)
                    .padding(.leading, edge)
                    .padding(.top, safeInsets.top + Self.topInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .environment(\.colorScheme, darkBackdrop ? .dark : colorScheme)
        .opacity(hidden ? 0 : 1)
        .allowsHitTesting(!lyricsVisible && stage.allowsDirectBarHitTesting && !state.isDragging)
        .accessibilityHidden(hidden)
    }

    private var playerHints: some View {
        let index = pages.firstIndex(of: .player) ?? 0
        return HStack(spacing: 0) {
            hints(pages.prefix(index), alignment: .trailing)
            Color.clear.frame(width: 64, height: 18)
                .accessibilityElement()
                .accessibilityLabel(Text("player_carousel_player"))
                .accessibilityAddTraits(.isSelected)
            hints(pages.dropFirst(index + 1), alignment: .leading)
        }
        .frame(height: 17)
    }

    private func hints(_ items: ArraySlice<NowPlayingCarouselPage>, alignment: Alignment) -> some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                button(item) {
                    icon(item, size: 11)
                        .opacity(0.44)
                        .frame(width: 30, height: 24)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment)
    }

    private func panelBar(collapsed: Bool) -> some View {
        let available = width - safeInsets.leading - safeInsets.trailing
            - 2 * (Self.edgeInset + Self.rowHeight + Self.buttonSpacing)
        let iconWidth = NowPlayingCarouselTopBarPolicy.iconWidth(available: available, pageCount: pages.count)
        return HStack(spacing: collapsed ? 0 : NowPlayingCarouselTopBarPolicy.itemSpacing) {
            ForEach(pages, id: \.self) { item in
                let selected = item == page
                button(item) {
                    if selected, let panel = item.panel {
                        ViewThatFits(in: .horizontal) {
                            Text(panel.titleKey)
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .fixedSize()
                                .padding(.horizontal, 10)
                            icon(item, size: 15)
                        }
                        .frame(minWidth: 28, maxWidth: collapsed ? 28 : nil)
                        .frame(height: 28)
                        .background(Capsule().fill(tint.opacity(collapsed ? 0 : 0.16)))
                    } else {
                        icon(item, size: 13)
                            .opacity(collapsed ? 0 : 0.56)
                            .frame(width: collapsed ? 0 : iconWidth, height: 28)
                            .clipped()
                    }
                }
            }
        }
        .padding(.horizontal, collapsed ? 3 : NowPlayingCarouselTopBarPolicy.barPadding)
        .frame(height: Self.rowHeight)
        .background {
            Capsule().fill(.ultraThinMaterial)
                .overlay(Capsule().strokeBorder(tint.opacity(0.12), lineWidth: 0.5))
        }
        .frame(maxWidth: max(available, Self.rowHeight), alignment: .leading)
    }

    private func icon(_ item: NowPlayingCarouselPage, size: CGFloat) -> some View {
        Image(systemName: item.panel?.symbolName ?? "music.note")
            .font(.system(size: size, weight: .semibold))
    }

    private func button<Label: View>(_ item: NowPlayingCarouselPage, @ViewBuilder label: () -> Label) -> some View {
        Button {
            guard !state.isFinishingDrag() else { return }
            state.settle(on: item)
        } label: {
            label().foregroundStyle(tint).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(item.panel?.titleKey ?? "player_carousel_player"))
        .accessibilityAddTraits(item == page ? .isSelected : [])
    }
}

/// 转轮顶栏的空闲计时器与无侵入触摸观察。不可观察，触摸时不引起任何 SwiftUI 视图重绘。
@MainActor
private final class NowPlayingCarouselTopBarIdleClock {
    private(set) var lastActivityAt = ProcessInfo.processInfo.systemUptime
    private(set) var isTouching = false
    var onTouchActivity: (@MainActor () -> Void)?
    private var touchObservers: [NowPlayingCarouselTopBarTouchObserver] = []

    var idleSeconds: TimeInterval {
        ProcessInfo.processInfo.systemUptime - lastActivityAt
    }

    func noteActivity() {
        lastActivityAt = ProcessInfo.processInfo.systemUptime
    }

    private func setTouching(_ touching: Bool) {
        isTouching = touching
        noteActivity()
        if touching {
            onTouchActivity?()
        }
    }

    func setObservesTouches(_ observes: Bool) {
        if observes {
            guard touchObservers.isEmpty else { return }
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene,
                      windowScene.session.role == .windowApplication else { continue }
                for window in windowScene.windows {
                    let observer = NowPlayingCarouselTopBarTouchObserver(target: nil, action: nil)
                    observer.cancelsTouchesInView = false
                    observer.delaysTouchesBegan = false
                    observer.delaysTouchesEnded = false
                    observer.requiresExclusiveTouchType = false
                    observer.onTouchesChanged = { [weak self] touching in
                        self?.setTouching(touching)
                    }
                    window.addGestureRecognizer(observer)
                    touchObservers.append(observer)
                }
            }
        } else {
            for observer in touchObservers {
                observer.view?.removeGestureRecognizer(observer)
            }
            touchObservers = []
            isTouching = false
        }
    }
}

/// 只看不抢的触摸观察器：不拦、不延后任何触摸，也不与其它手势互斥。
private final class NowPlayingCarouselTopBarTouchObserver: UIGestureRecognizer {
    var onTouchesChanged: (@MainActor (Bool) -> Void)?
    private var activeTouches = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        activeTouches += touches.count
        onTouchesChanged?(true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        finish(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        finish(touches)
    }

    override func reset() {
        super.reset()
        if activeTouches > 0 {
            activeTouches = 0
            onTouchesChanged?(false)
        }
    }

    private func finish(_ touches: Set<UITouch>) {
        activeTouches = max(0, activeTouches - touches.count)
        guard activeTouches == 0 else { return }
        onTouchesChanged?(false)
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
#endif
