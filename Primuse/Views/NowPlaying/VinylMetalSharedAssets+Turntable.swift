import Foundation
import ImageIO
@preconcurrency import Metal
import PrimuseKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 只在唱盘的串行渲染队列上使用。每个盘只保留当前一张材质，换歌无需重解码。
nonisolated struct TurntableMaterial {
    private var activeMode: Int?
    private var needsMipmaps = false
    private(set) var texture: MTLTexture?

    mutating func prepare(mode: Int, device: MTLDevice) {
        guard mode != activeMode else { return }
        activeMode = mode
        texture = nil
        needsMipmaps = false
        guard let name = VinylPressingStyle.allCases.first(where: { $0.metalShaderIndex == mode })?.turntableTextureName,
              let data = NSDataAsset(name: name)?.data,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return }

        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_254
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        let side = image.width
        let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: space, bitmapInfo: layout),
              let pixels = context.data else { return }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: side, height: side, mipmapped: true
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let map = device.makeTexture(descriptor: descriptor) else { return }
        map.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: pixels, bytesPerRow: side * 4)
        texture = map
        needsMipmaps = true
    }

    /// 与首帧共用前台许可和指令缓冲，避免切到后台后再发出 GPU 指令。
    mutating func generateMipmapsIfNeeded(in command: MTLCommandBuffer) {
        guard needsMipmaps, let texture, let blit = command.makeBlitCommandEncoder() else { return }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        needsMipmaps = false
    }
}

extension VinylMetalSharedAssets {
    nonisolated static let turntableShader = #"""
    #define PRIMUSE_TURNTABLE

    float lensLine(float delta, float width) {
        float x = delta / width;
        return 1.0 / (1.0 + x * x);
    }

    float3 moonPearlSurface(float r, float2 dir, float3 tint, float aa) {
        float2 p = dir * r;
        float diagonal = dot(p, float2(0.68, 0.73));
        float silk = dot(p, float2(0.87, -0.49));
        float3 pearl = mix(tint, tint.brg, smoothstep(-0.51, 0.82, diagonal));
        float3 base = mix(float3(0.979, 0.977, 0.99), pearl, 0.43 + 0.10 * silk);
        base += (tint.bgr - tint) * (0.09 * silk);
        base += float3(-0.015, 0.095, 0.032) * lensLine(p.y + 0.17, 0.29) * saturate(-p.x);
        base += float3(0.075, 0.02, 0.04) * lensLine(diagonal - 0.76, 0.24);
        float sweep = dot(dir, float2(0.68, -0.733));
        base += (0.052 + 0.10 * sweep) * lensLine(r - 0.91 + 0.03 * diagonal, 0.063);
        base -= 0.085 * lensLine(r - 0.50, 0.034);
        float groove = abs(r - 0.795) - 0.010;
        float w = max(0.0017, aa * 0.60);
        base -= 0.16 * lensLine(groove, w);
        base += 0.11 * lensLine(groove - 2.0 * w, w);
        return base;
    }

    float3 tidalSurface(float r, float2 dir, float3 tint, float t, float bass, float aa) {
        float a = atan2(dir.y, dir.x);
        float phase = 3.0 * a - t * 0.86 + 0.42 * sin(2.0 * a + t * 0.55) + 0.38;
        float twist = sin(phase);
        float center = 0.759 + 0.046 * cos(phase * 2.0 + 0.92)
                     + 0.04 * sin(2.0 * a + t * 0.48) + 0.022 * bass;
        float span = (0.134 + 0.043 * bass) * sqrt(0.008 + twist * twist);
        float d = r - center;
        float edge = abs(d) - span;
        float u = d / span;
        // 用连续相位一次求出整束细线，线距小于像素时平滑过渡到柔光。
        float lane = (u + 1.0) * 8.0;
        float footprint = max(fwidth(lane), 0.01);
        float line = abs(fract(lane + 0.5) - 0.5);
        float threads = 1.0 - smoothstep(0.028, 0.06 + 0.75 * footprint, line);
        threads = mix(threads, 0.30, smoothstep(0.28, 0.85, footprint));
        float ribbon = 1.0 - smoothstep(-aa, aa * 1.6, edge);
        float envelope = smoothstep(0.525, 0.59, r) * (1.0 - smoothstep(0.926, 0.965, r));
        float fold = lensLine(twist, 0.27);
        float halo = lensLine(d, span * 0.85 + 0.021);
        float3 glass = float3(0.014, 0.022, 0.042) + tint * (0.17 + 0.077 * dir.x - 0.05 * dir.y);
        float3 light = mix(tint, float3(0.82, 0.94, 1.0), 0.23 + 0.52 * fold);
        float intensity = 0.19 * halo + 0.66 * fold * halo
                        + ribbon * threads * (0.66 + 0.27 * cos(u * 3.1 + phase))
                        + 0.50 * lensLine(edge, max(0.002, aa)) + 0.12 * bass * halo;
        return glass + envelope * light * intensity;
    }

    float3 eclipseSurface(float r, float2 dir, float3 tint, float t, float aa) {
        float phase = 2.55 + t * 0.35;
        float arc = saturate(0.5 + 0.5 * dot(dir, float2(cos(phase), sin(phase))));
        float focus = arc * arc * arc;
        float depth = smoothstep(0.49, 0.99, r);
        float3 glass = float3(0.048, 0.012, 0.048) + tint * tint * (0.14 + 0.18 * depth);
        float3 ember = tint * tint * (focus * (0.17 + 0.74 * depth));
        float rim = lensLine(r - 0.967, 0.032 + focus * 0.038);
        float peak = focus * focus * rim;
        float3 flare = tint * focus * rim * 0.88 + (tint + 0.22) * (0.86 * peak * peak);
        // 刻面固定在玻璃上，光经过时才浮现。缩略图里降低刻面密度带来的闪烁。
        float flute = 0.5 + 0.5 * cos(320.0 * atan2(dir.y, dir.x));
        float detail = 1.0 - smoothstep(0.005, 0.010, aa);
        flare += (tint + 0.35) * peak * flute * detail * smoothstep(0.83, 0.93, r) * 0.32;
        return glass + ember + flare;
    }

    float3 turntableCollar(float2 dir) {
        return float3(0.62, 0.65, 0.69) + 0.27 * dot(dir, float2(-0.67, -0.742));
    }

    // 只重染颜料。保留明暗、底材和原色中偏离主色的细节。
    float3 pigmentTint(float3 pigment, float3 tint, float3 original, float concentration) {
        float peak = max(pigment.r, max(pigment.g, pigment.b));
        float strength = max(tint.r, max(tint.g, tint.b));
        float3 hue = tint / max(strength, 0.01);
        float3 recolored = peak * (0.36 + 0.64 * strength) * (0.16 + 0.84 * hue);
        float shift = saturate(length(tint - original) * 1.8);
        return mix(pigment, recolored, shift * concentration);
    }

    float3 pressedSurface(int mode, float r, float2 dir, float2 local, float3 tint, float3 original,
                          float t, float aa, texture2d<float> material) {
        constexpr sampler paper(filter::linear, mip_filter::linear, address::clamp_to_edge);
        float scale = mode == 12 ? 0.525 : 0.50;
        float lod = max(0.0, log2(aa * scale * float(material.get_width())) - 0.25);
        float3 paint = material.get_width() > 1
            ? material.sample(paper, 0.5 + local * scale, level(lod)).rgb
            : tint * (0.5 + 0.25 * dir.y);

        // 沟槽与光源的相对方向取自屏幕，墨层、笔锋和镶片则与中心封面共用旋转坐标。
        float lightAngle = (mode == 12 ? -0.91 : -2.29) + 0.09 * sin(0.6 * t);
        float2 key = float2(cos(lightAngle), sin(lightAngle));
        float incidence = dot(dir, key);
        float keyLight = lensLine(1.0 - incidence, 0.022);
        float fillLight = lensLine(1.0 + incidence, 0.032);
        float gloss = keyLight + 0.48 * fillLight;
        float detail = 1.0 - smoothstep(0.003, 0.007, aa);
        float grain = 0.50 * sin(r * 583.0) + 0.23 * sin(r * 323.0)
                    + detail * (0.45 * sin(r * 1017.0) + 0.31 * sin(r * 818.0));
        grain *= 1.0 - smoothstep(0.007, 0.015, aa);
        float grooves = (0.96 + 0.26 * grain) * smoothstep(0.357, 0.384, r);
        float3 base;
        if (mode == 10) {
            float density = saturate((0.92 - paint.r) * 1.18);
            paint = mix(paint, float3(dot(paint, float3(0.24, 0.60, 0.16))), 0.095);
            base = pigmentTint(paint, tint, original, density);
            float vein = saturate((paint.g - paint.r) * 2.4);
            float bleed = sin(11.0 * r - 1.06 * t + 3.8 * density + 4.0 * local.y);
            base *= 0.985 + 0.12 * bleed * vein;
            base += (0.25 + tint * 0.44) * vein * lensLine(bleed - 1.0, 0.18) * 0.14;
            base += gloss * grooves * (0.13 + 0.13 * density) * smoothstep(0.43, 0.94, r);
        } else if (mode == 11) {
            paint.gb = paint.gb * float2(0.80, 0.91) + paint.r * float2(0.00, 0.067);
            base = pigmentTint(paint, tint, original, 0.94);
            float bristle = smoothstep(0.26, 0.99, paint.r);
            float sweep = 3.85 - 1.68 * sin(t * 0.84 + r * 1.2 - 0.25);
            float glint = lensLine(1.0 - dot(local / r, float2(cos(sweep), sin(sweep))), 0.059);
            base *= 0.94 + 0.06 * bristle;
            base += bristle * glint * (0.10 + 0.31 * paint.g) * (0.32 + tint * 0.64);
            base += (0.047 + 0.074 * gloss) * float3(1.0, 0.65, 0.72) * grooves;
        } else {
            float nacre = smoothstep(0.08, 0.37, paint.g);
            float relief = 7.0 * (paint.r - paint.b) + 2.8 * paint.g;
            float phase = 6.0 * local.x - 5.0 * local.y + relief + t * 1.28;
            float3 interference = cos(phase + float3(0.0, 2.1, 4.2));
            float shine = lensLine(sin(phase * 0.50 + 1.7 * incidence), 0.39);
            paint = mix(paint, float3(dot(paint, float3(0.28, 0.51, 0.21))), 0.36);
            float3 shell = pigmentTint(paint, tint, original, 0.83);
            shell *= 0.78 + 0.22 * shine + 0.062 * interference;
            shell += 0.09 * shine;
            float edgeLight = lensLine(1.0 - abs(dot(dir, float2(-key.y, key.x))), 0.018);
            float3 lacquer = float3(0.041, 0.050, 0.072)
                + float3(0.78, 0.86, 1.0) * grooves * (gloss + 0.55 * edgeLight) * (0.10 + 0.21 * r);
            base = mix(lacquer, shell, nacre);
        }
        base += grain * 0.017;
        base *= 1.0 - 0.26 * lensLine(r - 0.348, 0.019);
        float bevel = max(0.0023, aa * 0.71);
        base *= 1.0 - 0.34 * lensLine(r - 0.972, bevel * 1.9);
        base += (0.18 + 0.49 * gloss) * lensLine(r - 0.981, bevel);
        base *= 1.0 - 0.31 * smoothstep(0.982, 0.993, r);
        return saturate(mix(turntableCollar(dir), base, smoothstep(0.347 - aa, 0.347 + aa, r)));
    }

    float3 turntableSurface(int mode, float r, float2 dir, float2 local, float3 tint, float t, float bass, float aa) {
        float3 base;
        if (mode == 7) base = moonPearlSurface(r, local / max(r, 0.0001), tint, aa);
        else if (mode == 8) base = tidalSurface(r, dir, tint, t, bass, aa);
        else base = eclipseSurface(r, dir, tint, t, aa);

        float reflection = dot(dir, float2(-0.67, -0.742));
        float glint = lensLine(reflection - 1.0, 0.037) + 0.65 * lensLine(reflection + 1.0, 0.086);
        float bevel = max(0.0024, aa * 0.8);
        base *= 1.0 - 0.28 * lensLine(r - 0.969, bevel * 1.6);
        base += (0.09 + 0.63 * glint) * lensLine(r - 0.979, bevel);
        base *= 1.0 - 0.35 * smoothstep(0.982, 0.994, r);
        return saturate(mix(turntableCollar(dir), base, smoothstep(0.506 - aa, 0.506 + aa, r)));
    }
    """#
}
