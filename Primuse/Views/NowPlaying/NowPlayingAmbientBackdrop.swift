import PrimuseKit
import SwiftUI

/// 播放页背景:封面取色的色场(或流动色彩)、声音律动、明暗两种遮罩,以及铺在最上面的背景图
/// (封面模糊 / 专辑封底 / 自选图片)。播放页和设置里「播放页样式与按钮」那张预览共用,
/// 预览里看到的就是播放页的背景。
struct NowPlayingAmbientBackdrop: View {
    /// 色场的底色,和封面色铺多浓,两端各调过一套:iPhone 的播放页占满整屏,颜色给得足;Mac 的播放页挨着
    /// 侧栏,侧栏按这里约一半的浓度染色(`MacSidebarPlayerTint`),淡一档,底色用窗口自己的。
    private struct Tone {
        let base: Color
        let artworkAccent: Double
        let artworkLowerAccent: Double
        let fallbackAccent: Double
        let fallbackLowerAccent: Double
        /// 浅色外观「氛围强度」拉满时想要的浓度;实际还要过 `NowPlayingLightAmbientPolicy` 的深色字下限。
        let vividLight: NowPlayingLightAmbientLevels

        init(_ appearance: NowPlayingAppearance) {
            #if os(macOS)
            let isLight = appearance.isLight
            base = isLight ? PMColor.bg : PMColor.ambientDarkBase
            artworkAccent = isLight ? 0.34 : 0.74
            artworkLowerAccent = isLight ? 0.22 : 0.58
            fallbackAccent = isLight ? 0.12 : 0.32
            fallbackLowerAccent = isLight ? 0.08 : 0.24
            vividLight = appearance.contrast == .increased
                ? NowPlayingLightAmbientLevels(
                    primaryOpacity: 0.56, secondaryOpacity: 0.40, overlayTopOpacity: 0.20, overlayBottomOpacity: 0.08
                )
                : NowPlayingLightAmbientLevels(
                    primaryOpacity: 0.72, secondaryOpacity: 0.52, overlayTopOpacity: 0.06, overlayBottomOpacity: 0
                )
            #else
            base = appearance.backgroundBase
            artworkAccent = appearance.artworkAccentOpacity
            artworkLowerAccent = appearance.artworkLowerAccentOpacity
            fallbackAccent = appearance.fallbackAccentOpacity
            fallbackLowerAccent = appearance.fallbackLowerAccentOpacity
            vividLight = appearance.vividLightAmbientLevels
            #endif
        }
    }

    @Environment(\.playerBackdropMode) private var previewBackdropMode
    private enum AmbientBackdropTuning {
        static let transitionDuration = 0.5
    }

    let song: Song?
    let isPlaying: Bool
    /// 播放页是正在看的那一面:色场与律动的动画时钟、背景图轮播只在这时走。
    let isSurfaceVisible: Bool
    let isSceneActive: Bool
    /// 入场动画结束前不开始读盘解码背景图。
    let allowsImageLoading: Bool
    /// 拖动整页、收进迷你条途中先停下动画。在这一层里读，开始拖、开始收起时只重算背景。
    var motion: NowPlayingSurfaceMotion? = nil
    var mode: PlayerBackdropMode = .music

    @Environment(ThemeService.self) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(AppThemePreferences.ambientStrengthKey)
    private var ambientStrength = AppThemePreferences.defaultAmbientStrength

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    var body: some View {
        let isSurfaceVisible = isSurfaceVisible && !(motion?.isHeld ?? false)
        let tone = Tone(appearance)
        let strength = AppThemePreferences.normalizedAmbientStrength(ambientStrength)
        let mode = previewBackdropMode ?? mode
        let store = PlayerBackdropSettingsStore.shared
        let settings = store.settings(for: mode)
        let backdropSource = settings.effectiveSource(hasCustomImages: store.hasCustomImages)
        let usesLiquid = backdropSource == .liquid
        let usesMesh = backdropSource == .coverAmbient
            && settings.ambientStyle == .mesh
        let usesVividMesh = PlayerAppearancePreferences.usesVividMesh(
            enabled: settings.vividMesh ?? false, source: backdropSource,
            style: settings.ambientStyle
        ) && !appearance.isLight
        let meshPalette = usesVividMesh
            ? MeshBackdropPalettePolicy.vividPalette(from: theme.liquidPalette,
                usesIncreasedContrast: colorSchemeContrast == .increased)
            : theme.liquidPalette
        let hasArtworkTheme = theme.hasArtworkAmbient
            || (usesMesh && theme.coverDrivenAmbient && !theme.artworkLiquidPalette.isEmpty)
        let meshLuma = MeshBackdropPalettePolicy.minimumLuma(in: meshPalette)
        var accentOpacity = usesVividMesh ? strength : (hasArtworkTheme
            ? tone.artworkAccent
            : tone.fallbackAccent) * strength
        var lowerAccentOpacity = (hasArtworkTheme
            ? tone.artworkLowerAccent
            : tone.fallbackLowerAccent) * strength
        var lightOverlay = AmbientLightOverlayPolicy.resolve(
            hasArtworkTheme: hasArtworkTheme,
            usesIncreasedContrast: colorSchemeContrast == .increased,
            strength: strength
        )
        // 浅色外观把氛围强度调过默认值:背景往封面颜色上靠,封面色太深时停在深色字还看得清的地方(#69)。
        if appearance.isLight, hasArtworkTheme, !usesLiquid,
           strength > AppThemePreferences.defaultAmbientStrength {
            let defaultStrength = AppThemePreferences.defaultAmbientStrength
            let defaultOverlay = AmbientLightOverlayPolicy.resolve(
                hasArtworkTheme: true,
                usesIncreasedContrast: colorSchemeContrast == .increased,
                strength: defaultStrength
            )
            let levels = NowPlayingLightAmbientPolicy.levels(
                atDefault: NowPlayingLightAmbientLevels(
                    primaryOpacity: tone.artworkAccent * defaultStrength,
                    secondaryOpacity: tone.artworkLowerAccent * defaultStrength,
                    overlayTopOpacity: defaultOverlay.topOpacity,
                    overlayBottomOpacity: defaultOverlay.bottomOpacity
                ),
                vivid: tone.vividLight,
                strength: strength,
                defaultStrength: defaultStrength,
                primaryLuma: usesMesh ? meshLuma : theme.artworkAccentLuma,
                secondaryLuma: usesMesh ? meshLuma : theme.artworkSecondaryLuma,
                usesIncreasedContrast: colorSchemeContrast == .increased
            )
            accentOpacity = levels.primaryOpacity
            lowerAccentOpacity = levels.secondaryOpacity
            lightOverlay = AmbientLightOverlay(
                topOpacity: levels.overlayTopOpacity,
                bottomOpacity: levels.overlayBottomOpacity
            )
        }
        if usesMesh, appearance.isLight {
            accentOpacity = MeshBackdropPalettePolicy.lightOpacity(
                requested: accentOpacity,
                palette: meshPalette,
                overlayOpacity: min(lightOverlay.topOpacity, lightOverlay.bottomOpacity),
                usesIncreasedContrast: colorSchemeContrast == .increased
            )
        }
        let darkOverlay = NowPlayingAmbientLegibilityPolicy.darkOverlay(
            paletteLuminance: usesMesh
                ? MeshBackdropPalettePolicy.maximumLuminance(in: meshPalette)
                : theme.artworkLuminance,
            primaryOpacity: accentOpacity,
            secondaryOpacity: lowerAccentOpacity,
            usesIncreasedContrast: colorSchemeContrast == .increased
        )

        return ZStack {
            if usesLiquid {
                // 转屏时露出的区域沿用播放页底色。
                NowPlayingRotationTintedBase(
                    base: tone.base,
                    rotationFill: tone.base.mix(with: theme.accentColor, by: min(accentOpacity * 0.5, 1))
                )
                LiquidArtworkBackdrop(
                    palette: meshPalette,
                    isLight: appearance.isLight,
                    strength: strength,
                    isVisible: isSurfaceVisible,
                    isSceneActive: isSceneActive,
                    isPlaying: isPlaying && settings.motion.flows,
                    usesVividPalette: usesVividMesh
                )
                // 开关切换时不把普通调色板的高亮颜色带进无深色遮罩的 Mesh。
                .id(usesVividMesh)
            } else {
                AdaptiveNowPlayingBackdrop(
                    baseColor: tone.base,
                    primaryAccent: theme.accentColor,
                    secondaryAccent: theme.secondaryAccent,
                    darkAccent: theme.darkAccent,
                    primaryOpacity: accentOpacity,
                    secondaryOpacity: lowerAccentOpacity,
                    hasArtworkPalette: hasArtworkTheme,
                    // 背景图铺满时色场被盖住，停掉它的动画时钟。
                    isVisible: isSurfaceVisible && !PlayerBackdropResolver.shared.isShowingImage,
                    isSceneActive: isSceneActive,
                    isPlaying: isPlaying && settings.motion.flows,
                    paletteVibrancy: theme.artworkVibrancy,
                    paletteLuminance: theme.artworkLuminance,
                    meshPalette: usesMesh ? meshPalette : [],
                    usesVividPalette: usesVividMesh
                )
            }

            if settings.motion.pulses && (usesLiquid || backdropSource == .coverAmbient) {
                PlayerVisualizerBackdrop(
                    style: .spectrum,
                    primary: theme.accentColor, secondary: theme.secondaryAccent, deep: theme.darkAccent,
                    isLight: appearance.isLight, strength: strength,
                    isVisible: isSurfaceVisible, isSceneActive: isSceneActive,
                    bassPulseSensitivity: settings.bassSensitivity
                )
            }

            if backdropSource == .visualizer {
                // 设置里选了「声音律动」:色场上再画一层跟着声音动的频谱、波形或星尘(#312)。
                // 压在下面两层遮罩底下,字的对比度照旧由遮罩保证。
                PlayerVisualizerBackdrop(
                    style: settings.visualizerStyle,
                    primary: theme.accentColor,
                    secondary: theme.secondaryAccent,
                    deep: theme.darkAccent,
                    isLight: appearance.isLight,
                    strength: strength,
                    isVisible: isSurfaceVisible,
                    isSceneActive: isSceneActive
                )
            }

            if appearance.isLight {
                // Keep a stable light surface for dark controls without
                // washing the cover-driven hue back to near-neutral.
                LinearGradient(
                    colors: [
                        .white.opacity(lightOverlay.topOpacity),
                        .white.opacity(lightOverlay.bottomOpacity)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else if !usesVividMesh {
                // Bright covers receive a little more local protection while
                // the extracted color field remains visible around the art.
                LinearGradient(
                    stops: [
                        .init(
                            color: .black.opacity(darkOverlay.topOpacity),
                            location: 0
                        ),
                        .init(
                            color: .black.opacity(darkOverlay.middleOpacity),
                            location: 0.56
                        ),
                        .init(
                            color: .black.opacity(darkOverlay.bottomOpacity),
                            location: 1
                        )
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }

            // 设置里选了封面模糊 / 专辑封底 / 自选图片时铺在色场上面。
            PlayerBackdropImageHost(
                song: song,
                isLight: appearance.isLight,
                strength: strength,
                usesIncreasedContrast: colorSchemeContrast == .increased,
                isSurfaceVisible: isSurfaceVisible && isSceneActive,
                allowsLoading: allowsImageLoading,
                isPlaying: isPlaying
            )
            .environment(\.playerBackdropMode, mode)
        }
        .animation(
            .easeInOut(duration: AmbientBackdropTuning.transitionDuration),
            value: theme.colorID
        )
        .allowsHitTesting(false)
    }
}
