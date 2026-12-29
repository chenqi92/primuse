#if os(tvOS)
import PrimuseKit
import SwiftUI

enum TVLyricsBackdrop {
    // 和专辑页共用同一张缩小的封底。模糊封面、动态色场无需再处理。
    static func softKey(source: PlayerBackdropSource, id: String) -> String? {
        source == .albumBack || source == .customImages ? "soft|" + id : nil
    }

    static func opacity(hasLyrics: Bool, isMusic: Bool) -> Double {
        isMusic ? (hasLyrics ? 1 : 0.18) : 0
    }
}

/// 播放页背景图那几层（`TVAmbientBackdrop` 铺图时用）：图按画面铺满裁切，盖一层按图的亮度加厚或减薄的
/// 保护渐变；深色外观下亮图再整幅压一层黑（`PlayerBackdropBrightnessPolicy`），免得浅色图在暗处刺眼。
/// 换图时新图连同它自己的渐变和压暗整层溶解进来盖在上一张上，溶解完才拿掉上一张
/// （`PlayerBackdropTransitionPolicy`），不再两张一起半透明、中途露出底下的色场；
/// 从暗图换到明显更亮的图时溶解放慢，上一张也跟着多垫一会儿。
struct TVBackdropImageStack: View {
    let image: CGImage?
    /// 图的身份，变了才算换图（同一张图重新解码不重播溶解）。
    let imageID: String?
    /// 后台估出的图的亮度（0…1），没有时不按亮度调。
    let luminance: Double?
    let softenedImage: CGImage?
    let lyricsOpacity: Double
    let isLight: Bool
    let strength: Double

    /// 正在显示的背景图层：最后一层在最上面。
    @State private var layers: [TVBackdropLayer] = []
    /// 最近一次换图的溶解时长，上一张按它垫够再拿掉。
    @State private var dissolveSeconds = PlayerBackdropTransitionPolicy.dissolveSeconds

    var body: some View {
        ZStack {
            Color.clear
            ForEach(layers) { layer in
                TVBackdropImageLayer(image: layer.image, softenedImage: layer.softenedImage, lyricsOpacity: lyricsOpacity,
                                     luminance: layer.luminance, isLight: isLight, strength: strength)
                    .transition(.opacity)
            }
        }
        .onChange(of: TVBackdropImageKey(id: imageID, image: image.map(ObjectIdentifier.init),
                                         softened: softenedImage.map(ObjectIdentifier.init)), initial: true) { old, new in
            // 第一次出现直接到位（以前也不淡入）；之后换图才溶解。
            updateLayers(animated: old != new)
        }
        .task(id: imageID) {
            let lifetime = PlayerBackdropBrightnessPolicy.previousLayerLifetime(dissolveSeconds: dissolveSeconds)
            try? await Task.sleep(for: .seconds(lifetime))
            guard !Task.isCancelled, layers.count > 1 else { return }
            // 上一张已经被新图整层盖住，直接拿掉，不占着那张 4K 解码图。
            layers.removeAll { $0.id != imageID }
        }
    }

    private func updateLayers(animated: Bool) {
        guard let image, let imageID else {
            withAnimation(animated ? .easeInOut(duration: 0.6) : nil) { layers.removeAll() }
            return
        }
        if layers.last?.id == imageID {
            // 同一张图重新解码：换上新的位图和它的亮度，不重播溶解。
            layers[layers.count - 1].image = image
            layers[layers.count - 1].softenedImage = softenedImage
            layers[layers.count - 1].luminance = luminance
            return
        }
        let layer = TVBackdropLayer(id: imageID, image: image, softenedImage: softenedImage, luminance: luminance)
        guard animated, !layers.isEmpty else {
            withAnimation(animated ? .easeInOut(duration: 0.6) : nil) { layers = [layer] }
            return
        }
        let seconds = PlayerBackdropBrightnessPolicy.dissolveSeconds(
            fromLuminance: layers.last?.luminance, toLuminance: luminance
        )
        dissolveSeconds = seconds
        layers.removeAll { $0.id == imageID }
        withAnimation(.easeInOut(duration: seconds)) {
            layers.append(layer)
        }
    }
}

private struct TVBackdropLayer: Identifiable {
    let id: String
    var image: CGImage
    var softenedImage: CGImage?
    var luminance: Double?
}

private struct TVBackdropImageKey: Equatable {
    let id: String?
    let image: ObjectIdentifier?
    let softened: ObjectIdentifier?
}

/// 背景图本身：按画面铺满裁切，盖一层上浅下深的保护渐变（底部是传输控件）；
/// 深色外观下亮图再整幅压一层黑。
struct TVBackdropImageLayer: View {
    let image: CGImage
    let softenedImage: CGImage?
    let lyricsOpacity: Double
    let luminance: Double?
    let isLight: Bool
    let strength: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func artwork(_ bitmap: CGImage, size: CGSize) -> some View {
        Image(decorative: bitmap, scale: 1)
            .resizable()
            .interpolation(.medium)
            .aspectRatio(CGFloat(image.width) / CGFloat(image.height), contentMode: .fill)
            .frame(width: size.width, height: size.height)
            .clipped()
    }

    var body: some View {
        let scrim = PlayerBackdropScrimPolicy.scrim(
            isLight: isLight,
            strength: strength,
            usesIncreasedContrast: false,
            imageLuminance: luminance
        )
        let extraDim = PlayerBackdropBrightnessPolicy.extraDimOpacity(
            imageLuminance: luminance, isLight: isLight, strength: strength
        )
        let base: Color = isLight ? .white : .black
        GeometryReader { geometry in
            ZStack {
                artwork(image, size: geometry.size)
                if let softenedImage {
                    // 保留原图纹理，歌词下方的明暗对比交给局部渐变。
                    artwork(softenedImage, size: geometry.size)
                        .mask {
                            LinearGradient(stops: [
                                .init(color: .clear, location: 0.30),
                                .init(color: .black.opacity(0.06), location: 0.42),
                                .init(color: .black.opacity(0.34), location: 0.64),
                                .init(color: .black.opacity(0.40), location: 0.76)
                            ], startPoint: .leading, endPoint: .trailing)
                        }
                        .overlay {
                            RadialGradient(
                                colors: [base.opacity(0.24), base.opacity(0.16), .clear],
                                center: UnitPoint(x: 0.72, y: 0.45),
                                startRadius: geometry.size.width * 0.09,
                                endRadius: geometry.size.width * 0.42
                            )
                        }
                        .opacity(lyricsOpacity)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: lyricsOpacity)
                }
                LinearGradient(
                    stops: [
                        .init(color: base.opacity(scrim.topOpacity), location: 0),
                        .init(color: base.opacity(scrim.middleOpacity), location: 0.5),
                        .init(color: base.opacity(scrim.bottomOpacity), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                if extraDim > 0 {
                    Color.black.opacity(extraDim)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            // 淡入时只改变合成后的透明度。图片和遮罩各自淡入会让底部先变亮再压暗。
            .compositingGroup()
        }
    }
}
#endif
