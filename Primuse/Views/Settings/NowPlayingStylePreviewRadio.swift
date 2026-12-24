#if os(iOS)
import PrimuseKit
import SwiftUI

// 「播放页样式与按钮」预览里的电台播放页(从 NowPlayingStylePreviewScreens.swift 分出来)。

/// 电台竖屏:台标、台名与正在播出、直播标签、上一台 / 停止 / 下一台、音量条,最下面那一排按「电台」那一页的
/// 顺序与显隐摆。版面照 `NowPlayingView.liveRadioLayout`。
struct RadioPreviewScreen: View {
    let context: NowPlayingPreviewContext

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(NowPlayingRadioControlLayout.storageKey) private var storage = ""
    @AppStorage(PlayerAppearancePreferences.showsVolumeBarKey)
    private var showsVolumeBar = PlayerAppearancePreferences.showsVolumeBarByDefault
    @AppStorage(PlayerAppearancePreferences.radioArtworkStyleKey)
    private var artworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(NowPlayingArtworkCardSize.radioKey) private var cardScale = NowPlayingArtworkCardSize.defaultScale
    @AppStorage(PlayerAppearancePreferences.radioPlayButtonStyleKey)
    private var playButtonStyleRawValue = NowPlayingPlayButtonStyle.filledCircle.rawValue
    @AppStorage(PlayerAppearancePreferences.radioSkipButtonStyleKey)
    private var skipButtonStyleRawValue = NowPlayingSkipButtonStyle.standard.rawValue
    @AppStorage(PlayerAppearancePreferences.controlTintKey)
    private var controlTintRawValue = NowPlayingControlTint.theme.rawValue
    @Environment(ThemeService.self) private var theme

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    var body: some View {
        let canvas = context.canvas
        let skipStyle = PlayerAppearancePreferences.skipButtonStyle(rawValue: skipButtonStyleRawValue)
        let radioPlayStyle = PlayerAppearancePreferences.playButtonStyle(rawValue: playButtonStyleRawValue)
        let radioAccent = nowPlayingPreviewAccent(
            appearance: appearance,
            theme: theme,
            controlTintRawValue: controlTintRawValue
        )
        let size = canvas.size
        let gap = NowPlayingView.portraitControlGap(forHeight: size.height)
        let layout = NowPlayingRadioControlLayout.decode(storage)
        let showsVolume = showsVolumeBar && layout.showsVolumeBar
        let scale = PlayerAppearancePreferences.artworkCardScale(cardScale, style: artworkStyleRawValue)
        let logoSide = NowPlayingArtworkCardSize.radioRegionSide(in: size, scale: scale)
        let fullBleedLogo = PlayerAppearancePreferences.artworkStyle(rawValue: artworkStyleRawValue).bleeds

        ZStack {
            PreviewPlayerBackdrop(song: nil)
                .previewBackdropBleed(canvas)

            VStack(spacing: 0) {
                if fullBleedLogo {
                    // 台标从屏幕顶端铺满整宽,最多画成正方形(照 `NowPlayingView.liveRadioFullBleedLogo`)。
                    GeometryReader { region in
                        PreviewFullBleedArtwork(
                            width: region.size.width,
                            height: region.size.height,
                            topSafeArea: canvas.topSafeArea,
                            appearance: appearance,
                            allowsTopSoftening: false
                        ) {
                            RadioStationPlaceholderArtwork()
                        }
                    }
                    .padding(EdgeInsets(top: 0, leading: -canvas.artworkBleedLeading, bottom: 0,
                                        trailing: -canvas.artworkBleedTrailing))
                    .frame(maxHeight: canvas.isPhone ? size.width : min(size.width, size.height * 0.55))
                    .layoutPriority(1)
                    .accessibilityHidden(true)
                } else {
                    Capsule()
                        .fill(appearance.tertiary)
                        .frame(width: 48, height: 5)
                        .playerGrabberVisibility()
                        .padding(.top, canvas.topSafeArea + 6)

                    Spacer(minLength: 12)

                    NowPlayingRadioArtworkCard(maximumSide: logoSide, scale: scale) { side in
                        RadioStationPlaceholderArtwork()
                            .clipShape(RoundedRectangle(cornerRadius: max(18, side * 0.06), style: .continuous))
                    }
                    .layoutPriority(1)
                    .accessibilityHidden(true)
                }

                Spacer(minLength: 22)

                VStack(spacing: 8) {
                    Text("player_preview_sample_station")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(appearance.primary)
                        .lineLimit(1)
                    Text("player_preview_sample_station_now")
                        .font(.body)
                        .foregroundStyle(appearance.secondary)
                        .lineLimit(2)
                    HStack(spacing: 7) {
                        Circle()
                            .fill(.red)
                            .frame(width: 8, height: 8)
                        Text("live_badge")
                            .font(.caption.weight(.bold))
                        Text(verbatim: "· 12:34")
                            .font(.caption)
                            .monospacedDigit()
                    }
                    .foregroundStyle(appearance.primary)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .accessibilityHidden(true)

                HStack(spacing: 38) {
                    Image(systemName: skipStyle.symbol(forward: false))
                        .font(skipStyle.compactFont(pairedWith: radioPlayStyle, scale: canvas.transportSizes.scale))
                        .frame(width: 44, height: 44)
                    ZStack {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: CGFloat(canvas.transportSizes.scaled(68))))
                            .opacity(0)
                        NowPlayingPlayPauseFace(
                            style: PlayerAppearancePreferences.playButtonStyle(rawValue: playButtonStyleRawValue),
                            showsPause: true,
                            diameter: CGFloat(canvas.transportSizes.scaled(68)),
                            tint: appearance.primary,
                            stops: true
                        )
                    }
                    Image(systemName: skipStyle.symbol(forward: true))
                        .font(skipStyle.compactFont(pairedWith: radioPlayStyle, scale: canvas.transportSizes.scale))
                        .frame(width: 44, height: 44)
                }
                .foregroundStyle(appearance.primary)
                .padding(.top, 20)
                .accessibilityHidden(true)

                if showsVolume {
                    PreviewVolumeRow(primary: appearance.primary, iconTint: appearance.tertiary, fillTint: radioAccent)
                        .frame(maxWidth: 460)
                        .padding(.horizontal, 36)
                        .padding(.top, 14 + gap)
                }

                HStack(spacing: 0) {
                    // 横竖屏切换只在手机上有。
                    ForEach(layout.visibleItems.filter { $0 != .orientation || canvas.isPhone }) { item in
                        bottomItem(item)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: 420)
                .padding(.horizontal, 24)
                .padding(.top, 14 + (showsVolume ? 0 : gap))
                .padding(.bottom, max(canvas.bottomSafeArea, 16))
                .accessibilityHidden(true)
            }
            .previewContentInsets(canvas)
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func bottomItem(_ item: NowPlayingRadioControlItem) -> some View {
        if item == .info {
            Text(verbatim: "MP3 · 128 kbps")
                .font(.caption2)
                .foregroundStyle(appearance.faint)
                .lineLimit(1)
                .fixedSize()
        } else {
            Image(systemName: Self.symbol(item))
                .font(.system(size: 17))
                .foregroundStyle(appearance.secondary)
                .frame(width: 36, height: 36)
        }
    }

    private static func symbol(_ item: NowPlayingRadioControlItem) -> String {
        switch item {
        case .share: "square.and.arrow.up"
        case .history: "clock.arrow.circlepath"
        case .sleepTimer: "moon.zzz"
        default: item.editorSymbol
        }
    }
}
#endif
