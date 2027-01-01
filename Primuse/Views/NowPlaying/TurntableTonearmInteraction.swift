import Foundation
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// 唱盘摆针手动拨动状态：严格遵守 `@Observable` 类体只放存储属性与 `init` 的架构规则。
@MainActor
@Observable
final class TurntableTonearmInteraction {
    var dragAngleDegrees: Double? = nil
    @ObservationIgnored var dragStartArmAngle: Double?
    @ObservationIgnored var lastDetentParkedState: Bool?

    init() {}
}

extension TurntableTonearmInteraction {
    var isDragging: Bool {
        dragAngleDegrees != nil
    }

    func updateDrag(
        restingArmAngle: Double,
        startPoint: CGPoint,
        currentPoint: CGPoint,
        canvasSide: CGFloat
    ) {
        let baseAngle = dragStartArmAngle ?? restingArmAngle
        if dragStartArmAngle == nil {
            dragStartArmAngle = baseAngle
            lastDetentParkedState = baseAngle < TurntableChoreographyPolicy.parkedThresholdDegrees
        }
        let side = Double(max(canvasSide, 1))
        let angle = TurntableChoreographyPolicy.dragAngleDegrees(
            startArmAngle: baseAngle,
            pivotX: side * 0.892,
            pivotY: side * 0.195,
            startX: Double(startPoint.x),
            startY: Double(startPoint.y),
            currentX: Double(currentPoint.x),
            currentY: Double(currentPoint.y),
            canvasSide: side
        )
        dragAngleDegrees = angle

        let nowParked = angle < TurntableChoreographyPolicy.parkedThresholdDegrees
        if let last = lastDetentParkedState, last != nowParked {
            lastDetentParkedState = nowParked
            Self.emitDetentHaptic()
        }
    }

    func finishDrag(
        horizontalVelocity: CGFloat,
        isPlaying: Bool,
        hasSong: Bool,
        onPause: () -> Void,
        onPlay: () -> Void
    ) {
        defer { cancelDrag() }
        guard let releaseAngle = dragAngleDegrees else { return }
        let action = TurntableChoreographyPolicy.resolveTonearmDrag(
            releaseAngleDegrees: releaseAngle,
            horizontalVelocity: Double(horizontalVelocity)
        )
        switch action {
        case .parkAndPause:
            if isPlaying {
                Self.emitActionHaptic()
                onPause()
            }
        case .dropAndPlay:
            if !isPlaying, hasSong {
                Self.emitActionHaptic()
                onPlay()
            }
        }
    }

    func cancelDrag() {
        dragAngleDegrees = nil
        dragStartArmAngle = nil
        lastDetentParkedState = nil
    }

    static func emitDetentHaptic() {
        #if os(iOS)
        PMHaptics.playbackModeToggled()
        #elseif os(macOS)
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        #endif
    }

    static func emitActionHaptic() {
        #if os(iOS)
        PMHaptics.transportTapped()
        #elseif os(macOS)
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        #endif
    }
}

/// 登记当前屏幕上的唱臂拨动走廊全局坐标，供 iOS 播放页外层的横滑切歌、转轮翻页与下拉收起手势避让，
/// 确保捏住摆针横向挪动时只控制摆针暂停/续播，不误触发横滑切歌或收起播放页。
@MainActor
final class TurntableTonearmDragClaim {
    static let shared = TurntableTonearmDragClaim()

    private struct Region {
        var globalRect: CGRect
        var angleDegrees: Double
    }

    private var regions: [UUID: Region] = [:] // crash-pattern: allow library-dict-property bounded active tonearm gesture regions (<= 3)
    var isActivelyDragging = false

    private init() {}

    func updateRegion(id: UUID, globalRect: CGRect, angleDegrees: Double, isEnabled: Bool) {
        if isEnabled, globalRect.width > 10, globalRect.height > 10 {
            regions[id] = Region(globalRect: globalRect, angleDegrees: angleDegrees)
        } else {
            regions.removeValue(forKey: id)
        }
    }

    func removeRegion(id: UUID) {
        regions.removeValue(forKey: id)
    }

    func claimsGlobalStart(_ globalPoint: CGPoint) -> Bool {
        if isActivelyDragging { return true }
        for region in regions.values {
            let expanded = region.globalRect.insetBy(dx: -region.globalRect.width * 0.06, dy: 0)
            guard expanded.contains(globalPoint) else { continue }
            let localX = Double(globalPoint.x - region.globalRect.minX)
            let localY = Double(globalPoint.y - region.globalRect.minY)
            let side = Double(min(region.globalRect.width, region.globalRect.height))
            if TurntableChoreographyPolicy.tonearmHitCorridorContains(
                pointX: localX,
                pointY: localY,
                canvasSide: side,
                angleDegrees: region.angleDegrees
            ) {
                return true
            }
        }
        return false
    }
}

/// 仅对唱臂走廊（支座、胶囊臂架、臂管与唱头壳）命中测试的几何形状，盘面其余 ~78% 区域直接穿透。
struct TurntableTonearmHitShape: Shape {
    var angleDegrees: Double

    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height)
        guard s > 1 else { return Path() }
        let pivot = CGPoint(x: rect.minX + s * 0.892, y: rect.minY + s * 0.195)
        let theta = CGFloat(angleDegrees * 0.72 * .pi / 180.0)
        let cosT = cos(theta)
        let sinT = sin(theta)
        let dx = -s * 0.103
        let dy = s * 0.577
        let head = CGPoint(
            x: pivot.x + dx * cosT - dy * sinT,
            y: pivot.y + dx * sinT + dy * cosT
        )

        var path = Path()
        let restRect = CGRect(
            x: pivot.x - s * 0.105,
            y: pivot.y - s * 0.115,
            width: s * 0.210,
            height: s * 0.360
        )
        path.addRoundedRect(in: restRect, cornerSize: CGSize(width: s * 0.08, height: s * 0.08))

        var armLine = Path()
        armLine.move(to: pivot)
        armLine.addLine(to: head)
        let stroked = armLine.strokedPath(
            StrokeStyle(lineWidth: max(48, s * 0.184), lineCap: .round, lineJoin: .round)
        )
        // 描边与圆角矩形的绕向可能相反，合并后支点重叠处也可命中。
        return path.union(stroked)
    }
}

#if !os(tvOS)
/// 覆盖在唱盘上方的透明摆针手势层：
/// - 拖动摆针往右归入臂架即暂停，从右侧臂架往左拨入盘面即落针播放；
/// - 轻点右侧臂架托座亦可快捷切换抬针暂停 / 落针播放，轻点盘面内唱头区域仍转发给封面点按（打开歌词）。
struct TurntableTonearmGestureSurface: View {
    let interaction: TurntableTonearmInteraction
    let restingArmAngle: Double
    let isPlaying: Bool
    let hasSong: Bool
    let isEnabled: Bool
    var registersGlobalClaim = false
    let onPause: () -> Void
    let onPlay: () -> Void
    var onDiscPassthroughTap: (() -> Void)? = nil

    @State private var claimID = UUID()
    @GestureState private var dragActive = false

    var body: some View {
        let activeAngle = interaction.dragAngleDegrees ?? restingArmAngle

        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let globalRect = geo.frame(in: .global)

            Color.clear
                .contentShape(TurntableTonearmHitShape(angleDegrees: activeAngle))
                .onTapGesture { location in
                    guard isEnabled else { return }
                    if location.x >= side * 0.79 && location.y <= side * 0.46 {
                        if isPlaying {
                            TurntableTonearmInteraction.emitActionHaptic()
                            onPause()
                        } else if hasSong {
                            TurntableTonearmInteraction.emitActionHaptic()
                            onPlay()
                        }
                    } else {
                        onDiscPassthroughTap?()
                    }
                }
                .highPriorityGesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .local)
                        .updating($dragActive) { _, active, _ in active = true }
                        .onChanged { value in
                            guard isEnabled else { return }
                            if registersGlobalClaim {
                                TurntableTonearmDragClaim.shared.isActivelyDragging = true
                            }
                            interaction.updateDrag(
                                restingArmAngle: restingArmAngle,
                                startPoint: value.startLocation,
                                currentPoint: value.location,
                                canvasSide: side
                            )
                        }
                        .onEnded { value in
                            if registersGlobalClaim {
                                TurntableTonearmDragClaim.shared.isActivelyDragging = false
                            }
                            guard isEnabled else {
                                interaction.cancelDrag()
                                return
                            }
                            let vx = value.predictedEndTranslation.width - value.translation.width
                            interaction.finishDrag(
                                horizontalVelocity: vx * 3.2,
                                isPlaying: isPlaying,
                                hasSong: hasSong,
                                onPause: onPause,
                                onPlay: onPlay
                            )
                        }
                )
                .onChange(of: dragActive) { _, active in
                    // 系统接管触摸时没有 onEnded，不应让唱针悬停或继续拦截切歌。
                    guard !active, interaction.isDragging else { return }
                    interaction.cancelDrag()
                    if registersGlobalClaim { TurntableTonearmDragClaim.shared.isActivelyDragging = false }
                }
                .onAppear {
                    if registersGlobalClaim {
                        TurntableTonearmDragClaim.shared.updateRegion(
                            id: claimID, globalRect: globalRect, angleDegrees: activeAngle, isEnabled: isEnabled
                        )
                    }
                }
                .onChange(of: globalRect) { _, newRect in
                    if registersGlobalClaim {
                        TurntableTonearmDragClaim.shared.updateRegion(
                            id: claimID, globalRect: newRect, angleDegrees: activeAngle, isEnabled: isEnabled
                        )
                    }
                }
                .onChange(of: activeAngle) { _, newAngle in
                    if registersGlobalClaim {
                        TurntableTonearmDragClaim.shared.updateRegion(
                            id: claimID, globalRect: globalRect, angleDegrees: newAngle, isEnabled: isEnabled
                        )
                    }
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled {
                        interaction.cancelDrag()
                        if registersGlobalClaim {
                            TurntableTonearmDragClaim.shared.isActivelyDragging = false
                        }
                    }
                    if registersGlobalClaim {
                        TurntableTonearmDragClaim.shared.updateRegion(
                            id: claimID, globalRect: globalRect, angleDegrees: activeAngle, isEnabled: enabled
                        )
                    }
                }
                .onDisappear {
                    if registersGlobalClaim {
                        TurntableTonearmDragClaim.shared.isActivelyDragging = false
                        TurntableTonearmDragClaim.shared.removeRegion(id: claimID)
                    }
                    interaction.cancelDrag()
                }
        }
        .allowsHitTesting(isEnabled)
    }
}

/// 挂载在 iOS 播放页 `playerArtworkOverlays` 中的轻量摆针手势层（将 `NowPlayingView.swift` 新增行数压缩到极小）。
struct NowPlayingTurntableTonearmOverlay: View {
    let coverBounds: Anchor<CGRect>?
    let isActive: Bool
    let interaction: TurntableTonearmInteraction
    let onDiscPassthroughTap: () -> Void

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        if isActive, let coverBounds {
            GeometryReader { geometry in
                let rect = geometry[coverBounds]
                let restingAngle = TurntableChoreographyPolicy.tonearmAngleDegrees(
                    isPlaying: player.isPlaying,
                    isLiftedForSwitch: false,
                    playbackProgress: 0.25
                )
                TurntableTonearmGestureSurface(
                    interaction: interaction,
                    restingArmAngle: restingAngle,
                    isPlaying: player.isPlaying,
                    hasSong: player.currentSong != nil,
                    isEnabled: isActive,
                    registersGlobalClaim: true,
                    onPause: { if player.isPlaying { player.togglePlayPause() } },
                    onPlay: { if !player.isPlaying { player.togglePlayPause() } },
                    onDiscPassthroughTap: onDiscPassthroughTap
                )
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
            }
        }
    }
}
#endif

#if os(iOS)
import QuartzCore

/// 全屏手势层只在唱臂处穿透。和舞台内的手势层一样，把正方形靠唱台右边对齐。
struct ImmersiveSurfaceHitShape: Shape {
    let deck: CGRect?
    let isPlaying: Bool

    func path(in rect: CGRect) -> Path {
        let surface = Path(rect)
        guard let deck, deck.height > 1 else { return surface }
        let side = min(deck.width, deck.height)
        let armFrame = CGRect(x: deck.maxX - side, y: deck.midY - side / 2, width: side, height: side)
        let angle = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: isPlaying, isLiftedForSwitch: false, playbackProgress: 0
        )
        return surface.subtracting(TurntableTonearmHitShape(angleDegrees: angle).path(in: armFrame))
    }
}

/// 普通与沉浸唱盘共用的唱臂。只在尺寸或外观变化时重绘位图，播放时只更新图层变换。
struct ProMotionTonearmRepresentable: UIViewRepresentable {
    let stageSize: CGSize
    let isPlaying: Bool
    let isSurfaceAwake: Bool
    let isLiftedForSwitch: Bool
    let isLight: Bool
    let reduceMotion: Bool
    let dragAngleDegrees: Double?
    var parallaxOffset: CGSize = .zero
    var pivotNormalized = CGPoint(x: 0.892, y: 0.195)
    let progressProvider: @MainActor () -> Double

    func makeUIView(context: Context) -> ProMotionTonearmUIView {
        let view = ProMotionTonearmUIView()
        view.apply(
            stageSize: stageSize, isPlaying: isPlaying, isSurfaceAwake: isSurfaceAwake,
            isLiftedForSwitch: isLiftedForSwitch, isLight: isLight, reduceMotion: reduceMotion,
            dragAngleDegrees: dragAngleDegrees, parallaxOffset: parallaxOffset,
            pivotNormalized: pivotNormalized, framesPerSecond: context.environment.immersiveVinylFramesPerSecond,
            progressProvider: progressProvider
        )
        return view
    }

    func updateUIView(_ view: ProMotionTonearmUIView, context: Context) {
        context.environment.immersiveVinylRotation?.arm = view
        view.apply(
            stageSize: stageSize, isPlaying: isPlaying, isSurfaceAwake: isSurfaceAwake,
            isLiftedForSwitch: isLiftedForSwitch, isLight: isLight, reduceMotion: reduceMotion,
            dragAngleDegrees: dragAngleDegrees, parallaxOffset: parallaxOffset,
            pivotNormalized: pivotNormalized, framesPerSecond: context.environment.immersiveVinylFramesPerSecond,
            progressProvider: progressProvider
        )
    }

    static func dismantleUIView(_ view: ProMotionTonearmUIView, coordinator: ()) {
        view.stopDisplayLink()
    }
}

@MainActor
private final class ProMotionTonearmLinkTarget: NSObject {
    weak var owner: ProMotionTonearmUIView?
    init(_ owner: ProMotionTonearmUIView) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) { owner?.handleTick(link) }
}

@MainActor
final class ProMotionTonearmUIView: UIView {
    private let restView = UIView()
    private let restBorder = CAGradientLayer()
    private let restBorderMask = CAShapeLayer()
    private let shadowView = UIImageView()
    private let armView = UIImageView()

    private var displayLink: CADisplayLink?
    private var linkTarget: ProMotionTonearmLinkTarget?

    private var requestedFPS: Int?
    private var renderedSize = CGSize.zero
    private var renderedScale: CGFloat = 0
    private var pivotNormalized = CGPoint(x: 0.892, y: 0.195)
    private var isPlaying = false
    private var isSurfaceAwake = false
    private var isLiftedForSwitch = false
    private var isLight = false
    private var reduceMotion = false
    private var dragAngleDegrees: Double?
    private var parallaxOffset = CGSize.zero
    private var progressProvider: (@MainActor () -> Double)?

    private var currentAngle: Double = 0
    private var currentLift: Double = 1
    /// 切到歌词时抬针归位的程度,0 照常、1 停回臂架(`TurntableLyricsMotion`)。
    var parking: Double = 0 {
        didSet { if parking != oldValue { applyTransformPose() } }
    }
    private var initializedPose = false
    private var lastTimestamp: CFTimeInterval?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false

        restView.isUserInteractionEnabled = false
        restBorder.startPoint = CGPoint(x: 0, y: 0)
        restBorder.endPoint = CGPoint(x: 1, y: 1)
        restBorderMask.fillColor = UIColor.clear.cgColor
        restBorder.mask = restBorderMask
        restView.layer.addSublayer(restBorder)
        addSubview(restView)

        addSubview(shadowView)
        addSubview(armView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, renderedSize != .zero, renderedScale != bitmapScale {
            rebuildBitmapsAndLayout(stageSize: renderedSize, isLight: isLight)
        }
        if let displayLink { configureRate(displayLink) }
        syncLinkState()
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        linkTarget = nil
    }

    func apply(
        stageSize: CGSize,
        isPlaying: Bool,
        isSurfaceAwake: Bool,
        isLiftedForSwitch: Bool,
        isLight: Bool,
        reduceMotion: Bool,
        dragAngleDegrees: Double?,
        parallaxOffset: CGSize,
        pivotNormalized: CGPoint,
        framesPerSecond: Int?,
        progressProvider: @escaping @MainActor () -> Double
    ) {
        let clampedSize = CGSize(width: max(stageSize.width, 1), height: max(stageSize.height, 1))
        let appearanceChanged = (self.isLight != isLight)
            || abs(self.pivotNormalized.x - pivotNormalized.x) > 0.001
            || abs(self.pivotNormalized.y - pivotNormalized.y) > 0.001
        self.isPlaying = isPlaying
        self.isSurfaceAwake = isSurfaceAwake
        self.isLiftedForSwitch = isLiftedForSwitch
        self.isLight = isLight
        self.reduceMotion = reduceMotion
        self.dragAngleDegrees = dragAngleDegrees
        self.parallaxOffset = parallaxOffset
        self.pivotNormalized = pivotNormalized
        self.progressProvider = progressProvider
        if requestedFPS != framesPerSecond {
            requestedFPS = framesPerSecond
            if let displayLink { configureRate(displayLink) }
        }

        if abs(clampedSize.width - renderedSize.width) > 0.5
            || abs(clampedSize.height - renderedSize.height) > 0.5
            || renderedScale != bitmapScale || appearanceChanged {
            rebuildBitmapsAndLayout(stageSize: clampedSize, isLight: isLight)
        }

        let target = computeTargetPose(at: CACurrentMediaTime(), includesMicroFloat: false)
        if !initializedPose || reduceMotion || dragAngleDegrees != nil || !isSurfaceAwake {
            initializedPose = true
            currentAngle = target.angle
            currentLift = target.lift
            applyTransformPose()
        }
        syncLinkState()
    }

    private func computeTargetPose(at timestamp: CFTimeInterval, includesMicroFloat: Bool) -> (angle: Double, lift: Double) {
        let progress = progressProvider?() ?? 0
        let base = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: isPlaying,
            isLiftedForSwitch: isLiftedForSwitch,
            playbackProgress: progress
        )
        let lift = TurntableChoreographyPolicy.stylusLiftFraction(
            isPlaying: isPlaying,
            isLiftedForSwitch: isLiftedForSwitch,
            isDraggingTonearm: dragAngleDegrees != nil
        )
        if let drag = dragAngleDegrees {
            let dragMicro = (includesMicroFloat && !reduceMotion) ? sin(timestamp * 11.0) * 0.003 : 0
            return (drag + dragMicro, lift)
        }
        let micro = (includesMicroFloat && isPlaying && !isLiftedForSwitch && !reduceMotion)
            ? sin(timestamp * 4.5) * 0.09
            : 0
        return (base + micro, lift)
    }

    private var bitmapScale: CGFloat {
        window?.windowScene?.screen.scale ?? max(traitCollection.displayScale, 1)
    }

    private func configureRate(_ link: CADisplayLink) {
        let maximum = window?.windowScene?.screen.maximumFramesPerSecond ?? ImmersiveDisplayRefresh.maximumFramesPerSecond
        let limit = ProcessInfo.processInfo.isLowPowerModeEnabled ? 60 : maximum
        let rate = Float(min(requestedFPS ?? maximum, limit))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
    }

    private func syncLinkState() {
        let target = computeTargetPose(at: CACurrentMediaTime(), includesMicroFloat: false)
        let settling = abs(currentAngle - target.angle) > 0.03 || abs(currentLift - target.lift) > 0.008
        let wantsRun = window != nil && isSurfaceAwake && !reduceMotion
            && (isPlaying || dragAngleDegrees != nil || settling)

        if !wantsRun {
            displayLink?.isPaused = true
            lastTimestamp = nil
            return
        }
        if displayLink == nil {
            let proxy = ProMotionTonearmLinkTarget(self)
            let link = CADisplayLink(target: proxy, selector: #selector(ProMotionTonearmLinkTarget.tick(_:)))
            configureRate(link)
            link.add(to: .main, forMode: .common)
            self.linkTarget = proxy
            self.displayLink = link
        } else if displayLink?.isPaused == true {
            lastTimestamp = nil
            displayLink?.isPaused = false
        }
    }

    func handleTick(_ link: CADisplayLink) {
        guard window != nil else {
            link.isPaused = true
            lastTimestamp = nil
            return
        }
        let dt = lastTimestamp.map { min(max(link.targetTimestamp - $0, 1.0 / 240.0), 0.05) } ?? (1.0 / 120.0)
        lastTimestamp = link.targetTimestamp

        let target = computeTargetPose(at: link.targetTimestamp, includesMicroFloat: true)
        if dragAngleDegrees != nil {
            currentAngle = target.angle
            currentLift = target.lift
        } else {
            let alphaAngle = 1.0 - exp(-dt * 11.5)
            let alphaLift = 1.0 - exp(-dt * 14.0)
            currentAngle += (target.angle - currentAngle) * alphaAngle
            currentLift += (target.lift - currentLift) * alphaLift
        }
        applyTransformPose()

        if !isPlaying, dragAngleDegrees == nil,
           abs(currentAngle - target.angle) < 0.02,
           abs(currentLift - target.lift) < 0.008 {
            currentAngle = target.angle
            currentLift = target.lift
            applyTransformPose()
            link.isPaused = true
            lastTimestamp = nil
        }
    }

    private func applyTransformPose() {
        let s = max(min(renderedSize.width, renderedSize.height), 1)
        let angle = currentAngle + (-3 - currentAngle) * parking, lift = max(currentLift, parking)
        let rad = CGFloat(angle * 0.72 * .pi / 180.0)
        let scale = CGFloat(1.0 + lift * 0.016)
        let drop = s * CGFloat(0.013 + lift * 0.022)

        armView.transform = CGAffineTransform(translationX: parallaxOffset.width, y: parallaxOffset.height)
            .rotated(by: rad)
            .scaledBy(x: scale, y: scale)
        shadowView.transform = CGAffineTransform(translationX: -drop * 0.72, y: drop).rotated(by: rad)
        shadowView.alpha = CGFloat(0.24 - lift * 0.08)
    }

    private func rebuildBitmapsAndLayout(stageSize: CGSize, isLight: Bool) {
        renderedSize = stageSize
        let s = min(stageSize.width, stageSize.height)
        let pivot = CGPoint(x: stageSize.width * pivotNormalized.x, y: stageSize.height * pivotNormalized.y)
        let baseW = s * 0.145
        let baseH = s * 0.260

        restView.bounds = CGRect(x: 0, y: 0, width: baseW, height: baseH)
        restView.center = CGPoint(x: pivot.x, y: pivot.y + baseH * 0.13)
        restView.layer.cornerRadius = baseW * 0.5
        restView.layer.cornerCurve = .continuous
        restView.backgroundColor = isLight
            ? UIColor(white: 0, alpha: 0.055)
            : UIColor(white: 1, alpha: 0.075)

        let borderFrame = CGRect(x: 0, y: 0, width: baseW, height: baseH)
        restBorder.frame = borderFrame
        restBorder.colors = [
            UIColor(white: 1, alpha: isLight ? 0.50 : 0.24).cgColor,
            UIColor(white: 1, alpha: 0.04).cgColor,
            UIColor(white: 0, alpha: isLight ? 0.08 : 0.24).cgColor
        ]
        let lw = max(0.8, s * 0.0026)
        restBorderMask.path = UIBezierPath(
            roundedRect: borderFrame.insetBy(dx: lw * 0.5, dy: lw * 0.5),
            cornerRadius: baseW * 0.5
        ).cgPath
        restBorderMask.lineWidth = lw
        restBorderMask.strokeColor = UIColor.white.cgColor

        // 只缓存旋转轴附近的唱臂和唱头，避免两张全舞台透明图占用原生分辨率的带宽。
        let rect = CGRect(x: pivot.x - s * 0.13, y: pivot.y - s * 0.10,
                          width: s * 0.21, height: s * 0.73).insetBy(dx: -4, dy: -4).integral
        let anchor = CGPoint(x: (pivot.x - rect.minX) / rect.width, y: (pivot.y - rect.minY) / rect.height)
        renderedScale = bitmapScale
        for view in [shadowView, armView] {
            let isShadow = view === shadowView
            view.layer.anchorPoint = anchor
            view.bounds = CGRect(origin: .zero, size: rect.size)
            view.layer.position = pivot
            let format = UIGraphicsImageRendererFormat()
            format.scale = isShadow ? min(2, renderedScale) : renderedScale
            format.opaque = false
            view.image = UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
                context.cgContext.translateBy(x: -rect.minX, y: -rect.minY)
                Self.drawTonearmCG(in: context.cgContext, side: s, pivot: pivot, isShadow: isShadow)
            }
        }
    }

    private static func drawTonearmCG(in cg: CGContext, side s: CGFloat, pivot: CGPoint, isShadow: Bool) {
        let space = CGColorSpaceCreateDeviceRGB()
        let rodEnd = CGPoint(x: pivot.x - s * 0.055, y: pivot.y + s * 0.495)
        let headEnd = CGPoint(x: rodEnd.x - s * 0.048, y: rodEnd.y + s * 0.082)

        if isShadow {
            cg.setStrokeColor(CGColor(gray: 0, alpha: 1))
            cg.setLineWidth(s * 0.024)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            cg.move(to: CGPoint(x: pivot.x, y: pivot.y - s * 0.05))
            cg.addLine(to: rodEnd)
            cg.addLine(to: headEnd)
            cg.strokePath()
            return
        }

        let weightRect = CGRect(x: pivot.x - s * 0.044, y: pivot.y - s * 0.078, width: s * 0.088, height: s * 0.056)
        fillRoundedGradient(cg: cg, space: space, rect: weightRect, radius: s * 0.012, grays: [0.23, 0.09, 0.16])

        let turretRect = CGRect(x: pivot.x - s * 0.054, y: pivot.y - s * 0.032, width: s * 0.108, height: s * 0.096)
        fillRoundedGradient(cg: cg, space: space, rect: turretRect, radius: s * 0.016, grays: [0.20, 0.07, 0.12])
        cg.addPath(UIBezierPath(roundedRect: turretRect, cornerRadius: s * 0.016).cgPath)
        cg.setStrokeColor(CGColor(gray: 1, alpha: 0.18))
        cg.setLineWidth(max(0.7, s * 0.002))
        cg.strokePath()

        let tubeStart = CGPoint(x: pivot.x, y: pivot.y + s * 0.02)
        let tubeW = max(3.2, s * 0.022)
        cg.setLineCap(.round)
        cg.setStrokeColor(CGColor(gray: 0.26, alpha: 1))
        cg.setLineWidth(tubeW)
        cg.move(to: tubeStart)
        cg.addLine(to: rodEnd)
        cg.strokePath()

        cg.setStrokeColor(CGColor(gray: 0.74, alpha: 1))
        cg.setLineWidth(tubeW * 0.72)
        cg.move(to: tubeStart)
        cg.addLine(to: rodEnd)
        cg.strokePath()

        cg.setStrokeColor(CGColor(gray: 1.0, alpha: 0.92))
        cg.setLineWidth(tubeW * 0.26)
        cg.move(to: CGPoint(x: tubeStart.x - tubeW * 0.14, y: tubeStart.y))
        cg.addLine(to: CGPoint(x: rodEnd.x - tubeW * 0.14, y: rodEnd.y))
        cg.strokePath()

        cg.setStrokeColor(CGColor(gray: 0.84, alpha: 1))
        cg.setLineWidth(max(1.2, s * 0.005))
        cg.move(to: CGPoint(x: rodEnd.x - s * 0.015, y: rodEnd.y + s * 0.025))
        cg.addQuadCurve(to: CGPoint(x: rodEnd.x + s * 0.026, y: rodEnd.y + s * 0.018),
                        control: CGPoint(x: rodEnd.x + s * 0.018, y: rodEnd.y + s * 0.034))
        cg.strokePath()

        cg.setLineCap(.butt)
        cg.setStrokeColor(CGColor(gray: 0.12, alpha: 1))
        cg.setLineWidth(max(5.0, s * 0.038))
        cg.move(to: CGPoint(x: rodEnd.x + s * 0.004, y: rodEnd.y - s * 0.006))
        cg.addLine(to: headEnd)
        cg.strokePath()

        cg.setLineCap(.round)
        cg.setStrokeColor(CGColor(gray: 1.0, alpha: 0.36))
        cg.setLineWidth(max(0.9, s * 0.003))
        cg.move(to: CGPoint(x: rodEnd.x - s * 0.012, y: rodEnd.y + s * 0.020))
        cg.addLine(to: CGPoint(x: headEnd.x + s * 0.008, y: headEnd.y - s * 0.014))
        cg.strokePath()
    }

    private static func fillRoundedGradient(cg: CGContext, space: CGColorSpace, rect: CGRect, radius: CGFloat, grays: [CGFloat]) {
        cg.saveGState()
        cg.addPath(UIBezierPath(roundedRect: rect, cornerRadius: radius).cgPath)
        cg.clip()
        let cols = grays.map { CGColor(gray: $0, alpha: 1) } as CFArray
        if let grad = CGGradient(colorsSpace: space, colors: cols, locations: nil) {
            cg.drawLinearGradient(
                grad,
                start: CGPoint(x: rect.minX, y: rect.minY),
                end: CGPoint(x: rect.maxX, y: rect.maxY),
                options: []
            )
        }
        cg.restoreGState()
    }
}
#endif
