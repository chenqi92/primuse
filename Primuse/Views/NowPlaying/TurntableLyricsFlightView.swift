import PrimuseKit
import SwiftUI

/// 歌词页顶上的小封面位。
struct TurntableCompactSlot: Equatable {
    var rect: CGRect
    var cornerRadius: CGFloat
    var shadowOpacity: Double
    var shadowRadius: CGFloat
    var shadowY: CGFloat
}

extension TurntableCompactSlot {
    init(rect: CGRect, cornerRadius: CGFloat, shadow: LyricsArtworkShadow) {
        self.init(rect: rect, cornerRadius: cornerRadius, shadowOpacity: shadow.opacity, shadowRadius: shadow.radius, shadowY: shadow.y)
    }
}

/// 唱盘样式的大封面:封面位画唱盘,歌词页画小封面,两头之间由 `TurntableLyricsMotion` 走转场。
///
/// 唱盘和小封面都一直挂着,换手时只改透明度,来回切不用重建 Metal 图层。
struct NowPlayingTurntableFlightView: View {
    let subject: NowPlayingArtworkSwapSubject
    let rect: CGRect
    let cornerRadius: CGFloat
    let shadow: LyricsArtworkShadow
    let shadowCornerRadius: CGFloat
    let renderSize: CGFloat
    let isCoverPlacement: Bool
    let isPlaying: Bool
    let isSurfaceAwake: Bool
    let loadsHighResolution: Bool
    let isLightAppearance: Bool
    var tonearmInteraction: TurntableTonearmInteraction? = nil
    let presentation: NowPlayingLyricsPresentation
    /// 歌词一直挂着的版面里,两头的位置随时都知道;别的版面只知道现在这一头。
    let sharesLyrics: Bool
    let coverSlot: CGRect?
    let compactSlot: TurntableCompactSlot?

    @AppStorage(TurntableLyricsTransitionStyle.storageKey) private var styleRawValue = TurntableLyricsTransitionStyle.defaultValue.rawValue
    @Environment(ThemeService.self) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var pressing = TurntablePressingPreferences()
    @State private var lastCoverRect: CGRect?

    private var coverRect: CGRect? { isCoverPlacement ? rect : coverSlot ?? lastCoverRect }

    private var compact: TurntableCompactSlot? {
        isCoverPlacement ? compactSlot : TurntableCompactSlot(rect: rect, cornerRadius: cornerRadius, shadow: shadow)
    }

    private var deck: TurntableDeckInputs? {
        coverRect.map {
            TurntableDeckInputs(
                subject: subject, rect: $0, isPlaying: isPlaying, isSurfaceAwake: isSurfaceAwake,
                loadsHighResolution: loadsHighResolution, isLightAppearance: isLightAppearance
            )
        }
    }

    private var style: TurntableLyricsTransitionStyle { .init(storedValue: styleRawValue) }

    #if os(iOS)
    var body: some View {
        let motion = presentation.turntable
        let drawsBehindLyrics = sharesLyrics && style == .horizon
        ZStack {
            if let deck, !drawsBehindLyrics {
                TurntableDeckLayer(motion: motion, deck: deck)
            }
            if let compact {
                compactCover(compact)
                    .opacity(motion.restsInLyrics ? 1 : 0)
                    .animation(motion.restFade, value: motion.restsInLyrics)
            }
            TurntableLyricsStage(motion: motion)
        }
        .onAppear { follow(motion) }
        .onChange(of: drawsBehindLyrics ? deck : nil) { follow(motion) }
        .onChange(of: setup) { follow(motion) }
        .onDisappear { motion.detach() }
    }

    private func follow(_ motion: TurntableLyricsMotion) {
        if isCoverPlacement, lastCoverRect != rect { lastCoverRect = rect }
        if style == .groove { TurntableGrooveRenderer.prepare() }
        motion.interaction = tonearmInteraction
        let behind = sharesLyrics && style == .horizon ? deck : nil
        if motion.deckBehindLyrics != behind { motion.deckBehindLyrics = behind }
        if let setup, motion.setup != setup { motion.update(setup) }
    }

    private var setup: TurntableLyricsSetup? {
        guard let coverRect else { return nil }
        let pressed = pressing.style.resolved(seed: NowPlayingTurntableDeckView.pressingSeed(for: subject.song))
        let colors = pressing.colors(fallback: VinylPressingColors(
            primary: theme.artworkAccentColor, secondary: theme.artworkSecondaryAccent, smoke: theme.artworkDarkAccent, highlight: .white
        ))
        return TurntableLyricsSetup(
            coverRect: coverRect, compactRect: compact?.rect, compactCornerRadius: compact?.cornerRadius ?? 0,
            isCoverPlacement: isCoverPlacement, sharesLyrics: sharesLyrics, style: style, labelRatio: Self.labelRatio(pressed),
            isAwake: isSurfaceAwake, isPlaying: isPlaying, isLight: isLightAppearance, reduceMotion: reduceMotion,
            lead: VinylPressingColors.jewelRGB(colors.primary, colorScheme: colorScheme, fallback: SIMD3(0.95, 0.55, 0.42)),
            tail: VinylPressingColors.jewelRGB(colors.secondary, colorScheme: colorScheme, fallback: SIMD3(0.8, 0.42, 0.62))
        )
    }

    /// 与着色器里的 `labelR` 一致。
    private static func labelRatio(_ style: VinylPressingStyle) -> CGFloat {
        let index = style.metalShaderIndex
        if index == VinylPressingStyle.pictureDisc.metalShaderIndex { return 1 }
        return index >= 10 ? 0.34 : index >= 7 ? 0.5 : 0.368
    }
    #else
    var body: some View {
        if isCoverPlacement {
            let side = max(min(rect.width, rect.height), 1)
            NowPlayingTurntableDeckView(
                subject: subject, renderSize: side, isCoverPlacement: true, isPlaying: isPlaying, isSurfaceAwake: isSurfaceAwake,
                loadsHighResolution: loadsHighResolution, isLightAppearance: isLightAppearance, tonearmInteraction: tonearmInteraction
            )
            .frame(width: side, height: side)
            .position(x: rect.midX, y: rect.midY)
            .transaction { $0.animation = nil }
        } else if let compact {
            compactCover(compact)
        }
    }
    #endif

    private func compactCover(_ slot: TurntableCompactSlot) -> some View {
        NowPlayingTurntableDeckView(
            subject: subject, renderSize: renderSize, isCoverPlacement: false, isPlaying: false, isSurfaceAwake: false,
            loadsHighResolution: loadsHighResolution, isLightAppearance: isLightAppearance
        )
        .modifier(LyricsArtworkMotion(flight: LyricsArtworkFlight(
            rect: slot.rect, cornerRadius: slot.cornerRadius,
            shadow: .init(opacity: slot.shadowOpacity, radius: slot.shadowRadius, y: slot.shadowY),
            bottomFade: 0, trailingFade: 0, renderSize: renderSize, usesShadowSprite: true, shadowCornerRadius: shadowCornerRadius
        ), usesCompositorTransform: false))
    }
}
