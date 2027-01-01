@preconcurrency import Metal
import CoreGraphics
import Foundation
import PrimuseKit
import QuartzCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// 主线程只推进物理状态，由渲染队列合并待画帧、获取 drawable 并提交 GPU 命令。

struct VinylMetalDiscView: View {
    var style: VinylPressingStyle
    var seed: String
    var colors: VinylPressingColors
    var diameter: CGFloat
    var isSpinning: Bool
    var isPausedForSwitch = false
    var spinPeriod: Double = 20
    var bassProvider: (@MainActor () -> CGFloat)? = nil
    var fallbackBass: CGFloat = 0
    var specularShiftDegrees: Double = 0
    var specularShiftBox: VinylSpecularShiftBox? = nil
    var coverImage: CGImage? = nil
    var coverCacheKey: String = ""
    var rotatesCover = true
    var reduceMotion = false
    var stagePriority: VinylMetalStagePriority = .playerDeck

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let concrete = style.resolved(seed: seed)
        let phase = Float(VinylPressingStyle.phaseUnit(seed: seed))
        let colA = colors.primaryRGB(for: concrete, colorScheme: colorScheme)
        // 纹理盘用第二路颜色传递原始色，调色时保留颜料和贝母自身的色差。
        let colB: SIMD3<Float> = if concrete.turntableTextureName != nil,
                                   let hex = concrete.defaultTintHex, let rgb = UInt32(hex, radix: 16) {
            SIMD3(Float(rgb >> 16), Float((rgb >> 8) & 255), Float(rgb & 255)) / 255
        } else {
            VinylPressingColors.jewelRGB(colors.secondary, colorScheme: colorScheme, fallback: SIMD3(0.32, 0.50, 0.92))
        }

        VinylMetalRepresentable(
            modeIndex: concrete.metalShaderIndex,
            seedPhase: phase,
            colorA: colA,
            colorB: colB,
            wantsSpin: isSpinning && !isPausedForSwitch && !reduceMotion,
            spinPeriod: Float(max(1.2, spinPeriod)),
            bassProvider: bassProvider,
            fallbackBass: Float(fallbackBass),
            specularShiftRadians: Float(specularShiftDegrees * .pi / 180.0),
            specularShiftBox: specularShiftBox,
            coverImage: coverImage,
            coverCacheKey: coverCacheKey,
            rotatesCover: rotatesCover,
            reduceMotion: reduceMotion,
            stagePriority: stagePriority
        )
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}

#if os(macOS)
private final class VinylMetalHostView: NSView {
    weak var coordinator: VinylMetalCoordinator?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        configureTransparentMetalLayer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    override func makeBackingLayer() -> CALayer {
        let metal = CAMetalLayer()
        metal.isOpaque = false
        metal.backgroundColor = CGColor(gray: 0, alpha: 0)
        return metal
    }

    var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private func configureTransparentMetalLayer() {
        guard let metalLayer else { return }
        metalLayer.device = VinylMetalSharedAssets.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = false
        metalLayer.presentsWithTransaction = false
        metalLayer.backgroundColor = CGColor(gray: 0, alpha: 0)
        metalLayer.maximumDrawableCount = 3
        metalLayer.allowsNextDrawableTimeout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        coordinator?.hostWindowOrBoundsDidChange()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        coordinator?.hostWindowOrBoundsDidChange()
    }

    override func layout() {
        super.layout()
        coordinator?.hostWindowOrBoundsDidChange()
    }
}

private struct VinylMetalRepresentable: NSViewRepresentable {
    var modeIndex: Int
    var seedPhase: Float
    var colorA: SIMD3<Float>
    var colorB: SIMD3<Float>
    var wantsSpin: Bool
    var spinPeriod: Float
    var bassProvider: (@MainActor () -> CGFloat)?
    var fallbackBass: Float
    var specularShiftRadians: Float
    var specularShiftBox: VinylSpecularShiftBox?
    var coverImage: CGImage?
    var coverCacheKey: String
    var rotatesCover: Bool
    var reduceMotion: Bool
    var stagePriority: VinylMetalStagePriority

    func makeCoordinator() -> VinylMetalCoordinator { VinylMetalCoordinator() }

    func makeNSView(context: Context) -> VinylMetalHostView {
        let view = VinylMetalHostView(frame: .zero)
        context.coordinator.attach(to: view)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: VinylMetalHostView, context: Context) {
        context.coordinator.labelRotation = context.environment.immersiveVinylRotation
        context.coordinator.apply(
            modeIndex: modeIndex, seedPhase: seedPhase,
            colorA: colorA, colorB: colorB, wantsSpin: wantsSpin, spinPeriod: spinPeriod,
            bassProvider: bassProvider, fallbackBass: fallbackBass,
            specularShift: specularShiftRadians, specularShiftBox: specularShiftBox,
            cover: coverImage, coverKey: coverCacheKey, rotatesCover: rotatesCover,
            framesPerSecond: context.environment.immersiveVinylFramesPerSecond,
            reduceMotion: reduceMotion, stagePriority: stagePriority
        )
    }

    static func dismantleNSView(_ view: VinylMetalHostView, coordinator: VinylMetalCoordinator) {
        view.coordinator = nil
        coordinator.stop()
    }
}
#else
private final class VinylMetalHostView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    weak var coordinator: VinylMetalCoordinator?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        configureTransparentMetalLayer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private func configureTransparentMetalLayer() {
        guard let metalLayer else { return }
        metalLayer.device = VinylMetalSharedAssets.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = false
        metalLayer.presentsWithTransaction = false
        metalLayer.backgroundColor = CGColor(gray: 0, alpha: 0)
        metalLayer.maximumDrawableCount = 3
        metalLayer.allowsNextDrawableTimeout = true
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        coordinator?.hostWindowOrBoundsDidChange()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        coordinator?.hostWindowOrBoundsDidChange()
    }
}

private struct VinylMetalRepresentable: UIViewRepresentable {
    var modeIndex: Int
    var seedPhase: Float
    var colorA: SIMD3<Float>
    var colorB: SIMD3<Float>
    var wantsSpin: Bool
    var spinPeriod: Float
    var bassProvider: (@MainActor () -> CGFloat)?
    var fallbackBass: Float
    var specularShiftRadians: Float
    var specularShiftBox: VinylSpecularShiftBox?
    var coverImage: CGImage?
    var coverCacheKey: String
    var rotatesCover: Bool
    var reduceMotion: Bool
    var stagePriority: VinylMetalStagePriority

    func makeCoordinator() -> VinylMetalCoordinator { VinylMetalCoordinator() }

    func makeUIView(context: Context) -> VinylMetalHostView {
        let view = VinylMetalHostView(frame: .zero)
        context.coordinator.attach(to: view)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: VinylMetalHostView, context: Context) {
        context.coordinator.labelRotation = context.environment.immersiveVinylRotation; context.environment.immersiveVinylRotation?.attach(surface: view)
        context.coordinator.apply(
            modeIndex: modeIndex, seedPhase: seedPhase,
            colorA: colorA, colorB: colorB, wantsSpin: wantsSpin, spinPeriod: spinPeriod,
            bassProvider: bassProvider, fallbackBass: fallbackBass,
            specularShift: specularShiftRadians, specularShiftBox: specularShiftBox,
            cover: coverImage, coverKey: coverCacheKey, rotatesCover: rotatesCover,
            framesPerSecond: context.environment.immersiveVinylFramesPerSecond,
            reduceMotion: reduceMotion, stagePriority: stagePriority
        )
    }

    static func dismantleUIView(_ view: VinylMetalHostView, coordinator: VinylMetalCoordinator) {
        view.coordinator = nil
        coordinator.stop()
    }
}
#endif

// MARK: - 前台 GPU 渲染屏障与独立 `.userInteractive` 单槽合并队列

private final class VinylMetalForegroundGate: @unchecked Sendable {
    static let shared = VinylMetalForegroundGate()

    private let renderLock = NSLock()
    private var isPausedForBackground = false
    private var observersInstalled = false

    private init() {}

    @MainActor
    func ensureInstalled() {
        #if !os(macOS)
        guard !observersInstalled else { return }
        observersInstalled = true
        isPausedForBackground = UIApplication.shared.applicationState == .background
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.setPaused(true)
            }
        }
        _ = center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setPaused(false)
        }
        #endif
    }

    private func setPaused(_ paused: Bool) {
        renderLock.withLock {
            isPausedForBackground = paused
        }
    }

    func withRenderPermit<T>(_ body: () -> T?) -> T? {
        renderLock.withLock {
            guard !isPausedForBackground else { return nil }
            return body()
        }
    }
}

private struct VinylRenderJob: @unchecked Sendable {
    let layer: CAMetalLayer
    let assets: VinylMetalSharedAssets
    let uniforms: VinylUniforms
    let texture: MTLTexture
}

private final class VinylFrameRenderSlot: @unchecked Sendable {
    private let renderQueue = DispatchQueue(
        label: "com.welape.primuse.vinyl-metal-slot",
        qos: .userInteractive
    )

    private let lock = NSLock()
    private var pending: VinylRenderJob?
    private var isDraining = false
    private var isCancelled = false
    #if !os(tvOS)
    private var material = TurntableMaterial()
    #endif

    func submit(_ job: VinylRenderJob) {
        let shouldSchedule: Bool = lock.withLock {
            guard !isCancelled else { return false }
            pending = job
            guard !isDraining else { return false }
            isDraining = true
            return true
        }
        guard shouldSchedule else { return }
        renderQueue.async { [weak self] in
            self?.drain()
        }
    }

    func cancel() {
        lock.withLock {
            isCancelled = true
            pending = nil
        }
    }

    private func drain() {
        while true {
            let nextJob: VinylRenderJob? = lock.withLock {
                guard !isCancelled, let job = pending else {
                    isDraining = false
                    return nil
                }
                pending = nil
                return job
            }
            guard let job = nextJob else { return }
            #if !os(tvOS)
            material.prepare(mode: Int(job.uniforms.params1.x), device: job.assets.queue.device)
            #endif
            _ = VinylMetalForegroundGate.shared.withRenderPermit {
                autoreleasepool {
                    guard let drawable = job.layer.nextDrawable() else { return }
                    encode(drawable: drawable, job: job)
                }
            }
        }
    }

    private func encode(drawable: CAMetalDrawable, job: VinylRenderJob) {
        guard let cmd = job.assets.queue.makeCommandBuffer() else { return }
        #if !os(tvOS)
        material.generateMipmapsIfNeeded(in: cmd)
        #endif
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        var uniforms = job.uniforms
        enc.setRenderPipelineState(job.assets.pipeline)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<VinylUniforms>.stride, index: 0)
        enc.setFragmentTexture(job.texture, index: 0)
        #if !os(tvOS)
        enc.setFragmentTexture(material.texture ?? job.assets.blankTexture, index: 1)
        #endif
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }
}

@MainActor
private final class VinylDisplayLinkProxy: NSObject {
    weak var owner: VinylMetalCoordinator?
    init(_ owner: VinylMetalCoordinator) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) { owner?.handleDisplayLinkTick(link) }
}

@MainActor
final class VinylMetalCoordinator {
    private var assets: VinylMetalSharedAssets?
    private var setupTask: Task<Void, Never>?
    private var uploadTask: Task<Void, Never>?
    private weak var hostView: VinylMetalHostView?
    private var displayLink: CADisplayLink?
    private var framesPerSecond: Int?
    private var linkProxy: VinylDisplayLinkProxy?
    private var renderSlot = VinylFrameRenderSlot()
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var isAppActive = true

    private var modeIndex: Int = 1
    private var seedPhase: Float = 0
    private var colorA = SIMD3<Float>(0.49, 0.30, 0.85)
    private var colorB = SIMD3<Float>(0.32, 0.50, 0.92)
    private var spinRequested = false
    private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    private var wantsSpin: Bool { spinRequested && !lowPower }
    private var spinPeriod: Float = 20
    private var bassProvider: (@MainActor () -> CGFloat)?
    private var fallbackBass: Float = 0
    private var specularShift: Float = 0
    private weak var specularShiftBox: VinylSpecularShiftBox?
    private var rotatesCover = true
    private var reduceMotion = false
    private var stagePriority: VinylMetalStagePriority = .playerDeck

    private var currentCover: CGImage?
    private var currentCoverKey: String = ""
    private var coverTexture: MTLTexture?
    private var extractedPrimary: SIMD3<Float>?
    private var extractedSecondary: SIMD3<Float>?

    private var rotationRadians: Double = 0
    fileprivate weak var labelRotation: ImmersiveVinylRotation?
    private var fluidTime: Double = 0
    private var waveBass: Float = 0
    private var usesTurntableTint: Bool { modeIndex >= VinylPressingStyle.moonPearl.metalShaderIndex }
    private var spinVelocity: Double = 0
    private var sloshResidue: Double = 0
    private var lastTargetTimestamp: Double?
    private var lastDrawablePixelSide: Int = 0
    private var liquidSim = LiquidVinylSimulation()
    private var liquidFrame = LiquidVinylFrameState.idle

    fileprivate func attach(to view: VinylMetalHostView) {
        VinylMetalForegroundGate.shared.ensureInstalled()
        hostView = view
        view.coordinator = self
        installAppObserversIfNeeded()

        if let warm = VinylMetalSharedAssets.warmShared() {
            self.assets = warm
        } else {
            setupTask = Task { [weak self] in
                let loaded = await VinylMetalSharedAssets.shared()
                guard !Task.isCancelled, let self else { return }
                self.assets = loaded
                if let img = self.currentCover, self.coverTexture == nil {
                    self.resolveOrUploadCover(img, key: self.currentCoverKey)
                }
                self.syncDisplayLinkState()
                self.submitCurrentFrameIfPaused()
            }
        }
    }

    private func installAppObserversIfNeeded() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                    self.hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                    if let link = self.displayLink { self.configureRate(link) }
                    self.syncDisplayLinkState()
                    self.submitCurrentFrameIfPaused()
                }
            })
        }
        #if !os(macOS)
        isAppActive = UIApplication.shared.applicationState != .background
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isAppActive = false
                    self?.uploadTask?.cancel()
                    self?.syncDisplayLinkState()
                }
            })
        }
        lifecycleObservers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isAppActive = true
                if let img = self.currentCover, self.coverTexture == nil {
                    self.resolveOrUploadCover(img, key: self.currentCoverKey)
                }
                self.syncDisplayLinkState()
                self.submitCurrentFrameIfPaused()
            }
        })
        #endif
    }

    fileprivate func stop() {
        VinylMotionSensor.shared.setSubscribed(false, for: self)
        VinylMetalStageArbiter.shared.unregister(coordinator: self)
        setupTask?.cancel()
        uploadTask?.cancel()
        renderSlot.cancel()
        displayLink?.invalidate()
        displayLink = nil
        linkProxy = nil
        for token in lifecycleObservers {
            NotificationCenter.default.removeObserver(token)
        }
        lifecycleObservers.removeAll()
    }

    fileprivate func hostWindowOrBoundsDidChange() {
        let resized = updateDrawableSizeIfNeeded()
        syncDisplayLinkState()
        if resized || displayLink?.isPaused != false {
            submitCurrentFrameIfPaused()
        }
    }

    @discardableResult
    private func updateDrawableSizeIfNeeded() -> Bool {
        guard let view = hostView, let metalLayer = view.metalLayer else { return false }
        let localSide = max(view.bounds.width, view.bounds.height)
        guard localSide > 2 else { return false }
        #if os(macOS)
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        #else
        let scale = view.window?.windowScene?.screen.scale ?? view.traitCollection.displayScale
        #endif
        let pixelSide = Int(labelRotation?.resolutionBoost ?? 1) * VinylRenderPolicy.drawableSide(
            points: localSide, scale: scale, liquid: modeIndex == VinylPressingStyle.liquidCore.metalShaderIndex,
            preview: stagePriority == .settingsPreview, constrained: lowPower || hot
        )
        guard pixelSide > 0 else { return false }
        if metalLayer.contentsScale != scale { metalLayer.contentsScale = scale }
        guard pixelSide != lastDrawablePixelSide else { return false }
        lastDrawablePixelSide = pixelSide
        metalLayer.drawableSize = CGSize(width: pixelSide, height: pixelSide)
        return true
    }

    private var isHostVisibleInWindow: Bool {
        guard isAppActive, let view = hostView, view.window != nil, !view.isHidden else { return false }
        #if os(macOS)
        return view.alphaValue > 0.01 && view.bounds.width > 2 && view.bounds.height > 2
        #else
        return view.alpha > 0.01 && view.bounds.width > 2 && view.bounds.height > 2
        #endif
    }

    private func ensureDisplayLink() -> CADisplayLink? {
        if let displayLink { return displayLink }
        let proxy = VinylDisplayLinkProxy(self)
        #if os(macOS)
        let screen = hostView?.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let link = (hostView?.displayLink(target: proxy, selector: #selector(VinylDisplayLinkProxy.tick(_:)))
            ?? screen?.displayLink(target: proxy, selector: #selector(VinylDisplayLinkProxy.tick(_:)))) else {
            return nil
        }
        #else
        let link = CADisplayLink(target: proxy, selector: #selector(VinylDisplayLinkProxy.tick(_:)))
        #endif
        configureRate(link)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.linkProxy = proxy
        self.displayLink = link
        return link
    }

    private func configureRate(_ link: CADisplayLink) {
        #if os(macOS)
        let maximum = ImmersiveDisplayRefresh.maximumFramesPerSecond
        #else
        let maximum = hostView?.window?.windowScene?.screen.maximumFramesPerSecond ?? ImmersiveDisplayRefresh.maximumFramesPerSecond
        #endif
        let requested = framesPerSecond ?? max(maximum, 60)
        let rate = Float(lowPower || hot ? min(60, requested) : requested)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
    }

    func stageArbitrationDidChange() {
        syncDisplayLinkState()
    }

    func motionSensorDidWake() {
        if modeIndex == 5 {
            sloshResidue = max(sloshResidue, 0.65)
        }
        syncDisplayLinkState()
    }

    private func syncDisplayLinkState() {
        _ = updateDrawableSizeIfNeeded()
        let eligibleForMotion = isHostVisibleInWindow && assets != nil && !reduceMotion
        VinylMotionSensor.shared.setSubscribed(eligibleForMotion && !usesTurntableTint, for: self)
        let hasLiquidSettle = (modeIndex == 5) && sloshResidue > 0.008
        let hasTiltActivity = !usesTurntableTint && VinylMotionSensor.shared.isMotionAwake
        let wantsActive = eligibleForMotion
            && (wantsSpin || spinVelocity > 0.004 || hasLiquidSettle || hasTiltActivity)
        VinylMetalStageArbiter.shared.update(
            coordinator: self,
            priority: stagePriority,
            isActive: wantsActive
        )
        let shouldAnimate = wantsActive
            && VinylMetalStageArbiter.shared.permitsAnimation(for: self, priority: stagePriority)
        if !shouldAnimate {
            displayLink?.isPaused = true
            lastTargetTimestamp = nil
            return
        }
        guard let link = ensureDisplayLink() else { return }
        if link.isPaused {
            lastTargetTimestamp = nil
            link.isPaused = false
        }
    }

    fileprivate func apply(
        modeIndex: Int,
        seedPhase: Float,
        colorA: SIMD3<Float>,
        colorB: SIMD3<Float>,
        wantsSpin: Bool,
        spinPeriod: Float,
        bassProvider: (@MainActor () -> CGFloat)?,
        fallbackBass: Float,
        specularShift: Float,
        specularShiftBox: VinylSpecularShiftBox?,
        cover: CGImage?,
        coverKey: String,
        rotatesCover: Bool,
        framesPerSecond: Int?,
        reduceMotion: Bool,
        stagePriority: VinylMetalStagePriority
    ) {
        let switchedToLiquid = (self.modeIndex != modeIndex) && (modeIndex == 5)
        let seedChanged = abs(self.seedPhase - seedPhase) > 0.0001
        var needsStaticRedraw = (self.modeIndex != modeIndex)
            || (specularShiftBox == nil && abs(self.specularShift - specularShift) > 0.0005)
            || seedChanged
            || (self.colorA != colorA)
            || (self.colorB != colorB)
            || (self.rotatesCover != rotatesCover)
        self.modeIndex = modeIndex
        self.seedPhase = seedPhase
        self.colorA = colorA
        self.colorB = colorB
        self.spinPeriod = spinPeriod
        self.bassProvider = bassProvider
        self.fallbackBass = fallbackBass
        self.specularShift = specularShift
        self.specularShiftBox = specularShiftBox
        self.rotatesCover = rotatesCover
        self.reduceMotion = reduceMotion
        self.stagePriority = stagePriority
        if self.framesPerSecond != framesPerSecond {
            self.framesPerSecond = framesPerSecond
            if let displayLink { configureRate(displayLink) }
        }

        if switchedToLiquid || seedChanged {
            liquidSim.reseed()
            let omega = max((.pi * 2.0) / Double(max(1.2, spinPeriod)), 0.85)
            let sensor = VinylMotionSensor.shared
            liquidFrame = liquidSim.step(
                dt: 1.0 / 120.0,
                spinVelocity: spinVelocity,
                spinOmega: omega,
                rawBass: fallbackBass,
                gravityScreen: sensor.gravityScreen,
                gravityZ: sensor.gravityZ,
                userAccelScreen: sensor.userAccelScreen
            )
        }

        let baseKey = coverKey.isEmpty ? (cover.map { String(UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque())) } ?? "") : coverKey
        let effectiveKey = fullFace ? "full-disc|" + baseKey : baseKey

        if cover !== currentCover || effectiveKey != currentCoverKey {
            uploadTask?.cancel()
            currentCover = cover
            currentCoverKey = effectiveKey
            coverTexture = nil
            extractedPrimary = nil
            extractedSecondary = nil
            needsStaticRedraw = true
            if let cover {
                resolveOrUploadCover(cover, key: effectiveKey)
            }
        }

        if spinRequested != wantsSpin {
            spinRequested = wantsSpin
            needsStaticRedraw = true
        }
        syncDisplayLinkState()
        if needsStaticRedraw {
            submitCurrentFrameIfPaused()
        }
    }

    private var fullFace: Bool { modeIndex == VinylPressingStyle.pictureDisc.metalShaderIndex }

    private func resolveOrUploadCover(_ image: CGImage, key: String) {
        guard let assets else { return }
        uploadTask?.cancel()

        if !key.isEmpty, let cached = assets.cachedCover(forKey: key) {
            self.coverTexture = cached.texture
            self.extractedPrimary = cached.primary
            self.extractedSecondary = cached.secondary
            submitCurrentFrameIfPaused()
            return
        }

        guard isAppActive else { return }
        uploadTask = Task { [weak self, fullFace] in
            let prepared = await VinylMetalSharedAssets.prepareCoverPixels(image, fullFace: fullFace)
            guard !Task.isCancelled, let self, let prepared, self.isAppActive,
                  self.currentCoverKey == key, self.currentCover === image else { return }
            guard let uploaded = VinylMetalForegroundGate.shared.withRenderPermit({
                assets.uploadPreparedCover(prepared, cacheKey: key)
            }) else { return }
            self.coverTexture = uploaded.texture
            self.extractedPrimary = uploaded.primary
            self.extractedSecondary = uploaded.secondary
            self.submitCurrentFrameIfPaused()
        }
    }

    fileprivate func handleDisplayLinkTick(_ link: CADisplayLink) {
        guard isHostVisibleInWindow else {
            link.isPaused = true
            lastTargetTimestamp = nil
            return
        }
        advanceSimulation(targetTimestamp: link.targetTimestamp)
        submitCurrentFrame()
    }

    private func submitCurrentFrameIfPaused() {
        guard displayLink?.isPaused != false else { return }
        submitCurrentFrame()
    }

    private func submitCurrentFrame() {
        guard isHostVisibleInWindow,
              lastDrawablePixelSide > 2,
              let metalLayer = hostView?.metalLayer,
              let job = makeRenderJob(layer: metalLayer) else { return }
        renderSlot.submit(job)
    }

    private func advanceSimulation(targetTimestamp: Double) {
        guard !reduceMotion else { return }
        let dt: Double = if let last = lastTargetTimestamp {
            min(max(targetTimestamp - last, 1.0 / 240.0), 0.05)
        } else {
            1.0 / 120.0
        }
        lastTargetTimestamp = targetTimestamp

        if wantsSpin {
            spinVelocity = min(1.0, spinVelocity + dt / TurntableChoreographyPolicy.spinUpDuration)
            if modeIndex == 5 { sloshResidue = 1.0 }
        } else {
            spinVelocity = max(0.0, spinVelocity - dt / TurntableChoreographyPolicy.spinDownDuration)
            sloshResidue = max(0.0, sloshResidue - dt * 0.65)
        }

        let sensor = VinylMotionSensor.shared
        let omega = (.pi * 2.0) / Double(max(1.2, spinPeriod))
        if spinVelocity > 0.001 {
            rotationRadians = (rotationRadians + dt * omega * spinVelocity)
                .truncatingRemainder(dividingBy: .pi * 200.0)
            labelRotation?.radians = rotationRadians
            fluidTime += dt * (0.30 + 0.42 * spinVelocity)
        } else if (modeIndex == 5 && sloshResidue > 0.008) || (!usesTurntableTint && sensor.isMotionAwake) {
            spinVelocity = 0
            fluidTime += dt * (0.24 + 0.32 * max(sloshResidue, 0.35))
        } else if !wantsSpin {
            spinVelocity = 0
            sloshResidue = 0
            lastTargetTimestamp = nil
            syncDisplayLinkState()
        }

        if modeIndex == VinylPressingStyle.tidalWave.metalShaderIndex {
            let target = wantsSpin ? Float(bassProvider?() ?? CGFloat(fallbackBass)) : 0
            waveBass += (target - waveBass) * Float(1 - exp(-dt * (target > waveBass ? 26 : 9)))
        } else if modeIndex == 5 {
            let rawBass = min(max(bassProvider.map { Float($0()) } ?? fallbackBass, 0), 1)
            liquidFrame = liquidSim.step(
                dt: dt,
                spinVelocity: spinVelocity,
                spinOmega: max(omega, 0.85),
                rawBass: rawBass,
                gravityScreen: sensor.gravityScreen,
                gravityZ: sensor.gravityZ,
                userAccelScreen: sensor.userAccelScreen
            )
        }
    }

    private func makeRenderJob(layer: CAMetalLayer) -> VinylRenderJob? {
        guard let assets else { return nil }
        let sensorTilt = VinylMotionSensor.shared.tiltSpecularRadians
        let liveSpecShift = if let box = specularShiftBox {
            box.radians + sensorTilt * 0.45
        } else {
            specularShift + sensorTilt
        }
        let liveBass: Float = if modeIndex == 5 {
            liquidFrame.smoothedBass
        } else if usesTurntableTint {
            waveBass
        } else {
            min(max(bassProvider.map { Float($0()) } ?? fallbackBass, 0), 1)
        }
        let cA = usesTurntableTint ? colorA : extractedPrimary ?? colorA
        let cB = modeIndex >= VinylPressingStyle.celadonInk.metalShaderIndex ? colorB : extractedSecondary ?? colorB
        let rot = Float(rotationRadians)
        let t = Float(fluidTime)
        let vel = Float(spinVelocity)
        let phaseRad = seedPhase * 6.2831853
        let baseLight = -0.72 + liveSpecShift
        let drops = liquidFrame.droplets

        let uniforms = VinylUniforms(
            params0: SIMD4<Float>(rot, t, vel, liveSpecShift),
            params1: SIMD4<Float>(Float(modeIndex), phaseRad, liveBass, VinylPressingStyle.coverUniformFlag(hasCover: coverTexture != nil, rotatesCover: rotatesCover)),
            rotAndLight: SIMD4<Float>(cosf(rot), sinf(rot), cosf(baseLight), sinf(baseLight)),
            colorA: SIMD4<Float>(cA, 1),
            colorB: SIMD4<Float>(cB, 1),
            liquidAxes: liquidFrame.axes,
            liquidWave: liquidFrame.wave,
            liquidPhases: liquidFrame.phases,
            drop0: drops.d0, drop1: drops.d1, drop2: drops.d2, drop3: drops.d3,
            drop4: drops.d4, drop5: drops.d5, drop6: drops.d6, drop7: drops.d7
        )
        return VinylRenderJob(
            layer: layer,
            assets: assets,
            uniforms: uniforms,
            texture: coverTexture ?? assets.blankTexture
        )
    }
}

nonisolated final class VinylMetalSharedAssets: @unchecked Sendable {
    struct PreparedCoverPixels: Sendable {
        let side: Int
        let bytes: Data
        let primary: SIMD3<Float>?
        let secondary: SIMD3<Float>?
    }

    struct UploadedCover: @unchecked Sendable {
        let texture: MTLTexture
        let primary: SIMD3<Float>?
        let secondary: SIMD3<Float>?
    }

    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var warmBox: VinylMetalSharedAssets?
    private static let sharedTask: Task<VinylMetalSharedAssets?, Never> = Task.detached(priority: .userInitiated) {
        guard let dev = device else { return nil }
        let built = VinylMetalSharedAssets(device: dev)
        cacheLock.withLock { warmBox = built }
        return built
    }

    static func warmShared() -> VinylMetalSharedAssets? {
        cacheLock.withLock { warmBox }
    }

    static func shared() async -> VinylMetalSharedAssets? {
        if let warm = warmShared() { return warm }
        return await sharedTask.value
    }

    let pipeline: MTLRenderPipelineState
    let queue: MTLCommandQueue
    let blankTexture: MTLTexture

    private let textureCacheLock = NSLock()
    private var coverCache: [String: UploadedCover] = [:] // crash-pattern: allow library-dict-property bounded 12-entry LRU cover MTLTexture cache
    private var coverLRUOrder: [String] = []
    private static let maxCachedPixels = 12 * 512 * 512

    private init?(device: MTLDevice) {
        do {
            let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vinylQuadVertex")
            desc.fragmentFunction = lib.makeFunction(name: "vinylOpticalFragment")
            let att = desc.colorAttachments[0]!
            att.pixelFormat = .bgra8Unorm
            att.isBlendingEnabled = true
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            plog("VinylMetal pipeline error: \(error)")
            return nil
        }
        let blankDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        guard let q = device.makeCommandQueue(),
              let blank = device.makeTexture(descriptor: blankDesc) else { return nil }
        self.queue = q
        self.blankTexture = blank
    }

    func cachedCover(forKey key: String) -> UploadedCover? {
        guard !key.isEmpty else { return nil }
        return textureCacheLock.withLock {
            guard let hit = coverCache[key] else { return nil }
            if let idx = coverLRUOrder.firstIndex(of: key) { coverLRUOrder.remove(at: idx) }
            coverLRUOrder.append(key)
            return hit
        }
    }

    private func storeCachedCover(_ uploaded: UploadedCover, forKey key: String) {
        guard !key.isEmpty else { return }
        textureCacheLock.withLock {
            coverCache[key] = uploaded
            if let idx = coverLRUOrder.firstIndex(of: key) { coverLRUOrder.remove(at: idx) }
            coverLRUOrder.append(key)
            var pixels = coverCache.values.reduce(0) { $0 + $1.texture.width * $1.texture.height }
            while coverLRUOrder.count > 12 || pixels > Self.maxCachedPixels {
                let evicted = coverLRUOrder.removeFirst()
                if let old = coverCache.removeValue(forKey: evicted) { pixels -= old.texture.width * old.texture.height }
            }
        }
    }

    /// 后台纯 CPU 光栅化与宝石色提取，绝不在后台线程创建或提交 `MTLCommandBuffer`。
    @concurrent static func prepareCoverPixels(_ image: CGImage, fullFace: Bool) async -> PreparedCoverPixels? {
        let side = VinylRenderPolicy.coverSide(width: image.width, height: image.height, fullFace: fullFace)
        guard !Task.isCancelled, side > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var data = Data(count: side * side * 4)
        var extracted: (SIMD3<Float>?, SIMD3<Float>?) = (nil, nil)
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: space,
                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            let factor = CGFloat(side) / CGFloat(min(image.width, image.height))
            let w = CGFloat(image.width) * factor
            let h = CGFloat(image.height) * factor
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: (CGFloat(side) - w) * 0.5, y: (CGFloat(side) - h) * 0.5, width: w, height: h))
            extracted = VinylPressingColors.sampleJewelPalette(
                pixels: base.assumingMemoryBound(to: UInt8.self),
                side: side
            )
            return true
        }
        guard ok, !Task.isCancelled else { return nil }
        return PreparedCoverPixels(side: side, bytes: data, primary: extracted.0, secondary: extracted.1)
    }

    func uploadPreparedCover(_ prepared: PreparedCoverPixels, cacheKey: String) -> UploadedCover? {
        if let hit = cachedCover(forKey: cacheKey) { return hit }
        let side = prepared.side
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: side, height: side, mipmapped: true)
        texDesc.storageMode = .shared
        texDesc.usage = .shaderRead
        guard let tex = queue.device.makeTexture(descriptor: texDesc),
              let cmd = queue.makeCommandBuffer(),
              let blit = cmd.makeBlitCommandEncoder() else { return nil }
        prepared.bytes.withUnsafeBytes { raw in
            guard let pixels = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: pixels, bytesPerRow: side * 4)
        }
        blit.generateMipmaps(for: tex)
        blit.endEncoding()
        cmd.commit()
        let uploaded = UploadedCover(texture: tex, primary: prepared.primary, secondary: prepared.secondary)
        storeCachedCover(uploaded, forKey: cacheKey)
        return uploaded
    }
}
