#if os(iOS)
import Metal
import PrimuseKit
import QuartzCore
import UIKit

/// 帧率浮层的上屏探针：浮层角上一块 2×2 像素、透明的 Metal 图层，在独立线程上每次刷新交一张图，
/// 系统报回每张图真正上屏的时刻，用来单量系统合成画面那一侧（模糊、阴影、遮罩太重）漏掉的刷新。
final class FrameRateGlassProbe: NSObject, @unchecked Sendable {
    let view: UIView
    private let layer: CAMetalLayer
    private let queue: MTLCommandQueue
    /// 同步后台暂停屏障与探针线程的 Metal 提交：锁序恒为 `renderLock` 在 `lock` 之外。
    private let renderLock = NSLock()
    private let lock = NSLock()
    private var cadence = OnGlassCadence()
    private var pending: [FrameDeliveryLedger.Event] = []
    private var paused = false
    private var needsReset = false
    private var displayLink: CADisplayLink?
    private var runLoop: CFRunLoop?
    #if DEBUG
    private var debugStats = (reported: 0, dropped: 0, ownSkips: 0, minLatency: Double.infinity, maxLatency: 0.0, gaps: [Int: Int]())
    private var debugLastPresented = 0.0
    #endif
    private var thread: Thread?
    private var lastTickTimestamp: CFTimeInterval?
    private var lastTickWaitedForDrawable = false

    @MainActor
    init?(screenMaximum: Int, initiallyPaused: Bool = false) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        let view = FrameRateProbeView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        guard let layer = view.layer as? CAMetalLayer else { return nil }
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.contentsScale = 1
        layer.drawableSize = CGSize(width: 2, height: 2)
        layer.maximumDrawableCount = 3
        self.view = view
        self.layer = layer
        self.queue = queue
        self.paused = initiallyPaused
        super.init()
        start(screenMaximum: screenMaximum)
    }

    private func start(screenMaximum: Int) {
        let target = Target(self)
        let rate = Float(max(screenMaximum, 60))
        let thread = Thread { [weak self] in
            let currentLoop = CFRunLoopGetCurrent()
            let link = CADisplayLink(target: target, selector: #selector(Target.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
            let isInitiallyPaused: Bool = self?.lock.withLock {
                self?.displayLink = link
                self?.runLoop = currentLoop
                return self?.paused ?? true
            } ?? true
            link.isPaused = isInitiallyPaused
            link.add(to: .current, forMode: .default)
            while !Thread.current.isCancelled {
                let wait: TimeInterval = self?.lock.withLock { (self?.paused ?? true) ? 60.0 : 0.25 } ?? 0.25
                autoreleasepool { _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: wait)) }
            }
            self?.lock.withLock {
                if self?.displayLink === link { self?.displayLink = nil }
                if self?.runLoop === currentLoop { self?.runLoop = nil }
            }
            link.invalidate()
        }
        thread.name = "com.welape.primuse.frame-rate-probe"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
    }

    func stop() {
        let loop: CFRunLoop? = renderLock.withLock {
            lock.withLock {
                self.paused = true
                self.displayLink?.isPaused = true
                return self.runLoop
            }
        }
        thread?.cancel()
        if let loop { CFRunLoopStop(loop) }
        thread = nil
    }

    func setPaused(_ paused: Bool) {
        if paused {
            // 同步等待探针线程上已在执行中的 Metal 提交结束，再返回给退后台路径。
            renderLock.withLock {
                lock.withLock {
                    self.paused = true
                    self.displayLink?.isPaused = true
                }
            }
        } else {
            let loop: CFRunLoop? = lock.withLock {
                self.paused = false
                self.needsReset = true
                self.displayLink?.isPaused = false
                return self.runLoop
            }
            if let loop { CFRunLoopStop(loop) }
        }
    }

    var isDisplayLinkPausedForTesting: Bool {
        lock.withLock { displayLink?.isPaused ?? paused }
    }

    func drain() -> (events: [FrameDeliveryLedger.Event], reported: Int, unreported: Int) {
        lock.withLock {
            defer { pending.removeAll(keepingCapacity: true) }
            return (pending, cadence.reportedFrames, cadence.unreportedFrames)
        }
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let interval = link.targetTimestamp - link.timestamp
        guard interval > 0.001, interval < 0.25 else { return }
        renderLock.lock()
        defer { renderLock.unlock() }
        let reset: Bool? = lock.withLock {
            guard !paused else {
                link.isPaused = true
                return nil
            }
            defer { needsReset = false }
            return needsReset
        }
        guard let reset else {
            lastTickTimestamp = nil
            return
        }
        if reset {
            lock.withLock { cadence.reset() }
            lastTickTimestamp = nil
        }
        let ownSkips = lastTickTimestamp.map { last in
            lastTickWaitedForDrawable ? 0 : max(0, Int(((link.timestamp - last) / interval).rounded()) - 1)
        } ?? 0
        lastTickTimestamp = link.timestamp
        let target = link.targetTimestamp
        autoreleasepool {
            let asked = CACurrentMediaTime()
            let drawable = layer.nextDrawable()
            lastTickWaitedForDrawable = drawable == nil || CACurrentMediaTime() - asked > interval / 2
            guard let drawable, let buffer = queue.makeCommandBuffer() else { return }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store
            buffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
            #if targetEnvironment(simulator)
            presented(target: target, at: 0, interval: interval, ownSkips: ownSkips)
            #else
            drawable.addPresentedHandler { [weak self] drawable in
                self?.presented(target: target, at: drawable.presentedTime, interval: interval, ownSkips: ownSkips)
            }
            #endif
            buffer.present(drawable)
            buffer.commit()
        }
    }

    private func presented(target: CFTimeInterval, at time: CFTimeInterval, interval: Double, ownSkips: Int) {
        lock.withLock {
            let missed = cadence.record(presented: time, interval: interval, ownSkips: ownSkips)
            #if DEBUG
            if time > 0 {
                debugStats.reported += 1
                debugStats.minLatency = min(debugStats.minLatency, time - target)
                debugStats.maxLatency = max(debugStats.maxLatency, time - target)
                if debugLastPresented > 0 {
                    let gap = Int(((time - debugLastPresented) / interval).rounded())
                    debugStats.gaps[min(gap, 9), default: 0] += 1
                }
                debugLastPresented = time
            } else {
                debugStats.dropped += 1
            }
            debugStats.ownSkips += ownSkips
            #endif
            if missed > 0 {
                pending.append(.init(time: time, missed: missed, interval: interval, cause: .render))
            }
        }
    }

    #if DEBUG
    func debugTakeStats() -> String {
        lock.withLock {
            defer { debugStats = (0, 0, 0, .infinity, 0, [:]) }
            let gaps = debugStats.gaps.keys.sorted().map { "\($0):\(debugStats.gaps[$0] ?? 0)" }.joined(separator: " ")
            return String(
                format: "reported %d dropped %d own-skips %d latency %.1f…%.1fms gaps(refreshes:count) %@",
                debugStats.reported, debugStats.dropped, debugStats.ownSkips,
                debugStats.minLatency.isFinite ? debugStats.minLatency * 1000 : 0, debugStats.maxLatency * 1000, gaps
            )
        }
    }
    #endif

    private final class Target: NSObject, @unchecked Sendable {
        weak var owner: FrameRateGlassProbe?
        init(_ owner: FrameRateGlassProbe) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) { owner?.tick(link) }
    }
}

private final class FrameRateProbeView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
}
#endif
