#if os(iOS)
@preconcurrency import MetalKit
import CoreText
import SwiftUI
import PrimuseKit

struct GramophoneCanvas: UIViewRepresentable {
    let hinge: CGFloat
    let safeTop: CGFloat
    let safeBottom: CGFloat
    let degrees: Float
    let viewpoint: SIMD2<Float>
    let disc: Int
    let discSeedPhase: Float
    let evolution: Double
    let spinning: Bool
    var isVisible: Bool = true
    let cover: CGImage?
    let failed: () -> Void
    var engravingText: String? = nil

    func makeCoordinator() -> GramophoneRenderer { GramophoneRenderer() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.isOpaque = false
        view.backgroundColor = .clear
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.sampleCount = view.device?.supportsTextureSampleCount(4) == true ? 4 : 1
        view.contentScaleFactor = min(UIScreen.main.scale, 2.2)
        view.preferredFramesPerSecond = ProcessInfo.processInfo.isLowPowerModeEnabled ? 60 : 120
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        context.coordinator.prepare(view, failed: failed)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.update(self, view: view)
    }

    static func dismantleUIView(_ view: MTKView, coordinator: GramophoneRenderer) {
        view.isPaused = true
        view.delegate = nil
        coordinator.stop()
    }
}

@MainActor
final class GramophoneRenderer: NSObject, MTKViewDelegate {
    private var assets: Assets?
    private var setup: Task<Void, Never>?
    private var upload: Task<Void, Never>?
    private var image: CGImage?
    private var uploadedImage: CGImage?
    private var texture: MTLTexture?
    private var primaryColor = SIMD3<Float>(0.52, 0.32, 0.88)
    private var secondaryColor = SIMD3<Float>(0.24, 0.56, 0.86)
    private var engravingText: String?
    private var engraving: MTLTexture?
    private var runningSince: Double?
    private var elapsed: Double = 0
    private var scene: GramophoneCanvas?
    private weak var mtkView: MTKView?
    private(set) var isBackgrounded = false
    private(set) var isStopped = false
    private var lifecycleObserverBag: GramophoneLifecycleObserverBag?
    var isApplicationActive: @MainActor () -> Bool = { UIApplication.shared.applicationState != .background }
    private static var shared: Task<Assets?, Never>?

    override init() {
        super.init()
        isBackgrounded = UIApplication.shared.applicationState == .background
        installLifecycleObservers()
    }

    func canSubmitMetalWork(isVisible: Bool? = nil) -> Bool {
        !isStopped && !isBackgrounded && isApplicationActive() && (isVisible ?? scene?.isVisible ?? true)
    }

    private func installLifecycleObservers() {
        let center = NotificationCenter.default
        var tokens: [NSObjectProtocol] = []
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleApplicationBecameInactive() }
            })
        }
        tokens.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleApplicationBecameActive() }
        })
        lifecycleObserverBag = GramophoneLifecycleObserverBag(tokens: tokens)
    }

    func handleApplicationBecameInactive() {
        isBackgrounded = true
        VinylMotionSensor.shared.setTokenActive(false, owner: self)
        upload?.cancel()
        upload = nil
        if let start = runningSince {
            elapsed += CACurrentMediaTime() - start
            runningSince = nil
        }
        mtkView?.enableSetNeedsDisplay = true
        mtkView?.isPaused = true
    }

    func handleApplicationBecameActive() {
        isBackgrounded = false
        guard !isStopped, let scene, let mtkView else { return }
        update(scene, view: mtkView)
    }

    func prepare(_ view: MTKView, failed: @escaping () -> Void) {
        mtkView = view
        guard let device = view.device else {
            Task { failed() }
            return
        }
        let count = view.sampleCount
        let task = Self.shared ?? Task.detached(priority: .userInitiated) {
            Assets(device: device, samples: count)
        }
        Self.shared = task
        setup = Task { [weak self, weak view] in
            let assets = await task.value
            guard !Task.isCancelled, let view, let self else { return }
            guard let assets else {
                Self.shared = nil
                failed()
                return
            }
            self.assets = assets
            if let scene { update(scene, view: view) }
        }
    }

    func stop() {
        isStopped = true
        VinylMotionSensor.shared.setTokenActive(false, owner: self)
        setup?.cancel()
        setup = nil
        upload?.cancel()
        upload = nil
        lifecycleObserverBag = nil
        scene = nil
        mtkView = nil
    }

    func update(_ next: GramophoneCanvas, view: MTKView) {
        mtkView = view
        scene = next
        let canRender = canSubmitMetalWork(isVisible: next.isVisible)
        guard let assets else {
            if !canRender {
                view.enableSetNeedsDisplay = true
                view.isPaused = true
            }
            return
        }
        if next.engravingText != engravingText {
            engravingText = next.engravingText
            engraving = engravingText.flatMap(assets.makeEngraving)
        }
        if next.cover !== image {
            image = next.cover
            uploadedImage = nil
            texture = nil
            upload?.cancel()
            upload = nil
            if next.cover == nil {
                primaryColor = SIMD3<Float>(0.52, 0.32, 0.88)
                secondaryColor = SIMD3<Float>(0.24, 0.56, 0.86)
            }
        }
        if canRender, let cover = image, uploadedImage !== cover, upload == nil {
            upload = Task { [weak self, weak view] in
                let prepared = await Assets.prepareCoverPixels(cover)
                guard !Task.isCancelled, let self, self.image === cover else { return }
                self.upload = nil
                guard self.canSubmitMetalWork(), let prepared, let currentAssets = self.assets else { return }
                let result = currentAssets.uploadMipmappedTexture(prepared)
                self.uploadedImage = cover
                self.texture = result
                self.primaryColor = prepared.primary
                self.secondaryColor = prepared.secondary
                if self.canSubmitMetalWork() {
                    view?.setNeedsDisplay()
                }
            }
        } else if !canRender {
            upload?.cancel()
            upload = nil
        }
        let shouldSpin = next.spinning && canRender
        VinylMotionSensor.shared.setTokenActive(canRender && next.disc == 5, owner: self)
        if shouldSpin != (runningSince != nil) {
            let now = CACurrentMediaTime()
            if let start = runningSince { elapsed += now - start }
            runningSince = shouldSpin ? now : nil
            view.enableSetNeedsDisplay = !shouldSpin
            view.isPaused = !shouldSpin
        } else if !canRender {
            view.enableSetNeedsDisplay = true
            view.isPaused = true
        }
        if !shouldSpin, canRender { view.setNeedsDisplay() }
    }

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated {
            guard canSubmitMetalWork() else { return }
            view.setNeedsDisplay()
        }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { render(view) }
    }

    private func render(_ view: MTKView) {
        guard canSubmitMetalWork(),
              let assets, let scene, view.bounds.width > 1, view.bounds.height > 1,
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let buffer = assets.queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        let w = Float(view.bounds.width)
        let h = Float(view.bounds.height)
        let hinge = Float(scene.hinge)
        let blend = GramophoneEraBlend(progress: scene.evolution)
        let eraW = blend.weights
        // 底座高度压缩比：古典高箱 1.0 -> 复古圆箱 0.72 -> 金属直驱 0.39 -> 现代悬浮薄板 0.24
        let cabinetScale: Float = 1.0 * eraW.x + 0.72 * eraW.y + 0.39 * eraW.z + 0.24 * eraW.w
        let deckDrop: Float = (1.0 - cabinetScale) * 0.357
        let hornScale: Float = eraW.x

        let projection = GramophoneProjection(viewpoint: scene.viewpoint, degrees: scene.degrees)
        let plane = projection.rows(table: false)
        let space = max(1, hinge - Float(scene.safeTop))
        let deck = max(1, h - hinge - Float(scene.safeBottom))
        let stretch = SIMD3<Float>(1.12, 0.81, 1)
        let position: SIMD3<Float> = [0, 0, 1.20]
        var scale = min(w / 2.86, deck / 2.02)

        // 古典大喇叭在展开权重 > 0 时检查唇缘高度，随大喇叭退化收拢，唱盘主体自然放大铺展到桌面视野中央。
        if hornScale > 0.02 {
            let stand = SIMD3<Float>(0.807, 0.445 - deckDrop, -0.623)
            for point in assets.rim {
                let raw = SIMD3<Float>(point.x, point.y, point.z)
                let morphed = stand + (raw - SIMD3<Float>(0.807, 0.445, -0.623)) * (0.18 + 0.82 * hornScale)
                let p = SIMD4<Float>(morphed.x * stretch.x, morphed.y * stretch.y, morphed.z + position.z, 1)
                let depth = max(0.1, simd_dot(plane.w, p))
                let y = simd_dot(plane.y, p) / depth
                let x = abs(simd_dot(plane.x, p)) / depth
                if y > 0 { scale = min(scale, space / (y + 0.06)) }
                scale = min(scale, w * 0.49 / (x + 0.04))
            }
        }

        let time = elapsed + (runningSince.map { CACurrentMediaTime() - $0 } ?? 0)
        let rotation = GramophoneProjection.rotation(playingSeconds: time)
        let gravAngle = VinylMotionSensor.shared.gravityAngleRadians
        var engravingLight = SIMD4<Float>(0, 0, 0, gravAngle)
        if engraving != nil {
            let light = projection.engravingLight(playingSeconds: scene.spinning ? time : nil)
            engravingLight = SIMD4(light.reflection, light.sweep, eraW.x, gravAngle)
        }
        let width = drawable.texture.width
        let height = drawable.texture.height
        let split = min(height, max(0, Int((hinge / h * Float(height)).rounded())))

        encoder.setRenderPipelineState(assets.pipeline)
        encoder.setDepthStencilState(assets.depth)
        encoder.setVertexBuffer(assets.vertices, offset: 0, index: 0)
        encoder.setFragmentTexture(texture ?? assets.blank, index: 0)
        encoder.setFragmentTexture(engraving ?? assets.blank, index: 1)

        func drawSlice(_ slice: GramophoneGeometry.Slice) {
            guard slice.count > 0 else { return }
            encoder.drawIndexedPrimitives(
                type: .triangle,
                indexCount: slice.count,
                indexType: .uint32,
                indexBuffer: assets.indices,
                indexBufferOffset: slice.offset * MemoryLayout<UInt32>.stride
            )
        }

        for table in [false, true] {
            let rows = table ? height - split : split
            guard rows > 0 else { continue }
            encoder.setScissorRect(MTLScissorRect(x: 0, y: table ? split : 0, width: width, height: rows))
            let plane = projection.rows(table: table)
            let data: [SIMD4<Float>] = [
                plane.x * (2 * scale / w),
                plane.y * (2 * scale / h) + plane.w * (1 - 2 * hinge / h),
                plane.w,
                SIMD4(position, rotation),
                SIMD4((projection.eye - position) / stretch, Float(scene.disc)),
                SIMD4(stretch, texture == nil ? 0 : 1),
                engravingLight,
                eraW,
                SIMD4(cabinetScale, deckDrop, Float(time), scene.discSeedPhase),
                SIMD4(primaryColor, 1),
                SIMD4(secondaryColor, 1)
            ]
            data.withUnsafeBytes { bytes in
                guard let ptr = bytes.baseAddress else { return }
                encoder.setVertexBytes(ptr, length: bytes.count, index: 1)
                encoder.setFragmentBytes(ptr, length: bytes.count, index: 1)
            }
            drawSlice(assets.mesh.baseSlice)
            if eraW.x + eraW.y > 0.005 { drawSlice(assets.mesh.classicArmSlice) }
            if eraW.z > 0.005 { drawSlice(assets.mesh.studioRigSlice) }
            if eraW.w > 0.005 { drawSlice(assets.mesh.modernRigSlice) }
            if eraW.x > 0.005 { drawSlice(assets.mesh.hornSlice) }
        }
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    nonisolated struct LoadedCover: @unchecked Sendable {
        let texture: MTLTexture
        let primary: SIMD3<Float>
        let secondary: SIMD3<Float>
    }

    nonisolated private final class Assets: @unchecked Sendable {
        let mesh: GramophoneGeometry
        let vertices, indices: MTLBuffer
        let rim: [SIMD4<Float>]
        let pipeline: MTLRenderPipelineState
        let queue: MTLCommandQueue
        let depth: MTLDepthStencilState
        let blank: MTLTexture

        init?(device: MTLDevice, samples: Int) {
            do {
                let library = try device.makeLibrary(source: GramophoneRenderer.shader, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "projectVertex")
                descriptor.fragmentFunction = library.makeFunction(name: "shade")
                descriptor.rasterSampleCount = samples
                descriptor.depthAttachmentPixelFormat = .depth32Float
                let color = descriptor.colorAttachments[0]!
                color.pixelFormat = .bgra8Unorm
                color.isBlendingEnabled = true
                color.sourceRGBBlendFactor = .sourceAlpha
                color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.sourceAlphaBlendFactor = .one
                color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                plog("Gramophone Metal: \(error)")
                return nil
            }
            let state = MTLDepthStencilDescriptor()
            state.depthCompareFunction = .lessEqual
            state.isDepthWriteEnabled = true
            let builtMesh = GramophoneGeometry()
            self.mesh = builtMesh
            rim = builtMesh.vertices.compactMap { vertex in
                let p = vertex.position
                guard p.w == Float(GramophoneGeometry.Surface.bell.rawValue), vertex.parameters.y == 1 else { return nil }
                return p
            }
            func upload<T>(_ values: [T]) -> MTLBuffer? {
                values.withUnsafeBytes { data in
                    guard let ptr = data.baseAddress else { return nil }
                    return device.makeBuffer(bytes: ptr, length: data.count, options: .storageModeShared)
                }
            }
            let placeholder = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                         width: 1, height: 1, mipmapped: false)
            guard let queue = device.makeCommandQueue(), let depth = device.makeDepthStencilState(descriptor: state),
                  let vertices = upload(builtMesh.vertices), let indices = upload(builtMesh.indices),
                  let blank = device.makeTexture(descriptor: placeholder) else { return nil }
            self.vertices = vertices
            self.indices = indices
            self.depth = depth
            self.queue = queue
            self.blank = blank
        }

        func makeEngraving(_ value: String) -> MTLTexture? {
            let inscription = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inscription.isEmpty else { return nil }
            let width = 320, height = 64
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let pixels = context.data else { return nil }
            let text = NSAttributedString(string: inscription, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String):
                    CTFontCreateWithName("Baskerville-SemiBoldItalic" as CFString, 64, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
            ])
            let line = CTLineCreateWithAttributedString(text)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            guard bounds.width > 0, bounds.height > 0 else { return nil }
            let scale = min(CGFloat(width - 8) / bounds.width, CGFloat(height - 8) / bounds.height)
            context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
            context.scaleBy(x: scale, y: -scale)
            context.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
            CTLineDraw(line, context)

            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width,
                                                                      height: height, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let texture = queue.device.makeTexture(descriptor: descriptor) else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: pixels, bytesPerRow: width)
            return texture
        }

        struct PreparedCoverPixels: Sendable {
            let side: Int
            let bytes: Data
            let primary: SIMD3<Float>
            let secondary: SIMD3<Float>
        }

        /// Pure CPU sRGB RGBA8 rasterization off-main so no Metal command buffer is ever
        /// created or committed from a background thread during background audio transitions.
        @concurrent static func prepareCoverPixels(_ image: CGImage) async -> PreparedCoverPixels? {
            let side = min(512, max(image.width, image.height))
            guard !Task.isCancelled, side > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            var data = Data(count: side * side * 4)
            var extracted = (SIMD3<Float>(0.52, 0.30, 0.86), SIMD3<Float>(0.26, 0.56, 0.88))
            let ok: Bool = data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let bitmap = CGContext(data: base, width: side, height: side, bitsPerComponent: 8,
                                             bytesPerRow: side * 4, space: space,
                                             bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                                                | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                let factor = CGFloat(side) / CGFloat(min(image.width, image.height))
                let w = CGFloat(image.width) * factor
                let h = CGFloat(image.height) * factor
                bitmap.interpolationQuality = .high
                bitmap.draw(image, in: CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h))
                extracted = Self.extractPressingPalette(pixels: base.assumingMemoryBound(to: UInt8.self), side: side)
                return true
            }
            guard ok, !Task.isCancelled else { return nil }
            return PreparedCoverPixels(side: side, bytes: data, primary: extracted.0, secondary: extracted.1)
        }

        /// Runs on `@MainActor` only after `GramophoneRenderer.canSubmitMetalWork()` passes.
        func uploadMipmappedTexture(_ prepared: PreparedCoverPixels) -> MTLTexture? {
            let side = prepared.side
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                      width: side, height: side, mipmapped: true)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let result = queue.device.makeTexture(descriptor: descriptor),
                  let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else { return nil }
            prepared.bytes.withUnsafeBytes { raw in
                guard let pixels = raw.baseAddress else { return }
                result.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0,
                               withBytes: pixels, bytesPerRow: side * 4)
            }
            blit.generateMipmaps(for: result)
            blit.endEncoding()
            buffer.commit()
            return result
        }

        /// 从已解码的 sRGB 位图中抽样提炼两组高饱和彩胶色，零额外图片解码。
        private static func extractPressingPalette(pixels: UnsafePointer<UInt8>, side: Int) -> (SIMD3<Float>, SIMD3<Float>) {
            let step = max(1, side / 16)
            var bestA = SIMD3<Float>(0.52, 0.30, 0.86)
            var bestB = SIMD3<Float>(0.26, 0.56, 0.88)
            var scoreA: Float = -1
            var scoreB: Float = -1

            for y in stride(from: step / 2, to: side, by: step) {
                for x in stride(from: step / 2, to: side, by: step) {
                    let offset = (y * side + x) * 4
                    let r = Float(pixels[offset]) / 255.0
                    let g = Float(pixels[offset + 1]) / 255.0
                    let b = Float(pixels[offset + 2]) / 255.0
                    let hi = max(r, max(g, b))
                    let lo = min(r, min(g, b))
                    let sat = hi > 0.02 ? (hi - lo) / hi : 0
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    guard luma > 0.08 && luma < 0.92 else { continue }
                    let vibrancy = sat * (1.0 - abs(luma - 0.52))
                    let candidate = Self.boostedColor(SIMD3(r, g, b), saturationBoost: 1.28)
                    if vibrancy > scoreA {
                        if simd_distance(candidate, bestA) > 0.24 {
                            bestB = bestA
                            scoreB = scoreA
                        }
                        bestA = candidate
                        scoreA = vibrancy
                    } else if vibrancy > scoreB && simd_distance(candidate, bestA) > 0.22 {
                        bestB = candidate
                        scoreB = vibrancy
                    }
                }
            }
            if scoreB < 0 {
                bestB = Self.boostedColor(SIMD3(bestA.z * 0.7 + 0.18, bestA.x * 0.65 + 0.16, bestA.y * 0.8 + 0.2), saturationBoost: 1.15)
            }
            return (bestA, bestB)
        }

        private static func boostedColor(_ rgb: SIMD3<Float>, saturationBoost: Float) -> SIMD3<Float> {
            let luma = simd_dot(rgb, SIMD3<Float>(0.299, 0.587, 0.114))
            let boosted = SIMD3<Float>(repeating: luma) + (rgb - SIMD3<Float>(repeating: luma)) * saturationBoost
            let clamped = simd_clamp(boosted, SIMD3<Float>(repeating: 0.12), SIMD3<Float>(repeating: 0.95))
            let peak = max(clamped.x, max(clamped.y, clamped.z))
            return peak < 0.36 ? simd_clamp(clamped * (0.48 / max(peak, 0.05)), SIMD3<Float>(repeating: 0.12), SIMD3<Float>(repeating: 0.95)) : clamped
        }
    }
}

private final class GramophoneLifecycleObserverBag {
    private let tokens: [NSObjectProtocol]

    init(tokens: [NSObjectProtocol]) {
        self.tokens = tokens
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

extension GramophoneRenderer {
    nonisolated static let shader = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct Vertex { float4 position, normal, parameters; };
    struct Scene {
        float4 x, y, w, placement, eye, flags, engraving;
        float4 era;       // x=antique, y=vintage, z=studio, w=modern
        float4 morph;     // x=cabinetScale, y=deckDrop, z=elapsedTime, w=seedPhase
        float4 colorA;
        float4 colorB;
    };
    struct Varying {
        float4 clip [[position]];
        float3 p;
        float3 normal;
        float2 uv;
        float material [[flat]];
        float partAlpha;
    };

    vertex Varying projectVertex(uint id [[vertex_id]], device const Vertex *verts [[buffer(0)]],
                                 constant Scene& s [[buffer(1)]]) {
        Vertex v = verts[id];
        float3 pos = v.position.xyz;
        int role = int(v.normal.w + 0.5);
        float alpha = 1.0;

        if (role == 1) {
            // 底座箱体：脚垫以上按纪元高度系数连续压薄
            pos.y = 0.09 + (pos.y - 0.09) * s.morph.x;
        } else if (role == 2) {
            // 中央转盘与彩胶盘面：随底座顶面平滑升降，圆心不变
            pos.y -= s.morph.y;
        } else if (role == 3) {
            // 古典大喇叭：向后方黄铜支座平滑收拢并淡隐
            float hw = saturate(s.era.x);
            float3 anchor = float3(0.807, 0.445 - s.morph.y, -0.623);
            pos = anchor + (pos - float3(0.807, 0.445, -0.623)) * (0.18 + 0.82 * hw);
            alpha = smoothstep(0.01, 0.28, hw);
        } else if (role == 4) {
            float cw = saturate(s.era.x + s.era.y);
            pos.y = pos.y - s.morph.y - (1.0 - cw) * 0.08;
            alpha = smoothstep(0.01, 0.22, cw);
        } else if (role == 5) {
            float sw = saturate(s.era.z);
            pos.y = pos.y - s.morph.y - (1.0 - sw) * 0.07;
            alpha = smoothstep(0.01, 0.22, sw);
        } else if (role == 6) {
            float mw = saturate(s.era.w);
            pos.y = pos.y - s.morph.y - (1.0 - mw) * 0.06;
            alpha = smoothstep(0.01, 0.22, mw);
        }

        float4 world = float4(pos * s.flags.xyz + s.placement.xyz, 1);
        float w = dot(world, s.w);
        return {float4(dot(world, s.x), dot(world, s.y), w - 0.15, w),
                pos, v.normal.xyz, v.parameters.xy, v.position.w, alpha};
    }

    float sq(float x) { return x * x; }
    float hash21(float2 p) {
        float3 v = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
        v += dot(v, v.yzx + 33.33);
        return fract((v.x + v.y) * v.z);
    }
    float noise(float2 p) {
        float2 i = floor(p), f = fract(p);
        f = f * f * (3.0 - 2.0 * f);
        return mix(mix(hash21(i), hash21(i + float2(1, 0)), f.x),
                   mix(hash21(i + float2(0, 1)), hash21(i + 1.0), f.x), f.y);
    }
    float gleam(float3 r, float3 dir, float power) {
        return pow(saturate(dot(r, normalize(dir))), power);
    }
    float3 brass(float3 r, float ndl, float rim) {
        float horizon = smoothstep(-0.34, 0.57, r.y);
        float lights = 0.87 * gleam(r, float3(-0.72, 0.93, 0.44), 10.0) +
                       0.92 * gleam(r, float3(0.21, 0.89, -0.6), 18.0) +
                       0.73 * gleam(r, float3(0.9, -0.22, 0.7), 19.0);
        lights += 0.58 * exp(-sq((r.x + 0.55 * r.z + 0.41) * 9.0)) +
                  0.48 * exp(-sq((r.y + r.x * 0.17 + 0.18) * 12.0));
        float3 base = mix(float3(0.27, 0.106, 0.027), float3(0.82, 0.51, 0.19), horizon);
        return base * (0.67 + ndl * 0.41) + float3(1, 0.83, 0.52) * lights + float3(0.46, 0.32, 0.15) * rim;
    }

    float fbm2(float2 p) {
        float v = 0.0, amp = 0.5;
        float2x2 m = float2x2(0.8, 0.6, -0.6, 0.8);
        for (int i = 0; i < 4; ++i) {
            v += amp * noise(p);
            p = m * p * 2.02;
            amp *= 0.5;
        }
        return v;
    }

    float3 spectralTint(float x) {
        return 0.5 + 0.5 * cos(6.28318 * (x + float3(0.0, 0.33, 0.67)));
    }

    float3 vinylSurface(float2 p, float3 eye, constant Scene& s, texture2d<float> artwork) {
        constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_edge);
        float radius = length(p);
        float a = s.placement.w;
        float t = s.morph.z;
        float2 uv = float2(p.x * cos(a) + p.y * sin(a), p.y * cos(a) - p.x * sin(a));
        int mode = int(s.eye.w + 0.5);
        bool picture = (mode == 6) && (s.flags.w > 0.0);
        float label = picture ? 1.0 : 0.42;
        float3 print = s.flags.w > 0.0 ? artwork.sample(smp, 0.5 + uv * (0.5 / label)).rgb : s.colorA.rgb;

        float3 colA = s.colorA.rgb;
        float3 colB = s.colorB.rgb;
        float3 smoke = float3(0.16, 0.16, 0.21);
        float phase = s.morph.w * 6.2831853;
        float ang = atan2(uv.y, uv.x) + 3.14159265;
        float screenAng = atan2(p.y, p.x);
        float shifted = fmod(ang + phase, 6.2831853);

        // 旋转微倾呼吸轴与多频段真实声槽包络
        float wobble = sin(a + screenAng) * 0.04 + sin(a * 2.0 - screenAng * 2.0) * 0.016;
        float2 spokeAxis = normalize(float2(0.8, 0.24) + eye.xz * 0.46 + float2(wobble, -wobble));
        float spoke = abs(dot(normalize(p + 0.0001), spokeAxis));

        float trackGap = exp(-sq((radius - 0.82) * 105.0)) + exp(-sq((radius - 0.68) * 110.0)) + exp(-sq((radius - 0.56) * 105.0));
        float deadwax = 1.0 - smoothstep(0.42, 0.48, radius);
        float grooveEnv = saturate(1.0 - trackGap * 0.78 - deadwax * 0.85);

        float3 c = float3(0.024, 0.024, 0.030);
        if (mode == 1) {
            // 流彩三色琉璃拼胶 + 盘内流动珠光丝雾
            float melt = (fbm2(uv * 3.4 + float2(t * 0.14, -t * 0.11)) - 0.5) * 0.28 + sin(radius * 16.0) * 0.04;
            float w1 = smoothstep(2.02, 2.20, shifted + melt);
            float w2 = smoothstep(4.12, 4.30, shifted - melt * 0.85);
            float pearl = smoothstep(0.35, 0.82, fbm2(uv * 4.6 + float2(cos(t * 0.36), sin(t * 0.30)) * 0.6));
            float3 sA = mix(colA * 0.88, min(float3(1.0), colA * 1.25 + 0.14), pearl * 0.55);
            float3 sB = mix(colB * 0.90, min(float3(1.0), colB * 1.20 + 0.16), (1.0 - pearl) * 0.52);
            float3 sC = mix(smoke * 1.2, float3(0.68, 0.70, 0.78), 0.35 + pearl * 0.25);
            c = mix(sA, mix(sB, sC, w2), w1);
        } else if (mode == 2) {
            // 极光流云贝母大理石胶
            float2 warp = float2(fbm2(uv * 2.5 + t * 0.22), fbm2(uv * 2.5 - t * 0.19 + 4.1));
            float swirl = fbm2(uv * 3.4 + warp * 2.1);
            float vein = sin(swirl * 11.0 + radius * 5.0 - t * 0.8) * 0.5 + 0.5;
            c = mix(smoke * 0.42, colA * 1.08, smoothstep(0.22, 0.78, swirl));
            c = mix(c, colB * 1.05 + 0.10, smoothstep(0.45, 0.96, vein) * 0.72);
            c += spectralTint(swirl * 1.4 + spoke * 0.5) * pow(spoke, 6.0) * 0.15 * vein;
        } else if (mode == 3) {
            // 星尘流沙微晶闪粉 + 泼墨彩胶
            float cell = floor(fmod(ang * 21.0 + phase * 6.0, 128.0));
            float h1 = fract(sin(cell * 12.9898) * 43758.5453);
            float h2 = fract(sin(cell * 78.233) * 29143.1234);
            float inner = 0.43 + h1 * 0.24;
            float outer = min(0.95, inner + 0.12 + h2 * 0.30);
            float streak = smoothstep(inner, inner + 0.03, radius) * (1.0 - smoothstep(outer - 0.04, outer, radius));
            float3 baseCrystal = mix(smoke * 0.7 + colB * 0.3, colA * 0.45 + 0.16, radius * 0.6);
            c = mix(baseCrystal, (h1 > 0.5 ? colA : colB) * 1.15, streak * smoothstep(0.35, 0.70, h2));

            float2 gUV = uv * 96.0 + phase * 3.1;
            float2 gCell = floor(gUV);
            float rnd = hash21(gCell);
            if (rnd > 0.40) {
                float2 j = float2(fract(rnd * 17.3), fract(rnd * 43.7)) - 0.5;
                float grain = 1.0 - smoothstep(0.06, 0.23, length(fract(gUV) - 0.5 - j * 0.5));
                float glint = pow(saturate(cos(rnd * 6.283 + a * 2.0 - screenAng) * 0.5 + 0.5), 16.0);
                c += mix(float3(1.0, 0.94, 0.82), min(float3(1.0), colA + 0.4), 0.45) * grain * glint * (0.4 + 1.4 * pow(spoke, 4.0));
            }
        } else if (mode == 4) {
            // 冰透水波琉璃胶
            float caustic = pow(saturate(sin(radius * 34.0 - t * 2.5 + sin(ang * 4.0 + a) * 0.8) * 0.5 + 0.5), 4.0);
            c = mix(colA * 0.85 + 0.10, colB * 0.85 + 0.08, smoothstep(0.40, 0.96, radius));
            c += (colB * 0.5 + 0.5) * caustic * 0.32;
        } else if (mode == 5) {
            // 真·液态注水夹层彩胶：重力感应 360° 倾转 + 无理数频比非周期晃动液池 + 随机脱离滴落的多尺寸双色液滴群
            float ch = smoothstep(0.432, 0.442, radius) * (1.0 - smoothstep(0.928, 0.938, radius));
            float climb = s.engraving.w + 0.56 + sin(t * 1.4142 + phase) * 0.065 + cos(t * 2.288 + phase * 1.7) * 0.038;
            float2 pDir = float2(-sin(climb), cos(climb));
            float2 tDir = float2(pDir.y, -pDir.x);
            float along = dot(p, tDir);
            float slosh = sin(along * 5.1 - t * 2.83) * 0.066
                        + cos(along * 8.9 + t * 4.017 + phase) * 0.026
                        + sin(along * 2.9 + t * 1.618) * 0.018;
            float fld = smoothstep(-0.22, 0.22, dot(p, pDir) + 0.05 + slosh) * 1.24;
            float tintBias = 0.0;
            for (int i = 0; i < 6; ++i) {
                float fi = float(i);
                float cycleDuration = 3.1 + hash21(float2(fi, floor(phase * 13.0))) * 3.4;
                float epoch = floor((t + fi * 1.37) / cycleDuration);
                float life = fract((t + fi * 1.37) / cycleDuration);
                float r1 = hash21(float2(epoch * 3.7 + fi, phase * 19.1));
                float r2 = hash21(float2(fi * 7.3, epoch * 5.1 + 2.3));
                float env = smoothstep(0.0, 0.14, life) * (1.0 - smoothstep(0.78, 1.0, life));
                float dAng = climb + 0.35 + life * (1.55 + r1 * 2.45) + sin(life * 6.283) * (0.25 * (1.0 - r2));
                float orb = mix(0.47 + r2 * 0.38, 0.46 + r1 * 0.28, smoothstep(0.45, 0.95, life));
                float radSq = sq((0.042 + r1 * 0.054) * env);
                float2 d = p - float2(-sin(dAng), cos(dAng)) * orb;
                float contrib = radSq / (dot(d, d) + 0.0042);
                fld += contrib;
                tintBias += contrib * (r2 - 0.5) * 0.85;
            }
            float liqMask = smoothstep(0.76, 0.85, fld) * ch;
            float meniscus = (1.0 / (1.0 + sq((fld - 0.81) * 13.5))) * ch;
            float oilMix = saturate(sin(noise(p * 3.2 + float2(-t * 0.31, -t * 0.47)) * 8.6 - t * 1.93) * 0.5 + 0.5 + tintBias / max(fld, 0.4));
            float3 fluid = mix(colA * 1.18, colB * 1.15 + 0.08, smoothstep(0.22, 0.78, oilMix));
            fluid += float3(0.97, 0.98, 1.0) * meniscus * 0.56;
            float3 clearBase = mix(smoke * 0.36, (colA + colB) * 0.18, 0.42);
            c = mix(clearBase, fluid, liqMask);
        }

        if (radius < label) {
            float stamper = exp(-sq((radius - 0.30) * 120.0));
            c = print * (1.0 - stamper * 0.12);
        }
        float shine = 0.28 * pow(spoke, 14.0) + 0.24 * pow(spoke, 84.0) + trackGap * 0.28 * pow(spoke, 10.0);
        if (radius > 0.42 || picture) {
            float rings = (0.5 + 0.5 * cos(880.0 * radius)) * 0.075 * grooveEnv;
            float3 irid = spectralTint(radius * 5.0 - spoke * 1.8 + wobble * 4.0) * 0.08 * pow(spoke, 10.0) * grooveEnv;
            c = c * (1.0 - rings * 0.5) + (shine + rings) * float3(0.95, 0.96, 1.0) + irid;
        }
        if (!picture && abs(radius - 0.426) < 0.008) c = mix(float3(0.94, 0.78, 0.44), float3(0.90, 0.92, 0.96), s.era.z + s.era.w);
        if (mode == 0) {
            if (radius > 0.972) c *= 0.48;
        } else {
            float rimChamfer = smoothstep(0.966, 0.998, radius);
            c = mix(c, saturate(c * 0.90 + (colA + colB) * 0.12), rimChamfer * 0.36);
            c += mix((colA + colB) * 0.5, float3(1.0), 0.40) * exp(-sq((radius - 0.984) * 140.0)) * (0.06 + 0.12 * pow(spoke, 4.0));
        }
        return c;
    }

    fragment float4 shade(Varying v [[stage_in]], constant Scene& s [[buffer(1)]],
                          texture2d<float> art [[texture(0)]], texture2d<float> mark [[texture(1)]]) {
        if (v.partAlpha < 0.01) discard_fragment();
        float3 p = v.p;
        float3 eye = normalize(s.eye.xyz - p);
        float3 n = normalize(v.normal);
        if (dot(eye, n) < 0.0) n = -n;
        float3 r = reflect(-eye, n);
        float3 key = normalize(float3(-0.63, 0.86, 0.57));
        float diffuse = saturate(dot(key, n));
        float rim = pow(1.0 - saturate(dot(n, eye)), 3.0);
        float gloss = gleam(r, key, 38.0);
        float3 c;
        float outAlpha = v.partAlpha;
        int m = int(v.material + 0.5);

        if (m == 7) {
            float2 d = max(abs(p.xz) - float2(0.83, 0.64), 0.0);
            float shadowAlpha = 0.66 * exp(-dot(d, d) * 10.4);
            // 现代透明悬浮纪元在底盘下方透出柔和专辑色呼吸光晕
            float3 underglow = s.colorA.rgb * (0.42 * s.era.w * exp(-dot(p.xz, p.xz) * 1.4));
            return float4(float3(0.02, 0.01, 0.015) + underglow, shadowAlpha);
        } else if (m == 0) {
            // 底座随四个纪元演变材质：胡桃木 -> 复古奶油皮革箱 -> 拉丝钛金属 -> 高透磨砂亚克力
            float2 q = float2((p.x + p.z) * 3.0, (p.y * 2.5 - p.z * 0.3) * 31.0);
            float grain = noise(q + noise(q * 0.34) * 1.7) + 0.21 * noise(q * 3.7);
            float3 walnut = mix(float3(0.20, 0.061, 0.032), float3(0.54, 0.235, 0.118), grain) * (0.54 + 0.63 * diffuse)
                + (0.35 * gloss + rim * 0.15) * float3(1.0, 0.77, 0.54);

            float pebble = noise(p.xz * 55.0) * 0.08;
            float3 vintageLeather = (float3(0.84, 0.77, 0.66) + pebble) * (0.58 + 0.46 * diffuse)
                + gloss * 0.22 * float3(1.0, 0.96, 0.88);

            float brushed = 0.94 + 0.06 * sin(p.x * 190.0 + noise(p.xz * 40.0) * 2.0);
            float3 studioMetal = float3(0.18, 0.19, 0.22) * brushed * (0.50 + 0.65 * diffuse)
                + (0.62 * gleam(r, key, 26.0) + 0.25 * rim) * float3(0.86, 0.90, 0.96);

            float3 acrylicTint = mix(float3(0.82, 0.86, 0.92), s.colorA.rgb, 0.32);
            float3 modernAcrylic = acrylicTint * (0.38 + 0.45 * diffuse)
                + (0.85 * gleam(r, key, 60.0) + 0.58 * rim) * float3(0.95, 0.98, 1.0);

            c = walnut * s.era.x + vintageLeather * s.era.y + studioMetal * s.era.z + modernAcrylic * s.era.w;
            outAlpha *= (1.0 - 0.28 * s.era.w);

            float2 uv = (p.xy - float2(0.605, 0.25 * s.morph.x)) / float2(0.43, 0.127) + 0.5;
            if (s.engraving.z > 0.02 && p.z > 0.82 && all(uv > 0.0) && all(uv < 1.0)) {
                constexpr sampler ink(filter::linear, address::clamp_to_zero);
                float stroke = mark.sample(ink, uv).r;
                float glint = 1.0 - smoothstep(0.0, 0.30, abs(uv.x + (uv.y - 0.5) * 0.12 - s.engraving.y));
                float strength = (s.engraving.x + glint * 0.34) * s.engraving.z;
                c = mix(c, float3(0.93, 0.69, 0.36), stroke * strength);
            }
        } else if (m == 8) {
            // 转盘托盘外缘：直驱纪元显现亮起的高精度频闪测速点阵，现代纪元转为冰透亚克力托盘边
            float3 chrome = float3(0.75, 0.79, 0.84) * (0.38 + 0.62 * diffuse) + gloss * 0.55;
            float strobeAngle = atan2(p.z - 0.065, p.x + 0.14);
            float dots = smoothstep(0.45, 0.82, cos(strobeAngle * 72.0)) * smoothstep(0.2, 0.8, cos(p.y * 260.0));
            float3 studioRim = mix(float3(0.10, 0.11, 0.13), s.colorA.rgb * 0.85 + float3(0.9, 0.35, 0.2) * 0.35, dots * 0.9)
                + gloss * 0.38;
            float3 acrylicRim = mix(float3(0.88, 0.92, 0.97), s.colorA.rgb, 0.28) * (0.55 + 0.45 * rim) + gloss * 0.7;
            c = brass(r, diffuse, rim) * s.era.x + chrome * s.era.y + studioRim * s.era.z + acrylicRim * s.era.w;
        } else if (m == 9) {
            // 现代碳纤维唱臂材质
            float weave = 0.88 + 0.12 * sin((p.x + p.z) * 240.0) * cos((p.z - p.x) * 240.0);
            c = float3(0.08, 0.085, 0.10) * weave * (0.5 + 0.6 * diffuse) + gloss * 0.42 + rim * 0.18;
        } else if (m == 2) {
            int discMode = int(s.eye.w + 0.5);
            float platterRadial = length(p.xz - float2(-0.14, 0.065));
            if (discMode != 0 && abs(platterRadial - 0.796) < 0.022 && p.y > 0.48 - s.morph.y) {
                float3 jewelWall = s.colorA.rgb * 0.54 + s.colorB.rgb * 0.46;
                c = jewelWall * (0.50 + 0.44 * diffuse) + gloss * 0.38 + rim * 0.22;
            } else {
                c = float3(0.036, 0.028, 0.026) + diffuse * 0.05 + gloss * 0.25 + rim * 0.11;
            }
        } else if (m == 4) {
            c = vinylSurface((p.xz - float2(-0.14, 0.065)) / 0.791, eye, s, art);
            c *= 1.0 - 0.48 * exp(-52.0 * dot(p.xz - float2(0.47, 0.51), p.xz - float2(0.47, 0.51)));
        } else if (m == 6) {
            float3 brassGrille = mix(float3(0.08, 0.03, 0.02), float3(0.79, 0.46, 0.18), smoothstep(0.12, 0.77, cos(v.uv.x * 138.23)));
            float3 chromeGrille = mix(float3(0.16, 0.17, 0.19), float3(0.86, 0.89, 0.92), smoothstep(0.15, 0.8, cos(v.uv.y * 58.0)));
            c = mix(brassGrille, chromeGrille, saturate(s.era.y + s.era.z));
            outAlpha *= saturate(s.era.x + s.era.y);
        } else {
            float3 warmBrass = brass(r, diffuse, rim);
            float3 coolChrome = float3(0.80, 0.85, 0.90) * (0.32 + warmBrass.r * 0.72);
            c = mix(warmBrass, coolChrome, saturate(s.era.y * 0.85 + s.era.z));
            if (m == 3) {
                float t = v.uv.y;
                float flute = cos(v.uv.x * 75.3982);
                float falloff = smoothstep(0.12, 1.0, t);
                float3 satin = mix(float3(0.28, 0.078, 0.008), float3(1.0, 0.67, 0.27), falloff);
                c = mix(satin, c, 0.49 + 0.22 * t) * (0.21 + 0.81 * falloff) * (0.94 + 0.1 * flute);
                c += float3(1.0, 0.71, 0.3) * 0.18 * pow(saturate(flute), 6.0) * falloff;
                c += 0.022 * (hash21(floor(v.uv * float2(2500, 920))) - 0.5);
            }
            if (m == 5) c = coolChrome;
        }
        return float4(saturate(c), saturate(outAlpha));
    }
    """#
}
#endif
