#if os(iOS)
@preconcurrency import Metal
import PrimuseKit
import QuartzCore
import UIKit
import simd

/// 「声纹化词」里从唱片上剥下来的声槽。每道是一条带子,弯到哪、波动多少都在顶点着色器里算,
/// 主线程每帧只写几十个字节。转场开始时建,结束就放掉。
final class TurntableGrooveView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private let renderer: TurntableGrooveRenderer
    private var strands: [TurntableGrooveRenderer.Strand]

    init?(strands: [TurntableGrooveStrand]) {
        guard let renderer = TurntableGrooveRenderer.warm else { return nil }
        self.renderer = renderer
        self.strands = strands.map(TurntableGrooveRenderer.Strand.init)
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        guard let layer = layer as? CAMetalLayer else { return nil }
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.maximumDrawableCount = 3
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func replace(_ strands: [TurntableGrooveStrand]) {
        self.strands = strands.map(TurntableGrooveRenderer.Strand.init)
    }

    /// `shift` 是落点定下来以后歌词又往下移了多少。
    func draw(progress: Double, clock: Double, shift: CGFloat, setup: TurntableLyricsSetup) {
        guard let layer = layer as? CAMetalLayer, bounds.width > 1, bounds.height > 1,
              UIApplication.shared.applicationState != .background else { return }
        // 细线边缘自己做了柔化,两倍密度看不出差别,画布小一半多。
        let scale = min(window?.windowScene?.screen.scale ?? 2, 2)
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if layer.drawableSize != size {
            layer.contentsScale = scale
            layer.drawableSize = size
        }
        renderer.draw(strands, in: layer, uniforms: .init(
            page: SIMD4(Float(bounds.width), Float(bounds.height), Float(progress), Float(clock)),
            lead: SIMD4(setup.lead, setup.isLight ? 1 : 0),
            middle: SIMD4(setup.isLight ? setup.lead * 0.5 : SIMD3(1, 0.95, 0.88), Float(shift)),
            tail: SIMD4(setup.tail, Float(1 / scale))
        ))
    }
}

/// 声槽的管线,全 App 一份。选了「声纹化词」的唱盘一露面就在后台编好,点下去时不等。
nonisolated final class TurntableGrooveRenderer: @unchecked Sendable {
    struct Strand {
        var anchor: SIMD4<Float>
        var target: SIMD4<Float>
        var look: SIMD4<Float>

        init(_ strand: TurntableGrooveStrand) {
            anchor = SIMD4(Float(strand.anchor.x), Float(strand.anchor.y), Float(strand.radius), 0)
            target = SIMD4(Float(strand.target.x), Float(strand.target.y), Float(strand.halfLength), Float(strand.delay))
            look = SIMD4(Float(strand.weight), 1.1, Float(strand.endWidth), Float(strand.phase))
        }
    }

    struct Uniforms {
        var page: SIMD4<Float>
        var lead: SIMD4<Float>
        var middle: SIMD4<Float>
        var tail: SIMD4<Float>
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var shared: TurntableGrooveRenderer?
    nonisolated(unsafe) private static var isPreparing = false

    static var warm: TurntableGrooveRenderer? { lock.withLock { shared } }
    static var isReady: Bool { warm != nil }

    static func prepare() {
        let starts = lock.withLock {
            guard shared == nil, !isPreparing else { return false }
            isPreparing = true
            return true
        }
        guard starts else { return }
        Task.detached(priority: .utility) {
            let built = TurntableGrooveRenderer()
            lock.withLock {
                shared = built
                isPreparing = false
            }
        }
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private static let segments = 72

    private init?() {
        guard let device = VinylMetalSharedAssets.device, let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: Self.source, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "grooveVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "grooveFragment")
            guard let color = descriptor.colorAttachments[0] else { return nil }
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            plog("Turntable groove pipeline error: \(error)")
            return nil
        }
        self.device = device
        self.queue = queue
    }

    func draw(_ strands: [Strand], in layer: CAMetalLayer, uniforms: Uniforms) {
        guard !strands.isEmpty, let drawable = layer.nextDrawable(), let buffer = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        var uniforms = uniforms
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        // 至多 27 道、每道 48 字节,够不着 `setVertexBytes` 的 4 KB。
        strands.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { encoder.setVertexBytes(base, length: bytes.count, index: 1) }
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: (Self.segments + 1) * 2, instanceCount: strands.count)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Strand { float4 anchor; float4 target; float4 look; };
    struct Uniforms { float4 page; float4 lead; float4 middle; float4 tail; };
    struct Varying { float4 position [[position]]; float along; float across; float halfWidth; float alpha; };

    static float window(float p, float a, float b) { return clamp((p - a) / (b - a), 0.0, 1.0); }
    static float smoothWave(float t) { return 0.5 - 0.5 * cos(M_PI_F * t); }
    static float easeInOut(float t) { float k = -2.0 * t + 2.0; return t < 0.5 ? 4.0 * t * t * t : 1.0 - k * k * k * 0.5; }

    // 从圈到直线:曲率从 1/r 收到 0,先收短再拉直;快拉直时带一点声波似的起伏。
    static float2 pointAt(Strand s, float t, float u, float time) {
        float r = s.anchor.z;
        float curve = (1.0 - u) / r;
        float halfLength = mix(M_PI_F * r, s.target.z, smoothWave(clamp(u * 1.55, 0.0, 1.0)));
        float l = t * halfLength;
        float2 origin = mix(s.anchor.xy, s.target.xy, u);
        float swell = smoothWave(window(u, 0.25, 0.8)) * (1.0 - smoothWave(window(u, 0.84, 1.0))) * (s.look.z > 2.0 ? 8.0 : 5.5);
        float wave = swell * (1.0 - t * t) * (sin(l * 0.05 + s.look.w + time * 6.0) + 0.4 * sin(l * 0.11 - s.look.w * 0.6 - time * 9.0)) * 0.6;
        float theta = curve * l;
        float2 offset = curve < 1e-5 ? float2(l, 0.0) : float2(sin(theta), cos(theta) - 1.0) / curve;
        return origin + offset + float2(0.0, wave);
    }

    vertex Varying grooveVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                constant Uniforms& u [[buffer(0)]], constant Strand* strands [[buffer(1)]]) {
        Strand s = strands[iid];
        s.target.y += u.middle.w;
        float p = u.page.z, time = u.page.w, delay = s.target.w;
        float t = float(vid / 2) / 72.0 * 2.0 - 1.0;
        float side = (vid & 1) ? 1.0 : -1.0;
        float open = easeInOut(window(p, 0.07 + delay, 0.6 + delay));
        float2 here = pointAt(s, t, open, time);
        float2 ahead = pointAt(s, t + 0.01, open, time);
        float2 along = normalize(ahead - here + float2(1e-5, 0.0));
        float width = mix(s.look.y, s.look.z, open) * (s.look.x > 0.9 ? 1.0 : 0.75);
        float halfWidth = width * 0.5 + u.tail.w * 1.5;
        float2 spot = here + float2(-along.y, along.x) * side * halfWidth;
        float alpha = smoothWave(window(p, 0.03, 0.14)) * (1.0 - smoothWave(window(p, 0.66 + delay, 0.92))) * s.look.x;
        // 每行最后只留中间那道。
        if (s.look.x < 0.9) { alpha *= 1.0 - window(open, 0.75, 1.0); }
        Varying out;
        out.position = float4(spot.x / u.page.x * 2.0 - 1.0, 1.0 - spot.y / u.page.y * 2.0, 0.0, 1.0);
        out.along = t * 0.5 + 0.5;
        out.across = side * halfWidth;
        out.halfWidth = width * 0.5;
        out.alpha = alpha;
        return out;
    }

    fragment float4 grooveFragment(Varying in [[stage_in]], constant Uniforms& u [[buffer(0)]]) {
        float edge = u.tail.w;
        float cover = 1.0 - smoothstep(in.halfWidth - edge * 0.5, in.halfWidth + edge, abs(in.across));
        float3 color = in.along < 0.5 ? mix(u.lead.rgb, u.middle.rgb, in.along * 2.0) : mix(u.middle.rgb, u.tail.rgb, in.along * 2.0 - 1.0);
        float ends = mix(0.72, 1.0, 1.0 - abs(in.along * 2.0 - 1.0));
        float alpha = saturate(in.alpha * cover * ends);
        // 深色底上相加发亮,浅色底上照常盖上去。
        return float4(color * alpha, u.lead.w > 0.5 ? alpha : alpha * 0.35);
    }
    """
}
#endif
