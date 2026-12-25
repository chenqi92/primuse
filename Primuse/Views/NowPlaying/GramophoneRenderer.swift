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
        view.preferredFramesPerSecond = 30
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
                if self.canSubmitMetalWork() {
                    view?.setNeedsDisplay()
                }
            }
        } else if !canRender {
            upload?.cancel()
            upload = nil
        }
        let shouldSpin = next.spinning && canRender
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
        let projection = GramophoneProjection(viewpoint: scene.viewpoint, degrees: scene.degrees)
        let plane = projection.rows(table: false)
        let space = max(1, hinge - Float(scene.safeTop))
        let deck = max(1, h - hinge - Float(scene.safeBottom))
        let stretch = SIMD3<Float>(1.12, 0.81, 1)
        let position: SIMD3<Float> = [0, 0, 1.20]
        var scale = min(w / 2.98, deck / 2.095)
        // 喇叭在竖屏前，底座落在桌面。检查活动视点下的唇缘，避免贴近时越出屏幕。
        for point in assets.rim {
            let p = SIMD4<Float>(point.x * stretch.x, point.y * stretch.y, point.z + position.z, 1)
            let depth = max(0.1, simd_dot(plane.w, p))
            let y = simd_dot(plane.y, p) / depth
            let x = abs(simd_dot(plane.x, p)) / depth
            if y > 0 { scale = min(scale, space / (y + 0.06)) }
            scale = min(scale, w * 0.49 / (x + 0.04))
        }
        let time = elapsed + (runningSince.map { CACurrentMediaTime() - $0 } ?? 0)
        let rotation = GramophoneProjection.rotation(playingSeconds: time)
        var engravingLight = SIMD4<Float>.zero
        if engraving != nil {
            let light = projection.engravingLight(playingSeconds: scene.spinning ? time : nil)
            engravingLight = SIMD4(light.reflection, light.sweep, 1, 0)
        }
        let width = drawable.texture.width
        let height = drawable.texture.height
        let split = min(height, max(0, Int((hinge / h * Float(height)).rounded())))

        encoder.setRenderPipelineState(assets.pipeline)
        encoder.setDepthStencilState(assets.depth)
        encoder.setVertexBuffer(assets.vertices, offset: 0, index: 0)
        encoder.setFragmentTexture(texture ?? assets.blank, index: 0)
        encoder.setFragmentTexture(engraving ?? assets.blank, index: 1)
        for table in [false, true] {
            let rows = table ? height - split : split
            guard rows > 0 else { continue }
            encoder.setScissorRect(MTLScissorRect(x: 0, y: table ? split : 0, width: width, height: rows))
            let plane = projection.rows(table: table)
            let data: [SIMD4<Float>] = [
                plane.x * (2 * scale / w),
                plane.y * (2 * scale / h) + plane.w * (1 - 2 * hinge / h),
                plane.w, SIMD4(position, rotation), SIMD4((projection.eye - position) / stretch, Float(scene.disc)),
                SIMD4(stretch, texture == nil ? 0 : 1),
                engravingLight
            ]
            data.withUnsafeBytes { bytes in
                guard let ptr = bytes.baseAddress else { return }
                encoder.setVertexBytes(ptr, length: bytes.count, index: 1)
                encoder.setFragmentBytes(ptr, length: bytes.count, index: 1)
            }
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: assets.count, indexType: .uint32,
                                          indexBuffer: assets.indices, indexBufferOffset: 0)
        }
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    nonisolated private final class Assets: @unchecked Sendable {
        let vertices, indices: MTLBuffer
        let count: Int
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
            let mesh = GramophoneGeometry()
            rim = mesh.vertices.compactMap { vertex in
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
                  let vertices = upload(mesh.vertices), let indices = upload(mesh.indices),
                  let blank = device.makeTexture(descriptor: placeholder) else { return nil }
            self.vertices = vertices
            self.indices = indices
            self.depth = depth
            self.count = mesh.indices.count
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
        }

        /// Pure CPU sRGB RGBA8 rasterization off-main so no Metal command buffer is ever
        /// created or committed from a background thread during background audio transitions.
        @concurrent static func prepareCoverPixels(_ image: CGImage) async -> PreparedCoverPixels? {
            let side = min(512, max(image.width, image.height))
            guard !Task.isCancelled, side > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            var data = Data(count: side * side * 4)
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
                return true
            }
            guard ok, !Task.isCancelled else { return nil }
            return PreparedCoverPixels(side: side, bytes: data)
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
    struct Scene { float4 x, y, w, placement, eye, flags, engraving; };
    struct Varying {
        float4 clip [[position]];
        float3 p;
        float3 normal;
        float2 uv;
        float material [[flat]];
    };

    vertex Varying projectVertex(uint id [[vertex_id]], device const Vertex *verts [[buffer(0)]],
                                 constant Scene& s [[buffer(1)]]) {
        Vertex v = verts[id];
        float4 p = float4(v.position.xyz * s.flags.xyz + s.placement.xyz, 1);
        float w = dot(p, s.w);
        return {float4(dot(p, s.x), dot(p, s.y), w - 0.15, w),
                v.position.xyz, v.normal.xyz, v.parameters.xy, v.position.w};
    }

    float sq(float x) { return x*x; }
    float hash21(float2 p) {
        float3 v = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
        v += dot(v, v.yzx + 33.33);
        return fract((v.x + v.y) * v.z);
    }
    float noise(float2 p) {
        float2 i = floor(p), f = fract(p);
        f = f*f*(3.0 - 2.0*f);
        return mix(mix(hash21(i), hash21(i+float2(1,0)), f.x),
                   mix(hash21(i+float2(0,1)), hash21(i+1.0), f.x), f.y);
    }
    float gleam(float3 r, float3 dir, float power) {
        return pow(saturate(dot(r, normalize(dir))), power);
    }
    float3 brass(float3 r, float ndl, float rim) {
        float horizon = smoothstep(-0.34, 0.57, r.y);
        float lights = 0.87*gleam(r,float3(-0.72,0.93,0.44),10.0) +
                       0.92*gleam(r,float3(0.21,0.89,-0.6),18.0) +
                       0.73*gleam(r,float3(0.9,-0.22,0.7),19.0);
        lights += 0.58*exp(-sq((r.x + 0.55*r.z + 0.41)*9.0)) +
                  0.48*exp(-sq((r.y + r.x*0.17 + 0.18)*12.0));
        float3 base = mix(float3(0.27,0.106,0.027),float3(0.82,0.51,0.19),horizon);
        return base * (0.67+ndl*0.41) + float3(1,0.83,0.52)*lights + float3(0.46,0.32,0.15)*rim;
    }
    float3 vinyl(float2 p, float3 eye, constant Scene& s, texture2d<float> artwork) {
        constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_edge);
        float radius = length(p);
        float a = s.placement.w;
        float2 uv = float2(p.x*cos(a)+p.y*sin(a), p.y*cos(a)-p.x*sin(a));
        bool picture = s.eye.w > 1.5 && s.flags.w > 0.0;
        float label = picture ? 1.0 : 0.44;
        float3 print = s.flags.w > 0.0 ? artwork.sample(smp,0.5 + uv*(0.5/label)).rgb : float3(0.83,0.42,0.18);
        float3 c = float3(0.039,0.037,0.05);
        if (s.eye.w < 0.5) {
            float cloud = noise(uv*3.57) + 0.25*noise(uv*16.0) + 0.045*noise(uv*59.0);
            float wave = sin(uv.x*8.0 + uv.y*2.0 + 14.0*cloud);
            c = mix(float3(0.012,0.15,0.17),float3(0.08,0.76,0.68),saturate(cloud*1.22 + wave*0.23));
            c = mix(c,float3(0.87,0.98,0.79),smoothstep(0.71,0.999,wave)*0.79);
        }
        if (radius < label) c = print;
        float spoke = abs(dot(normalize(p + 0.0001),normalize(float2(0.8,0.24)+eye.xz*0.46)));
        float shine = 0.34*pow(spoke,16.0) + 0.16*pow(spoke,92.0);
        if (radius > 0.44 || picture) {
            float rings = (0.6+0.4*cos(408.0*radius))*0.057;
            c = c * (1.0-rings) + (shine + rings)*float3(0.91,0.93,0.90);
        }
        if (!picture && abs(radius-0.447)<0.009) c = float3(1.0,0.79,0.4);
        if (radius > 0.986) c *= 0.57;
        return c;
    }

    fragment float4 shade(Varying v [[stage_in]], constant Scene& s [[buffer(1)]],
                          texture2d<float> art [[texture(0)]], texture2d<float> mark [[texture(1)]]) {
        float3 p = v.p;
        float3 eye = normalize(s.eye.xyz-p);
        float3 n = normalize(v.normal);
        if (dot(eye,n)<0.0) n = -n;
        float3 r = reflect(-eye,n);
        float3 key = normalize(float3(-0.63,0.86,0.57));
        float diffuse = saturate(dot(key,n));
        float rim = pow(1.0-saturate(dot(n,eye)),3.0);
        float gloss = gleam(r,key,35.0);
        float3 c;
        int m = int(v.material + 0.5);
        if (m == 7) {
            float2 d = max(abs(p.xz)-float2(0.83,0.64),0.0);
            return float4(0.025,0.009,0.003,0.68*exp(-dot(d,d)*10.4));
        } else if (m == 0) {
            float2 q = float2((p.x+p.z)*3.0, (p.y*2.5-p.z*0.3)*31.0);
            float grain = noise(q + noise(q*0.34)*1.7) + 0.21*noise(q*3.7);
            c = mix(float3(0.20,0.061,0.032),float3(0.54,0.235,0.118),grain);
            c = c*(0.54+0.63*diffuse) + (0.37*gloss+rim*0.16)*float3(1.0,0.77,0.54);
            if (p.y > 0.42) c *= 0.42+0.58*smoothstep(0.74,0.91,length(p.xz-float2(-0.14,0.065)));
            // 刻在格栅和右侧铜条之间，沿木板曲面取样，铜边自然遮挡。
            float2 uv = (p.xy - float2(0.605,0.25)) / float2(0.43,0.127) + 0.5;
            if (s.engraving.z > 0.0 && p.z > 0.82 && all(uv > 0.0) && all(uv < 1.0)) {
                constexpr sampler ink(filter::linear, address::clamp_to_zero);
                float stroke = mark.sample(ink, uv).r;
                float bevel = mark.sample(ink, uv + float2(0.0035,0.025)).r - stroke;
                float glint = 1.0 - smoothstep(0.0,0.30,abs(uv.x + (uv.y-0.5)*0.12 - s.engraving.y));
                float strength = s.engraving.x + glint * 0.34;
                c = mix(c, float3(0.93,0.69,0.36), stroke * strength);
                c += float3(1,0.75,0.43) * bevel * (0.036 + strength*0.24);
            }
        } else if (m == 2) {
            c = float3(0.036,0.022,0.017)+diffuse*0.046+gloss*0.23+rim*0.1;
        } else if (m == 4) {
            c = vinyl((p.xz-float2(-0.14,0.065))/0.791,eye,s,art);
            c *= 1.0-0.54*exp(-52.0*dot(p.xz-float2(0.5,0.53),p.xz-float2(0.5,0.53)));
        } else if (m == 6) {
            c = mix(float3(0.08,0.03,0.02),float3(0.79,0.46,0.18),smoothstep(0.12,0.77,cos(v.uv.x*138.23)));
        } else {
            c = brass(r,diffuse,rim);
            if (m == 3) {
                float t = v.uv.y;
                float flute = cos(v.uv.x*75.3982);
                float falloff = smoothstep(0.12,1.0,t);
                float3 satin = mix(float3(0.28,0.078,0.008),float3(1.0,0.67,0.27),falloff);
                c = mix(satin,c,0.49+0.22*t)*(0.21+0.81*falloff)*(0.94+0.1*flute);
                c += float3(1.0,0.71,0.3)*0.18*pow(saturate(flute),6.0)*falloff;
                c += 0.022*(hash21(floor(v.uv*float2(2500,920)))-0.5);
            }
            if (m == 5) c = float3(0.8,0.87,0.91)*(0.31+c.r*0.76);
        }
        return float4(saturate(c),1);
    }
    """#
}
#endif
