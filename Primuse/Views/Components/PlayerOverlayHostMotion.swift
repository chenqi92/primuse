#if os(iOS)
import PrimuseKit
import QuartzCore
import SwiftUI
import UIKit

/// 播放页展开、收起与跟手拖动的原生图层舞台：
/// 直接在 UIKit / Core Animation 图层上驱动位移、缩放、高度裁剪（`clipsToBounds` + 连续硬件圆角 `cornerCurve = .continuous`）
/// 与透明度，不在 80–120Hz 动画帧中触发任何 SwiftUI `ViewModifier` 求值或整屏 `CAShapeLayer` 路径离屏遮罩光栅化。
final class PlayerOverlayMorphStageView: UIView {
    private let backdropView = UIView()
    private let cardClipView = UIView()
    private let cardFillView = UIView()
    private weak var hostedContentView: UIView?
    private var lastLaidOutSize: CGSize = .zero
    private var lastProgress: CGFloat = 0
    private var lastOffset: CGSize = .zero
    private var lastCapsule: CGRect = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        backdropView.backgroundColor = .black
        backdropView.isUserInteractionEnabled = false
        backdropView.isHidden = true
        backdropView.alpha = 0
        addSubview(backdropView)

        cardClipView.backgroundColor = .clear
        cardClipView.clipsToBounds = true
        cardClipView.layer.cornerCurve = .continuous
        cardClipView.layer.anchorPoint = CGPoint(x: 0, y: 0)
        addSubview(cardClipView)

        cardFillView.backgroundColor = .secondarySystemBackground
        cardFillView.isUserInteractionEnabled = false
        cardClipView.addSubview(cardFillView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func installHostedView(_ contentView: UIView) {
        guard hostedContentView !== contentView else { return }
        hostedContentView?.removeFromSuperview()
        contentView.backgroundColor = .clear
        contentView.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        cardClipView.addSubview(contentView)
        hostedContentView = contentView
        lastLaidOutSize = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if size != lastLaidOutSize {
            lastLaidOutSize = size
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdropView.frame = CGRect(origin: .zero, size: size)
            cardFillView.frame = CGRect(origin: .zero, size: size)
            if let hostedContentView {
                hostedContentView.bounds = CGRect(origin: .zero, size: size)
                hostedContentView.layer.position = CGPoint(x: size.width * 0.5, y: 0)
            }
            CATransaction.commit()
            apply(progress: lastProgress, offset: lastOffset, capsule: lastCapsule, container: size)
        }
    }

    func apply(progress: CGFloat, offset: CGSize, capsule: CGRect, container: CGSize) {
        lastProgress = progress
        lastOffset = offset
        lastCapsule = capsule
        let resolvedSize = container.width > 0 && container.height > 0 ? container : bounds.size
        guard resolvedSize.width > 0, resolvedSize.height > 0 else { return }

        let geometry = PlayerOverlayMorphGeometry(
            progress: progress,
            offset: offset,
            capsule: capsule,
            container: resolvedSize
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let width = resolvedSize.width
        let clipHeight = max(0, geometry.clipHeight)
        let targetBounds = CGRect(x: 0, y: 0, width: width, height: clipHeight)
        if cardClipView.bounds != targetBounds {
            cardClipView.bounds = targetBounds
        }
        let targetPosition = CGPoint(x: geometry.transform.tx, y: geometry.transform.ty)
        if cardClipView.layer.position != targetPosition {
            cardClipView.layer.position = targetPosition
        }
        let scaleTransform: CGAffineTransform =
            (abs(geometry.transform.a - 1) < 0.0005 && abs(geometry.transform.d - 1) < 0.0005)
            ? .identity
            : CGAffineTransform(scaleX: geometry.transform.a, y: geometry.transform.d)
        if cardClipView.transform != scaleTransform {
            cardClipView.transform = scaleTransform
        }

        let corners: CACornerMask = geometry.roundsTopCornersOnly
            ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        if cardClipView.layer.maskedCorners != corners {
            cardClipView.layer.maskedCorners = corners
        }
        let radius = max(0, min(geometry.cornerRadius, clipHeight * 0.5, width * 0.5))
        if abs(cardClipView.layer.cornerRadius - radius) > 0.01 {
            cardClipView.layer.cornerRadius = radius
        }

        let hidesFill = geometry.cardFillOpacity <= 0.001
        if cardFillView.isHidden != hidesFill {
            cardFillView.isHidden = hidesFill
        }
        if !hidesFill {
            let fillAlpha = CGFloat(geometry.cardFillOpacity)
            if abs(cardFillView.alpha - fillAlpha) > 0.001 {
                cardFillView.alpha = fillAlpha
            }
        }

        if let hostedContentView {
            let contentAlpha = CGFloat(geometry.contentOpacity)
            if abs(hostedContentView.alpha - contentAlpha) > 0.001 {
                hostedContentView.alpha = contentAlpha
            }
            let innerTransform: CGAffineTransform =
                abs(geometry.contentScale - 1) < 0.0005
                ? .identity
                : CGAffineTransform(scaleX: geometry.contentScale, y: geometry.contentScale)
            if hostedContentView.transform != innerTransform {
                hostedContentView.transform = innerTransform
            }
        }

        let hidesBackdrop = geometry.coversContainerOpaque || geometry.backdropOpacity <= 0.001
        if backdropView.isHidden != hidesBackdrop {
            backdropView.isHidden = hidesBackdrop
        }
        if !hidesBackdrop {
            let backdropAlpha = CGFloat(geometry.backdropOpacity)
            if abs(backdropView.alpha - backdropAlpha) > 0.001 {
                backdropView.alpha = backdropAlpha
            }
        }

        let overallAlpha = CGFloat(geometry.overallOpacity)
        if abs(alpha - overallAlpha) > 0.001 {
            alpha = overallAlpha
        }

        CATransaction.commit()
    }
}

/// 播放页变形的进度与位移驱动器（80–120Hz `CADisplayLink` 直驱 `PlayerOverlayMorphStageView`，不走 SwiftUI 状态广播）。
@MainActor
final class PlayerOverlayMotion {
    private(set) var progress: CGFloat = 0
    private(set) var offset = CGSize.zero
    var containerSize = CGSize.zero {
        didSet {
            if containerSize != oldValue { syncStage() }
        }
    }
    var capsule = CGRect.zero {
        didSet {
            if capsule != oldValue { syncStage() }
        }
    }

    private weak var stageView: PlayerOverlayMorphStageView?
    private var progressRun: PlayerOverlayMotionRun<CGFloat>?
    private var offsetRun: PlayerOverlayMotionRun<AnimatablePair<CGFloat, CGFloat>>?
    private var dragSamples: [(time: CFTimeInterval, offset: CGSize)] = [] // bounded: <= 6 touch samples (~0.1s gesture window)
    private var link: CADisplayLink?
    private var lastFrameTime: CFTimeInterval?
    #if DEBUG
    private var linkStats: (start: CFTimeInterval, frames: Int)?
    #endif

    func attach(stageView: PlayerOverlayMorphStageView) {
        guard self.stageView !== stageView else { return }
        self.stageView = stageView
        syncStage()
    }

    func syncStage() {
        stageView?.apply(progress: progress, offset: offset, capsule: capsule, container: containerSize)
    }

    func setProgress(_ value: CGFloat) {
        progressRun = nil
        progress = value
        syncStage()
        stopLinkIfIdle()
    }

    func setOffset(_ value: CGSize, timestamp: CFTimeInterval = CACurrentMediaTime()) {
        offsetRun = nil
        if value == .zero {
            dragSamples.removeAll(keepingCapacity: true)
        } else {
            recordDragSample(offset: value, timestamp: timestamp)
        }
        offset = value
        syncStage()
        stopLinkIfIdle()
    }

    func recordDragSample(offset: CGSize, timestamp: CFTimeInterval) {
        if let last = dragSamples.last, timestamp - last.time > 0.15 {
            dragSamples.removeAll(keepingCapacity: true)
        }
        dragSamples.append((time: timestamp, offset: offset))
        if dragSamples.count > 6 {
            dragSamples.removeFirst(dragSamples.count - 6)
        }
    }

    func interactiveOffsetVelocity(at now: CFTimeInterval = CACurrentMediaTime()) -> CGSize {
        guard dragSamples.count >= 2, let latest = dragSamples.last, now - latest.time <= 0.09 else {
            return .zero
        }
        var anchor = dragSamples[dragSamples.count - 2]
        for candidate in dragSamples.dropLast() where latest.time - candidate.time <= 0.085 {
            anchor = candidate
            break
        }
        let dt = latest.time - anchor.time
        guard dt >= 0.002 else { return .zero }
        return CGSize(
            width: (latest.offset.width - anchor.offset.width) / dt,
            height: (latest.offset.height - anchor.offset.height) / dt
        )
    }

    func clearInteractiveVelocity() {
        dragSamples.removeAll(keepingCapacity: true)
    }

    func animateProgress(
        to target: CGFloat,
        spring: Spring,
        initialVelocity: CGFloat? = nil,
        completion: (@MainActor () -> Void)? = nil
    ) {
        startProgressRun(
            to: target,
            spring: spring,
            initialVelocity: initialVelocity,
            isCompleteAt: nil,
            completion: completion
        )
    }

    private func startProgressRun(
        to target: CGFloat,
        spring: Spring,
        initialVelocity: CGFloat?,
        isCompleteAt: ((CGFloat) -> Bool)?,
        completion: (@MainActor () -> Void)?
    ) {
        clearInteractiveVelocity()
        let velocity = initialVelocity ?? (lastFrameTime.flatMap { progressRun?.velocity(at: $0) } ?? 0)
        progressRun = PlayerOverlayMotionRun(
            from: progress,
            to: target,
            initialVelocity: velocity,
            spring: spring,
            valueEpsilon: 0.001,
            velocityEpsilon: 0.05,
            isCompleteAt: isCompleteAt,
            completion: completion
        )
        startLink()
    }

    /// 全宽底栏模态抽屉下滑收起：将松手瞬间的真实纵向手势速度（pt/s）换算为进度初速度，平滑滑出屏幕底边并在越过底沿那一帧立即收尾。
    func animateFullWidthSheetDismissal(
        spring: Spring,
        now: CFTimeInterval = CACurrentMediaTime(),
        completion: (@MainActor () -> Void)? = nil
    ) {
        let downwardVelocity = max(0, interactiveOffsetVelocity(at: now).height)
        let remainingDistance = max(containerSize.height - offset.height, 1)
        let gestureProgressVelocity = -min(downwardVelocity / remainingDistance, 14)
        let inherited = lastFrameTime.flatMap { progressRun?.velocity(at: $0) } ?? 0
        let initialVelocity = abs(gestureProgressVelocity) >= abs(inherited) ? gestureProgressVelocity : inherited
        startProgressRun(
            to: 0,
            spring: spring,
            initialVelocity: initialVelocity,
            isCompleteAt: { $0 <= 0.001 },
            completion: completion
        )
    }

    func animateOffset(
        to target: CGSize,
        spring: Spring,
        inheritingInteractiveVelocity: Bool = false,
        now: CFTimeInterval = CACurrentMediaTime(),
        completion: (@MainActor () -> Void)? = nil
    ) {
        startOffsetRun(
            to: target,
            spring: spring,
            inheritingInteractiveVelocity: inheritingInteractiveVelocity,
            now: now,
            isCompleteAt: nil,
            completion: completion
        )
    }

    func animateLeadingSheetDismissal(
        direction: CGFloat,
        spring: Spring,
        now: CFTimeInterval = CACurrentMediaTime(),
        completion: (@MainActor () -> Void)? = nil
    ) {
        let travel = max(containerSize.width, containerSize.height) + 1
        startOffsetRun(
            to: CGSize(width: travel * direction, height: 0),
            spring: spring,
            inheritingInteractiveVelocity: true,
            now: now,
            isCompleteAt: { direction > 0 ? $0.first >= travel - 0.5 : $0.first <= -travel + 0.5 },
            completion: completion
        )
    }

    private func startOffsetRun(
        to target: CGSize,
        spring: Spring,
        inheritingInteractiveVelocity: Bool,
        now: CFTimeInterval,
        isCompleteAt: ((AnimatablePair<CGFloat, CGFloat>) -> Bool)?,
        completion: (@MainActor () -> Void)?
    ) {
        let gestureVelocity = inheritingInteractiveVelocity ? interactiveOffsetVelocity(at: now) : .zero
        clearInteractiveVelocity()
        let activeVelocity = lastFrameTime.flatMap { offsetRun?.velocity(at: $0) }
        let velocity = activeVelocity ?? gestureVelocity.animatableData
        offsetRun = PlayerOverlayMotionRun(
            from: offset.animatableData,
            to: target.animatableData,
            initialVelocity: velocity,
            spring: spring,
            valueEpsilon: 0.25,
            velocityEpsilon: 5,
            isCompleteAt: isCompleteAt,
            completion: completion
        )
        startLink()
    }

    func stop() {
        progressRun = nil
        offsetRun = nil
        clearInteractiveVelocity()
        stopLinkIfIdle()
    }

    fileprivate func advance(_ link: CADisplayLink) {
        let time = link.targetTimestamp
        lastFrameTime = time
        #if DEBUG
        if let stats = linkStats { linkStats = (stats.start, stats.frames + 1) }
        #endif
        var completions: [@MainActor () -> Void] = []
        if var run = progressRun {
            if run.startTime == nil { run.startTime = link.timestamp }
            let sample = run.sample(at: time)
            if sample.isSettled {
                progress = run.target
                progressRun = nil
                if let completion = run.completion { completions.append(completion) }
            } else {
                progress = sample.value
                progressRun = run
            }
        }
        if var run = offsetRun {
            if run.startTime == nil { run.startTime = link.timestamp }
            let sample = run.sample(at: time)
            if sample.isSettled {
                offset = CGSize(width: run.target.first, height: run.target.second)
                offsetRun = nil
                if let completion = run.completion { completions.append(completion) }
            } else {
                offset = CGSize(width: sample.value.first, height: sample.value.second)
                offsetRun = run
            }
        }
        syncStage()
        stopLinkIfIdle()
        completions.forEach { $0() }
    }

    private func startLink() {
        guard link == nil else { return }
        let link = CADisplayLink(
            target: PlayerOverlayDisplayLinkTarget(motion: self),
            selector: #selector(PlayerOverlayDisplayLinkTarget.tick(_:))
        )
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        #if DEBUG
        linkStats = (CACurrentMediaTime(), 0)
        #endif
    }

    private func stopLinkIfIdle() {
        guard progressRun == nil, offsetRun == nil, let link else { return }
        link.invalidate()
        self.link = nil
        lastFrameTime = nil
        #if DEBUG
        if let stats = linkStats, FrameHitchMonitor.shared.isRunning {
            let elapsed = CACurrentMediaTime() - stats.start
            if elapsed > 0.1 {
                plog(String(
                    format: "🩺 player motion %.0f fps (%d frames / %.2fs)",
                    Double(stats.frames) / elapsed, stats.frames, elapsed
                ))
            }
        }
        linkStats = nil
        #endif
    }
}

private struct PlayerOverlayMotionRun<Value: VectorArithmetic> {
    let spring: Spring
    let from: Value
    let delta: Value
    let initialVelocity: Value
    let valueEpsilon: Double
    let velocityEpsilon: Double
    let maximumDuration: TimeInterval
    let isCompleteAt: ((Value) -> Bool)?
    let completion: (@MainActor () -> Void)?
    var startTime: CFTimeInterval?

    init(
        from: Value,
        to target: Value,
        initialVelocity: Value,
        spring: Spring,
        valueEpsilon: Double,
        velocityEpsilon: Double,
        isCompleteAt: ((Value) -> Bool)? = nil,
        completion: (@MainActor () -> Void)?
    ) {
        self.spring = spring
        self.from = from
        self.delta = target - from
        self.initialVelocity = initialVelocity
        self.valueEpsilon = valueEpsilon
        self.velocityEpsilon = velocityEpsilon
        self.maximumDuration = spring.settlingDuration(target: delta, initialVelocity: initialVelocity, epsilon: valueEpsilon)
        self.isCompleteAt = isCompleteAt
        self.completion = completion
    }

    var target: Value { from + delta }

    func sample(at time: CFTimeInterval) -> (value: Value, isSettled: Bool) {
        let elapsed = elapsed(at: time)
        let travelled = spring.value(target: delta, initialVelocity: initialVelocity, time: elapsed)
        let current = from + travelled
        if elapsed > 0, let isCompleteAt, isCompleteAt(current) {
            return (target, true)
        }
        let remaining = delta - travelled
        let velocity = spring.velocity(target: delta, initialVelocity: initialVelocity, time: elapsed)
        let isSettled = elapsed >= maximumDuration
            || (remaining.magnitudeSquared < valueEpsilon * valueEpsilon
                && velocity.magnitudeSquared < velocityEpsilon * velocityEpsilon)
        return (current, isSettled)
    }

    func velocity(at time: CFTimeInterval) -> Value {
        spring.velocity(target: delta, initialVelocity: initialVelocity, time: elapsed(at: time))
    }

    private func elapsed(at time: CFTimeInterval) -> TimeInterval {
        startTime.map { max(0, time - $0) } ?? 0
    }
}

@MainActor
private final class PlayerOverlayDisplayLinkTarget: NSObject {
    weak var motion: PlayerOverlayMotion?

    init(motion: PlayerOverlayMotion) {
        self.motion = motion
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let motion else {
            link.invalidate()
            return
        }
        motion.advance(link)
    }
}
#endif
