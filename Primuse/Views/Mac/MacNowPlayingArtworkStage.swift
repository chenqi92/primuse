#if os(macOS)
import PrimuseKit
import SwiftUI

/// Mac 普通窗口播放页的音乐封面/悬浮唱盘分支：将分支拆出以缩减 `MacNowPlayingView` 体量。
struct MacNowPlayingMusicArtworkStage: View {
    let song: Song
    let coverSize: CGFloat
    let coverRadius: CGFloat
    let showsImmersiveStage: Bool
    /// 播放页真的画在屏幕上(窗口没最小化、没被整个挡住):看不见时唱盘和封面动画都停下。
    let isRenderingVisible: Bool

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(PlayerAppearancePreferences.artworkStyleKey)
    private var artworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue

    private var isAwake: Bool {
        !showsImmersiveStage && isRenderingVisible && scenePhase == .active && controlActiveState != .inactive
    }

    var body: some View {
        let style = PlayerAppearancePreferences.artworkStyle(rawValue: artworkStyleRawValue)
        if style == .turntable && !player.isMusicVideoPlaybackActive {
            NowPlayingTurntableDeckView(
                subject: NowPlayingArtworkSwapSubject(song: song, coverRevision: player.coverRevision),
                renderSize: coverSize,
                isCoverPlacement: true,
                isPlaying: player.isPlaying,
                isSurfaceAwake: isAwake,
                loadsHighResolution: true,
                isLightAppearance: colorScheme == .light,
                enablesDirectTonearmGesture: true
            )
            .frame(width: coverSize, height: coverSize)
        } else {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: nil,
                cornerRadius: coverRadius,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                presentationRole: .animatedHero,
                animationRequiresPlayback: true,
                isPlaying: player.isPlaying,
                isAnimationVisible: isAwake
            )
            .artworkCrossfade()
            .aspectRatio(1, contentMode: .fit)
            .frame(width: coverSize, height: coverSize)
            .modifier(ArtworkCardStaticLook(
                subject: ArtworkCardGlowSubject(song: song, coverRevision: player.coverRevision),
                side: coverSize,
                cornerRadius: coverRadius,
                isAwake: player.isPlaying && isAwake
            ))
            .overlay(alignment: .bottom) {
                MusicVideoPreparationBadge(songID: song.id)
            }
        }
    }
}
#endif
