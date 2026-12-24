#if os(tvOS)
import PrimuseKit
import QuartzCore
import SwiftUI
import UIKit

/// 为播放页与全屏沉浸页提供统一的进度条磁吸锚点（有声书/播客章节、书签、单曲区间起止点）。
enum TVScrubberAnchors {
    @MainActor
    static func forNowPlaying(in store: TVStore) -> [Double] {
        let duration = store.duration
        guard duration.isFinite, duration > 0, !store.isLiveRadio else { return [] }
        var points: [Double] = []
        let chapters = store.currentItemIsSpokenWord ? store.spokenWordChapters : store.engine.chapters
        for chapter in chapters where chapter.startTime > 0.5 && chapter.startTime < duration - 0.5 {
            points.append(chapter.startTime)
        }
        let songID = store.nowPlaying.songID
        if store.currentItemIsSpokenWord, !songID.isEmpty {
            for bookmark in SpokenWordStore.shared.bookmarks(forSongID: songID)
            where bookmark.position > 0.5 && bookmark.position < duration - 0.5 {
                points.append(bookmark.position)
            }
        } else if !songID.isEmpty,
                  let song = store.library.song(id: songID),
                  let range = SongPlaybackRangeStore.shared.range(for: song),
                  range.isEnabled {
            if range.start > 0.5 && range.start < duration - 0.5 { points.append(range.start) }
            if range.end > 0.5 && range.end < duration - 0.5 { points.append(range.end) }
        }
        return points
    }
}

/// 可聚焦进度条：融合遥控器物理方向环定长步进（∓10s）、Siri Remote 触控板线性粘滞阻尼揉搓、
/// 外圈环形旋钮（Jog Wheel）、过阻尼流体余韵惯性与章节/书签拟触觉磁吸刻度。
struct TVScrubber: View {
    @AppStorage(PlayerAppearancePreferences.progressThicknessKey)
    private var thicknessRawValue = PlayerTrackThickness.standard.rawValue
    let progress: Double
    let tint: Color
    var immersiveDark = false
    let currentTime: Double
    let duration: Double
    var anchors: [Double] = []
    var onBack: () -> Void
    var onForward: () -> Void
    var onSeekTime: ((Double) -> Void)? = nil
    var onScrubPreviewChange: ((Double?) -> Void)? = nil
    var onInteraction: () -> Void = {}
    var onFinish: () -> Void = {}
    @FocusState.Binding var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrubTime: Double?
    @State private var resetToken = 0

    private var canContinuousScrub: Bool {
        onSeekTime != nil && duration.isFinite && duration > 0
    }

    private var effectiveProgress: Double {
        if let scrubTime, duration > 0 {
            return min(1, max(0, scrubTime / duration))
        }
        return min(1, max(0, progress))
    }

    private var trackHeight: CGFloat {
        let active = focused || scrubTime != nil
        return (active ? 8 : 4) * PlayerTrackThickness.resolved(thicknessRawValue).scale
    }

    var body: some View {
        let displayedProgress = effectiveProgress
        let isScrubbing = scrubTime != nil
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(immersiveDark
                               ? Color.white.opacity(focused ? 0.34 : 0.18)
                               : TVColor.text.opacity(focused ? 0.30 : 0.16))
                    .frame(height: trackHeight)
                Capsule().fill(tint)
                    .frame(width: max(0, geo.size.width * displayedProgress), height: trackHeight)
                Circle().fill(immersiveDark ? Color.white : TVColor.text)
                    .frame(width: focused ? 24 : 14, height: focused ? 24 : 14)
                    .scaleEffect(isScrubbing && !reduceMotion ? 1.15 : 1.0)
                    .shadow(color: .black.opacity(0.24), radius: isScrubbing ? 6 : 3, y: 2)
                    .offset(x: max(0, geo.size.width * displayedProgress) - (focused ? 12 : 7))
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 30)
        .padding(.vertical, 12).padding(.horizontal, 16)
        .contentShape(Rectangle())
        .background {
            TVRemoteScrubPanBridge(
                enabled: focused && canContinuousScrub,
                currentTime: { scrubTime ?? currentTime },
                duration: duration,
                anchors: anchors,
                resetToken: resetToken,
                onScrubUpdated: { updated in
                    onInteraction()
                    scrubTime = updated
                    onScrubPreviewChange?(updated)
                }
            )
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .focusable(true)
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            onInteraction()
            resetToken &+= 1
            switch direction {
            case .left:
                if let current = scrubTime, duration > 0 {
                    let next = max(0, current - 10)
                    scrubTime = next
                    onScrubPreviewChange?(next)
                } else {
                    onBack()
                }
            case .right:
                if let current = scrubTime, duration > 0 {
                    let next = min(duration, current + 10)
                    scrubTime = next
                    onScrubPreviewChange?(next)
                } else {
                    onForward()
                }
            default:
                cancelScrubPreview()
            }
        }
        // 只在搓动预览时接这两个键。装着处理闭包就等于收下按键，外层再也收不到：
        // 平时按返回要关播放页，按播放键要暂停或继续。
        .onPlayPauseCommand(perform: isScrubbing ? { commitScrubIfNeeded() } : nil)
        .onExitCommand(perform: isScrubbing ? {
            onInteraction()
            cancelScrubPreview()
        } : nil)
        .onTapGesture {
            if !commitScrubIfNeeded() {
                onFinish()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(PMString("playback")))
        .accessibilityIdentifier("tv.playback.scrubber")
        .accessibilityValue(Text("\(TVFmt.time(scrubTime ?? currentTime)) / \(TVFmt.time(duration))"))
        .accessibilityAdjustableAction { direction in
            onInteraction()
            resetToken &+= 1
            switch direction {
            case .increment: onForward()
            case .decrement: onBack()
            @unknown default: break
            }
        }
        .onChange(of: focused) { _, value in
            if value {
                onInteraction()
            } else {
                cancelScrubPreview()
            }
        }
        .onDisappear {
            cancelScrubPreview()
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: focused)
    }

    @discardableResult
    private func commitScrubIfNeeded() -> Bool {
        guard let target = scrubTime else { return false }
        onInteraction()
        resetToken &+= 1
        scrubTime = nil
        onScrubPreviewChange?(nil)
        onSeekTime?(min(max(0, target), max(0, duration)))
        return true
    }

    private func cancelScrubPreview() {
        resetToken &+= 1
        guard scrubTime != nil else { return }
        scrubTime = nil
        onScrubPreviewChange?(nil)
    }
}

/// 捕获 Siri Remote 触控表面（`UITouch.TouchType.indirect`）横向粘滞揉搓与外圈环形旋钮手势，
/// 支持高阻尼惯性余韵滑行与再触即停（Catch-to-Stop），放行纵向焦点切换与物理按键。
struct TVRemoteScrubPanBridge: UIViewRepresentable {
    let enabled: Bool
    let currentTime: () -> Double
    let duration: Double
    var anchors: [Double] = []
    var resetToken: Int = 0
    let onScrubUpdated: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        context.coordinator.configure(
            enabled: enabled,
            currentTime: currentTime,
            duration: duration,
            anchors: anchors,
            resetToken: resetToken,
            onScrubUpdated: onScrubUpdated
        )
        view.attachToWindowIfNeeded()
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachToWindowIfNeeded()
        }

        func attachToWindowIfNeeded() {
            if let window {
                coordinator?.attach(to: window)
            } else {
                coordinator?.detach()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private var enabled = false
        private var currentTime: () -> Double = { 0 }
        private var duration: Double = 0
        private var anchors: [Double] = []
        private var resetToken: Int = 0
        private var onScrubUpdated: (Double) -> Void = { _ in }
        private weak var hostWindow: UIWindow?
        private var panRecognizer: UIPanGestureRecognizer?
        private var activatedInCurrentTouch = false
        private var lastTranslationX: Double = 0
        private var smoothedTarget: Double = 0
        private var jogTracker = TVRemoteJogWheelTracker()
        private var displayLink: CADisplayLink?
        private var coastVelocity: Double = 0
        private var lastCoastTimestamp: CFTimeInterval?

        func configure(
            enabled: Bool,
            currentTime: @escaping () -> Double,
            duration: Double,
            anchors: [Double],
            resetToken: Int,
            onScrubUpdated: @escaping (Double) -> Void
        ) {
            if !enabled || resetToken != self.resetToken {
                stopCoasting()
            }
            self.enabled = enabled
            self.currentTime = currentTime
            self.duration = duration
            self.anchors = anchors
            self.resetToken = resetToken
            self.onScrubUpdated = onScrubUpdated
            panRecognizer?.isEnabled = enabled && duration > 0
        }

        func attach(to window: UIWindow) {
            guard hostWindow !== window else {
                panRecognizer?.isEnabled = enabled && duration > 0
                return
            }
            detach()
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
            pan.allowedPressTypes = []
            pan.cancelsTouchesInView = true
            pan.delaysTouchesBegan = false
            pan.delegate = self
            pan.isEnabled = enabled && duration > 0
            window.addGestureRecognizer(pan)
            hostWindow = window
            panRecognizer = pan
        }

        func detach() {
            stopCoasting()
            if let panRecognizer, let hostWindow {
                hostWindow.removeGestureRecognizer(panRecognizer)
            }
            panRecognizer = nil
            hostWindow = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard enabled, duration > 0, let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view else { return false }
            let velocity = pan.velocity(in: view)
            return TVRemoteScrubbingPolicy.isPredominantlyHorizontalVelocity(
                velocityX: Double(velocity.x),
                velocityY: Double(velocity.y)
            )
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard enabled, duration > 0, let view = pan.view else { return }
            let translation = pan.translation(in: view)
            let velocity = pan.velocity(in: view)
            let location = pan.location(in: view)
            let tx = Double(translation.x)
            let ty = Double(translation.y)
            let vx = Double(velocity.x)

            switch pan.state {
            case .began:
                stopCoasting()
                activatedInCurrentTouch = false
                lastTranslationX = 0
                jogTracker.reset()
                smoothedTarget = currentTime()
                stepTouch(point: location, tx: tx, ty: ty, vx: vx)
            case .changed:
                stepTouch(point: location, tx: tx, ty: ty, vx: vx)
            case .ended:
                let wasActive = activatedInCurrentTouch
                let wasCircular = jogTracker.isCircularJogActive
                activatedInCurrentTouch = false
                lastTranslationX = 0
                jogTracker.reset()
                if wasActive {
                    startCoastingIfNeeded(releaseVelocityX: vx, wasCircularJog: wasCircular)
                }
            default:
                activatedInCurrentTouch = false
                lastTranslationX = 0
                jogTracker.reset()
                stopCoasting()
            }
        }

        private func stepTouch(point: CGPoint, tx: Double, ty: Double, vx: Double) {
            if !activatedInCurrentTouch {
                guard TVRemoteScrubbingPolicy.shouldActivateHorizontalScrub(translationX: tx, translationY: ty) else {
                    return
                }
                activatedInCurrentTouch = true
                smoothedTarget = currentTime()
                let dx = TVRemoteScrubbingPolicy.effectiveActivationDelta(translationX: tx)
                lastTranslationX = tx
                _ = jogTracker.consume(point: point)
                guard abs(dx) > 0 else { return }
                let candidate = TVRemoteScrubbingPolicy.steppedTime(
                    from: smoothedTarget,
                    deltaPoints: dx,
                    velocityPointsPerSecond: vx,
                    duration: duration
                )
                applyTarget(candidate, velocityX: vx)
                return
            }

            if let dTheta = jogTracker.consume(point: point) {
                guard abs(dTheta) > 0 else { return }
                lastTranslationX = tx
                let jogCandidate = TVRemoteScrubbingPolicy.steppedJogTime(
                    from: smoothedTarget,
                    deltaRadians: dTheta,
                    duration: duration
                )
                applyTarget(jogCandidate, velocityX: 120)
                return
            }

            let dx = tx - lastTranslationX
            lastTranslationX = tx
            guard abs(dx) > 0 else { return }
            let linearCandidate = TVRemoteScrubbingPolicy.steppedTime(
                from: smoothedTarget,
                deltaPoints: dx,
                velocityPointsPerSecond: vx,
                duration: duration
            )
            applyTarget(linearCandidate, velocityX: vx)
        }

        private func applyTarget(_ rawCandidate: Double, velocityX: Double) {
            let detented = TVRemoteScrubbingPolicy.applyMagneticDetent(
                candidateTime: rawCandidate,
                velocityPointsPerSecond: velocityX,
                duration: duration,
                anchors: anchors
            )
            smoothedTarget = TVRemoteScrubbingPolicy.smoothedTime(
                previous: smoothedTarget,
                target: detented,
                duration: duration
            )
            onScrubUpdated(smoothedTarget)
        }

        private func startCoastingIfNeeded(releaseVelocityX: Double, wasCircularJog: Bool) {
            let v0 = TVRemoteScrubbingPolicy.initialCoastTimeVelocity(
                releaseVelocityPointsPerSecond: releaseVelocityX,
                duration: duration,
                isCircularJog: wasCircularJog
            )
            guard abs(v0) >= TVRemoteScrubbingPolicy.coastStopThreshold else { return }
            coastVelocity = v0
            lastCoastTimestamp = nil
            let link = CADisplayLink(target: self, selector: #selector(stepCoastFrame(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        private func stopCoasting() {
            displayLink?.invalidate()
            displayLink = nil
            coastVelocity = 0
            lastCoastTimestamp = nil
        }

        @objc private func stepCoastFrame(_ link: CADisplayLink) {
            guard enabled, duration > 0 else { stopCoasting(); return }
            let now = link.timestamp
            guard let prev = lastCoastTimestamp else {
                lastCoastTimestamp = now
                return
            }
            lastCoastTimestamp = now
            let dt = now - prev
            let stepped = TVRemoteScrubbingPolicy.stepCoast(
                currentTime: smoothedTarget,
                timeVelocity: coastVelocity,
                dt: dt,
                duration: duration
            )
            coastVelocity = stepped.velocity
            smoothedTarget = TVRemoteScrubbingPolicy.applyMagneticDetent(
                candidateTime: stepped.time,
                velocityPointsPerSecond: 120,
                duration: duration,
                anchors: anchors
            )
            onScrubUpdated(smoothedTarget)
            if abs(coastVelocity) < TVRemoteScrubbingPolicy.coastStopThreshold {
                stopCoasting()
            }
        }
    }
}
#endif
