import CoreGraphics
import Foundation
import PrimuseKit
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
struct TurntablePressingPreferences: DynamicProperty {
    @AppStorage(VinylPressingStyle.storageKey) private var sharedValue = ""
    @AppStorage(VinylPressingStyle.turntableStorageKey) private var selection = ""
    @AppStorage(VinylPressingStyle.turntableCoverRotatesKey)
    var rotatesCover = VinylPressingStyle.turntableCoverRotatesByDefault
    @AppStorage(VinylPressingStyle.moonPearl.tintStorageKey) private var pearl = ""
    @AppStorage(VinylPressingStyle.tidalWave.tintStorageKey) private var tide = ""
    @AppStorage(VinylPressingStyle.solarEclipse.tintStorageKey) private var eclipse = ""
    @AppStorage(VinylPressingStyle.celadonInk.tintStorageKey) private var celadon = ""
    @AppStorage(VinylPressingStyle.vermilionBrush.tintStorageKey) private var vermilion = ""
    @AppStorage(VinylPressingStyle.midnightNacre.tintStorageKey) private var nacre = ""

    var style: VinylPressingStyle {
        .turntableSelection(rawValue: selection, sharedValue: sharedValue)
    }

    var binding: Binding<VinylPressingStyle> {
        Binding(snapshot: style, set: { selection = $0.rawValue })
    }

    var tint: Binding<String>? {
        switch style {
        case .moonPearl: $pearl
        case .tidalWave: $tide
        case .solarEclipse: $eclipse
        case .celadonInk: $celadon
        case .vermilionBrush: $vermilion
        case .midnightNacre: $nacre
        default: nil
        }
    }

    func colors(fallback: @autoclosure () -> VinylPressingColors) -> VinylPressingColors {
        guard let tint, let base = style.defaultTintHex else { return fallback() }
        let color = Color(hex: AppThemePreferences.normalizedHex(tint.wrappedValue, fallback: base))
        let light = style == .moonPearl || style == .celadonInk
        return VinylPressingColors(
            primary: color,
            secondary: light ? .white : color.opacity(0.5),
            smoke: light ? Color(white: 0.93) : Color(white: 0.08)
        )
    }
}

struct TurntableTintControls: View {
    @Binding var hex: String
    let defaultHex: String

    var body: some View {
        let current = AppThemePreferences.normalizedHex(hex, fallback: defaultHex)
        HStack(spacing: 12) {
            Button {
                hex = ""
            } label: {
                Label("Restore Defaults", systemImage: "arrow.counterclockwise")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(current == defaultHex)
            .accessibilityIdentifier("turntableResetTint")
            ColorPicker("vinyl_pressing_color", selection: Binding(
                snapshot: Color(hex: current),
                set: { hex = AppThemePreferences.hex(from: $0) }
            ), supportsOpacity: false)
            .labelsHidden()
            .accessibilityIdentifier("turntableTintPicker")
        }
    }
}

struct VinylPressingStyleSettingsRow: View {
    private var pressing = TurntablePressingPreferences()

    var body: some View {
        VinylPressingMenuPicker(selection: pressing.binding, styles: VinylPressingStyle.allCases)
            .accessibilityIdentifier("playerVinylPressingStylePicker")
        if let tint = pressing.tint, let base = pressing.style.defaultTintHex {
            LabeledContent("vinyl_pressing_color") {
                TurntableTintControls(hex: tint, defaultHex: base).id(pressing.style)
            }
        }
        Toggle("vinyl_cover_rotates", isOn: pressing.$rotatesCover)
            .accessibilityIdentifier("playerTurntableCoverRotatesToggle")
    }
}

/// 只在声纹可见且正在播放时请求低音。没有可读取的音源时，盘面仍按播放时钟流动。
private struct TurntableBassFeed: View {
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?
    @Environment(AudioVisualizerService.self) private var visualizer: AudioVisualizerService?
    @State private var owner = UUID()
    @State private var canListen = Self.permitsListening

    private static var permitsListening: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && PlayerBackdropPowerPolicy.current().permitsAnimation
    }

    var body: some View {
        let available = canListen && player?.isPlaying == true && player?.castingRenderer == nil
            && player?.hasRealtimeVisualizerFeed(unavailableSongID: nil) == true
        let songID = available ? player?.currentSong?.id : nil
        Color.clear
            .allowsHitTesting(false)
            .task(id: songID) {
                guard let visualizer else { return }
                guard let player, let songID else {
                    visualizer.release(owner: owner)
                    return
                }
                let pacing = ImmersiveFrameRateMode.fps30.spectrumPacing(
                    displayMaximumFramesPerSecond: ImmersiveDisplayRefresh.maximumFramesPerSecond
                )
                for attempt in 0...1 {
                    if attempt > 0 { try? await Task.sleep(for: .milliseconds(350)) }
                    guard !Task.isCancelled, player.currentSong?.id == songID else { return }
                    if player.attachRealtimeVisualizer(visualizer, owner: owner, pacing: pacing, feed: .bassPulse) {
                        return
                    }
                    visualizer.release(owner: owner)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                canListen = Self.permitsListening
            }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                canListen = Self.permitsListening
            }
            .onDisappear { visualizer?.release(owner: owner) }
    }
}

/// 换歌后、加载任务启动前，上一张图仍可供退场动画使用，但不能写入新歌的纹理缓存。
struct TurntableCover {
    let key: String
    let image: CGImage

    func matching(_ requestKey: String?) -> Self? {
        key == requestKey ? self : nil
    }
}

extension NowPlayingArtworkSwapSubject {
    var turntableCoverKey: String? {
        guard let song else { return nil }
        return ArtworkSourceRequestIdentity.key(
            songID: song.id, artworkReference: song.coverArtFileName, sourceID: song.sourceID,
            filePath: song.filePath, fileFormat: song.fileFormat.rawValue, revision: String(coverRevision)
        )
    }

    @MainActor
    func resolveTurntableCover(using sources: SourceManager?) async -> TurntableCover? {
        guard let song, let sources, let key = turntableCoverKey else { return nil }
        let image = await CachedArtworkView.resolveImage(
            coverRef: song.coverArtFileName, songID: song.id, size: 512, sourceID: song.sourceID,
            filePath: song.filePath, fileFormat: song.fileFormat, sourceManager: sources,
            cacheDiscriminator: String(coverRevision)
        )
        guard !Task.isCancelled, let cgImage = image?.platformCGImage else { return nil }
        return TurntableCover(key: key, image: cgImage)
    }
}

/// 手机、平板与 Mac 普通模式共用的纯透明无底座悬浮光学唱盘：
/// - 圆盘外每一像素均为 `alpha = 0` 直接透出播放页流光背景，外缘采用深色光学全反射暗角收边（零白圈、零灰黑方底）；
/// - `CAMetalLayer` + `CAMetalDisplayLink` 与 UIKit 原生 120Hz `CADisplayLink` 唱臂驱动双路满帧同步，稳锁 ProMotion 120fps；
/// - 支持手动拨动摆针：往右挪到臂架旁即暂停，从臂架拨入盘面即落针续播。
struct NowPlayingTurntableDeckView: View {
    let subject: NowPlayingArtworkSwapSubject
    let renderSize: CGFloat
    let isCoverPlacement: Bool
    let isPlaying: Bool
    let isSurfaceAwake: Bool
    let loadsHighResolution: Bool
    let isLightAppearance: Bool
    var tonearmInteraction: TurntableTonearmInteraction? = nil
    var enablesDirectTonearmGesture = false

    @Environment(ThemeService.self) private var theme
    @Environment(SourceManager.self) private var sources: SourceManager?
    @Environment(AudioVisualizerService.self) private var visualizer: AudioVisualizerService?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var pressing = TurntablePressingPreferences()

    @State private var localInteraction = TurntableTonearmInteraction()
    @State private var displayedSubject: NowPlayingArtworkSwapSubject?
    @State private var displayedColors = VinylPressingColors(accent: .purple)
    @State private var resolvedCover: TurntableCover?
    @State private var outgoingGhost: OutgoingGhost?
    @State private var outgoingProgress: Double = 0
    @State private var incomingProgress: Double = 0
    @State private var activeSwapDirection: ArtworkSwapDirection?
    @State private var isArmLiftedForSwitch = false
    @State private var switchGeneration: UInt = 0

    private struct OutgoingGhost: Identifiable {
        let id: UInt
        let seed: String
        let colors: VinylPressingColors
        let coverImage: CGImage?
        let direction: ArtworkSwapDirection?
    }

    private var activeInteraction: TurntableTonearmInteraction {
        tonearmInteraction ?? localInteraction
    }

    private var pressingStyle: VinylPressingStyle {
        pressing.style
    }

    private var currentColors: VinylPressingColors {
        pressing.colors(fallback: VinylPressingColors(
            primary: theme.artworkAccentColor,
            secondary: theme.artworkSecondaryAccent,
            smoke: theme.artworkDarkAccent,
            highlight: .white
        ))
    }

    var body: some View {
        let platterCenter = CGPoint(x: renderSize * 0.452, y: renderSize * 0.512)
        let vinylDiameter = renderSize * 0.905
        let coverKey = isCoverPlacement ? subject.turntableCoverKey : nil
        let cover = resolvedCover?.matching(coverKey)
        let activeSubject = displayedSubject ?? subject
        let activeSeed = Self.pressingSeed(for: activeSubject.song)

        ZStack {
            if isCoverPlacement {
                if let ghost = outgoingGhost {
                    VinylOutgoingDiscGhostView(
                        style: pressingStyle,
                        seed: ghost.seed,
                        colors: ghost.colors,
                        diameter: vinylDiameter * 0.955,
                        coverImage: ghost.coverImage
                    )
                    .modifier(TurntableDiscSwapMotion(
                        progress: outgoingProgress,
                        direction: ghost.direction,
                        platterDiameter: Double(vinylDiameter)
                    ))
                    .position(platterCenter)
                    .zIndex(1)
                }

                VinylMetalDiscView(
                    style: pressingStyle,
                    seed: activeSeed,
                    colors: currentColors,
                    diameter: vinylDiameter,
                    isSpinning: isPlaying && isSurfaceAwake,
                    isPausedForSwitch: isArmLiftedForSwitch,
                    spinPeriod: pressingStyle.turntableSpinPeriod,
                    bassProvider: { [visualizer, isPlaying, pressingStyle] in
                        guard isPlaying else { return 0 }
                        if pressingStyle == .tidalWave {
                            return CGFloat(visualizer?.bassPulse.intensity(sensitivity: 0.55) ?? 0)
                        }
                        if let bands = visualizer?.latestBandLevels, bands.count >= 4 {
                            let low = (bands[0] + bands[1] + bands[2] + bands[3]) * 0.25
                            if low > 0.01 { return CGFloat(min(max(low, 0), 1)) }
                        }
                        return 0.32
                    },
                    fallbackBass: isPlaying ? 0.32 : 0,
                    specularShiftDegrees: 0,
                    coverImage: cover?.image,
                    coverCacheKey: cover?.key ?? "",
                    rotatesCover: pressing.rotatesCover,
                    reduceMotion: reduceMotion,
                    stagePriority: .playerDeck
                )
                .background {
                    if pressingStyle == .tidalWave && isPlaying && isSurfaceAwake && !reduceMotion {
                        TurntableBassFeed()
                    }
                }
                .modifier(TurntableDiscSwapMotion(
                    progress: incomingProgress,
                    direction: activeSwapDirection,
                    platterDiameter: Double(vinylDiameter)
                ))
                .position(platterCenter)
                .zIndex(2)

                TurntableTonearmProgressHost(
                    canvasSide: renderSize,
                    isPlaying: isPlaying,
                    isSurfaceAwake: isSurfaceAwake,
                    isLiftedForSwitch: isArmLiftedForSwitch,
                    isLight: isLightAppearance,
                    reduceMotion: reduceMotion,
                    interaction: activeInteraction,
                    enablesDirectGesture: enablesDirectTonearmGesture
                )
                .zIndex(3)
            } else {
                CachedArtworkView(
                    coverRef: subject.song?.coverArtFileName,
                    songID: subject.song?.id ?? "",
                    size: renderSize,
                    cornerRadius: 0,
                    sourceID: subject.song?.sourceID,
                    filePath: subject.song?.filePath,
                    fileFormat: subject.song?.fileFormat,
                    placeholderIcon: "music.note",
                    presentationRole: .staticFirstFrame,
                    animationRequiresPlayback: true,
                    isPlaying: false,
                    isAnimationVisible: false,
                    loadsHighResolution: loadsHighResolution,
                    fillsProposedSize: true,
                    revisionToken: subject.coverRevision
                )
                .frame(width: renderSize, height: renderSize)
            }
        }
        .frame(width: renderSize, height: renderSize)
        .task(id: coverKey) {
            let result = isCoverPlacement ? await subject.resolveTurntableCover(using: sources) : nil
            guard !Task.isCancelled else { return }
            resolvedCover = result
        }
        .onAppear {
            displayedSubject = subject
            displayedColors = currentColors
        }
        .onChange(of: currentColors) { _, colors in
            displayedColors = colors
        }
        .onChange(of: subject) { oldValue, newValue in
            if oldValue.song?.id != newValue.song?.id {
                handleTrackSwitch(from: oldValue, to: newValue)
            } else {
                displayedSubject = newValue
                displayedColors = currentColors
            }
        }
    }

    private func handleTrackSwitch(
        from outgoing: NowPlayingArtworkSwapSubject,
        to incoming: NowPlayingArtworkSwapSubject
    ) {
        let previousSnapshot = displayedSubject ?? outgoing
        let previousColors = displayedColors
        let previousCover = resolvedCover?.matching(previousSnapshot.turntableCoverKey)?.image
        displayedSubject = incoming
        displayedColors = currentColors

        let intent = ManualTrackTraversal.take()
        let direction: ArtworkSwapDirection? = if let intent, intent.age <= 1.2 {
            intent.direction
        } else {
            nil
        }

        guard isCoverPlacement, isSurfaceAwake, !reduceMotion,
              previousSnapshot.song?.id != nil, incoming.song?.id != nil else {
            outgoingGhost = nil
            outgoingProgress = 0
            incomingProgress = 0
            return
        }

        switchGeneration &+= 1
        let currentGen = switchGeneration
        isArmLiftedForSwitch = true
        activeSwapDirection = direction

        var resetTx = Transaction(animation: nil)
        resetTx.disablesAnimations = true
        withTransaction(resetTx) {
            outgoingGhost = OutgoingGhost(
                id: currentGen,
                seed: Self.pressingSeed(for: previousSnapshot.song),
                colors: previousColors,
                coverImage: previousCover,
                direction: direction
            )
            outgoingProgress = 0
            incomingProgress = -1
        }

        let duration = TurntableChoreographyPolicy.discSwapDuration
        withAnimation(.spring(response: duration, dampingFraction: 0.86)) {
            outgoingProgress = 1
            incomingProgress = 0
        }

        let liftHold = TurntableChoreographyPolicy.trackSwitchArmLiftDuration
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(liftHold))
            if switchGeneration == currentGen {
                isArmLiftedForSwitch = false
            }
            try? await Task.sleep(for: .seconds(max(0.08, duration - liftHold + 0.06)))
            guard switchGeneration == currentGen else { return }
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) {
                outgoingGhost = nil
                outgoingProgress = 0
            }
        }
    }

    static func pressingSeed(for song: Song?) -> String {
        guard let song else { return "primuse.default" }
        let album = (song.albumTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !album.isEmpty {
            return "\(song.artistName ?? "")|\(album)"
        }
        return song.id
    }
}

private struct TurntableDiscSwapMotion: ViewModifier, Animatable {
    var progress: Double
    let direction: ArtworkSwapDirection?
    let platterDiameter: Double

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let pose = TurntableChoreographyPolicy.discSwapPose(
            signedProgress: progress,
            direction: direction,
            platterDiameter: platterDiameter
        )
        content
            .scaleEffect(pose.scale)
            .offset(x: pose.offsetX, y: pose.offsetY)
            .opacity(pose.opacity)
    }
}

// MARK: - 120Hz ProMotion 原生唱臂驱动（摆脱 SwiftUI TimelineView 默认 60Hz 上限）

private struct TurntableTonearmProgressHost: View {
    let canvasSide: CGFloat
    let isPlaying: Bool
    let isSurfaceAwake: Bool
    let isLiftedForSwitch: Bool
    let isLight: Bool
    let reduceMotion: Bool
    let interaction: TurntableTonearmInteraction
    let enablesDirectGesture: Bool

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        #if os(iOS)
        ProMotionTonearmRepresentable(
            stageSize: CGSize(width: canvasSide, height: canvasSide),
            isPlaying: isPlaying,
            isSurfaceAwake: isSurfaceAwake,
            isLiftedForSwitch: isLiftedForSwitch,
            isLight: isLight,
            reduceMotion: reduceMotion,
            dragAngleDegrees: interaction.dragAngleDegrees,
            progressProvider: { [player] in
                let total = player.duration
                guard total > 0.5 else { return 0 }
                return min(max(player.interpolatedTime() / total, 0), 1)
            }
        )
        .frame(width: canvasSide, height: canvasSide)
        .allowsHitTesting(false)
        #else
        MacTonearmProgressHost(
            canvasSide: canvasSide,
            isPlaying: isPlaying,
            isLiftedForSwitch: isLiftedForSwitch,
            isLight: isLight,
            reduceMotion: reduceMotion,
            interaction: interaction,
            enablesDirectGesture: enablesDirectGesture
        )
        #endif
    }
}

#if !os(iOS)
private struct MacTonearmProgressHost: View {
    let canvasSide: CGFloat
    let isPlaying: Bool
    let isLiftedForSwitch: Bool
    let isLight: Bool
    let reduceMotion: Bool
    let interaction: TurntableTonearmInteraction
    let enablesDirectGesture: Bool

    @Environment(AudioPlayerService.self) private var player
    @State private var sampledProgress: Double = 0

    var body: some View {
        let restingAngle = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: isPlaying,
            isLiftedForSwitch: isLiftedForSwitch,
            playbackProgress: sampledProgress
        )
        let isDragging = interaction.isDragging
        let effectiveAngle = interaction.dragAngleDegrees ?? restingAngle
        let stylusLift = TurntableChoreographyPolicy.stylusLiftFraction(
            isPlaying: isPlaying,
            isLiftedForSwitch: isLiftedForSwitch,
            isDraggingTonearm: isDragging
        )

        ZStack {
            PrecisionFloatingTonearmView(
                canvasSide: canvasSide,
                angleDegrees: effectiveAngle,
                stylusLift: stylusLift,
                isLight: isLight
            )
            .animation(
                reduceMotion || isDragging ? nil : .spring(response: 0.42, dampingFraction: 0.80),
                value: effectiveAngle
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: stylusLift)

            #if !os(tvOS)
            if enablesDirectGesture {
                TurntableTonearmGestureSurface(
                    interaction: interaction,
                    restingArmAngle: restingAngle,
                    isPlaying: isPlaying,
                    hasSong: player.currentSong != nil,
                    isEnabled: true,
                    registersGlobalClaim: false,
                    onPause: { if player.isPlaying { player.togglePlayPause() } },
                    onPlay: { if !player.isPlaying { player.togglePlayPause() } }
                )
            }
            #endif
        }
        .task(id: isPlaying) {
            updateProgress()
            guard isPlaying else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled { updateProgress() }
            }
        }
    }

    private func updateProgress() {
        let total = player.duration
        let next = total > 0.5 ? ((min(max(player.currentTime / total, 0), 1) * 40).rounded() / 40) : 0
        if abs(next - sampledProgress) >= 0.024 { sampledProgress = next }
    }
}
#endif

/// 融入背景的半透磨砂玻璃胶囊托座与高拟真立体金属唱臂（设置预览与 Mac 模式共用）。
struct PrecisionFloatingTonearmView: View {
    let canvasSide: CGFloat
    let angleDegrees: Double
    let stylusLift: Double
    let isLight: Bool
    var parallaxOffset: CGSize = .zero

    var body: some View {
        let pivot = CGPoint(x: canvasSide * 0.892, y: canvasSide * 0.195)
        let baseWidth = canvasSide * 0.145
        let baseHeight = canvasSide * 0.260
        let anchor = UnitPoint(x: pivot.x / max(canvasSide, 1), y: pivot.y / max(canvasSide, 1))
        let shadowDrop = canvasSide * CGFloat(0.013 + stylusLift * 0.022)

        ZStack {
            Capsule(style: .continuous)
                .fill(isLight ? Color.black.opacity(0.055) : Color.white.opacity(0.070))
                .frame(width: baseWidth, height: baseHeight)
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    .white.opacity(isLight ? 0.50 : 0.22),
                                    .white.opacity(0.04),
                                    .black.opacity(isLight ? 0.08 : 0.22)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: max(0.8, canvasSide * 0.0026)
                        )
                }
                .position(x: pivot.x, y: pivot.y + baseHeight * 0.13)

            TonearmHardwareCanvas(canvasSide: canvasSide, pivot: pivot, isShadow: true)
                .equatable()
                .rotationEffect(.degrees(angleDegrees * 0.72), anchor: anchor)
                .offset(x: -shadowDrop * 0.72, y: shadowDrop)
                .opacity(0.22 - stylusLift * 0.08)

            TonearmHardwareCanvas(canvasSide: canvasSide, pivot: pivot, isShadow: false)
                .equatable()
                .rotationEffect(.degrees(angleDegrees * 0.72), anchor: anchor)
                .scaleEffect(1.0 + stylusLift * 0.016, anchor: anchor)
                .offset(parallaxOffset)
        }
        .frame(width: canvasSide, height: canvasSide)
        .allowsHitTesting(false)
    }
}

private struct TonearmHardwareCanvas: View, Equatable {
    let canvasSide: CGFloat
    let pivot: CGPoint
    let isShadow: Bool

    var body: some View {
        Canvas(rendersAsynchronously: true) { ctx, _ in
            let s = canvasSide
            let rodEnd = CGPoint(x: pivot.x - s * 0.055, y: pivot.y + s * 0.495)
            let headEnd = CGPoint(x: rodEnd.x - s * 0.048, y: rodEnd.y + s * 0.082)

            if isShadow {
                var armPath = Path()
                armPath.move(to: CGPoint(x: pivot.x, y: pivot.y - s * 0.05))
                armPath.addLine(to: rodEnd)
                armPath.addLine(to: headEnd)
                ctx.stroke(armPath, with: .color(.black), style: StrokeStyle(lineWidth: s * 0.024, lineCap: .round, lineJoin: .round))
                return
            }

            let weightRect = CGRect(x: pivot.x - s * 0.044, y: pivot.y - s * 0.078, width: s * 0.088, height: s * 0.056)
            let weightPath = Path(roundedRect: weightRect, cornerRadius: s * 0.012)
            ctx.fill(weightPath, with: .linearGradient(
                Gradient(colors: [Color(white: 0.23), Color(white: 0.09), Color(white: 0.16)]),
                startPoint: CGPoint(x: weightRect.minX, y: weightRect.minY),
                endPoint: CGPoint(x: weightRect.maxX, y: weightRect.maxY)
            ))

            let turretRect = CGRect(x: pivot.x - s * 0.054, y: pivot.y - s * 0.032, width: s * 0.108, height: s * 0.096)
            let turretPath = Path(roundedRect: turretRect, cornerRadius: s * 0.016)
            ctx.fill(turretPath, with: .linearGradient(
                Gradient(colors: [Color(white: 0.20), Color(white: 0.07), Color(white: 0.12)]),
                startPoint: CGPoint(x: turretRect.minX, y: turretRect.minY),
                endPoint: CGPoint(x: turretRect.maxX, y: turretRect.maxY)
            ))
            ctx.stroke(turretPath, with: .color(.white.opacity(0.18)), lineWidth: max(0.7, s * 0.002))

            var tube = Path()
            tube.move(to: CGPoint(x: pivot.x, y: pivot.y + s * 0.02))
            tube.addLine(to: rodEnd)
            let tubeW = max(3.2, s * 0.022)
            ctx.stroke(tube, with: .color(Color(white: 0.26)), style: StrokeStyle(lineWidth: tubeW, lineCap: .round))
            ctx.stroke(tube, with: .linearGradient(
                Gradient(colors: [Color(white: 0.82), Color(white: 0.62), Color(white: 0.74)]),
                startPoint: pivot,
                endPoint: rodEnd
            ), style: StrokeStyle(lineWidth: tubeW * 0.74, lineCap: .round))

            var ridge = Path()
            ridge.move(to: CGPoint(x: pivot.x - tubeW * 0.14, y: pivot.y + s * 0.02))
            ridge.addLine(to: CGPoint(x: rodEnd.x - tubeW * 0.14, y: rodEnd.y))
            ctx.stroke(ridge, with: .color(.white.opacity(0.92)), style: StrokeStyle(lineWidth: tubeW * 0.26, lineCap: .round))

            var fingerLift = Path()
            fingerLift.move(to: CGPoint(x: rodEnd.x - s * 0.015, y: rodEnd.y + s * 0.025))
            fingerLift.addQuadCurve(
                to: CGPoint(x: rodEnd.x + s * 0.026, y: rodEnd.y + s * 0.018),
                control: CGPoint(x: rodEnd.x + s * 0.018, y: rodEnd.y + s * 0.034)
            )
            ctx.stroke(fingerLift, with: .color(Color(white: 0.82)), style: StrokeStyle(lineWidth: max(1.2, s * 0.005), lineCap: .round))

            var headshell = Path()
            headshell.move(to: CGPoint(x: rodEnd.x + s * 0.004, y: rodEnd.y - s * 0.006))
            headshell.addLine(to: headEnd)
            let headW = max(5.0, s * 0.038)
            ctx.stroke(headshell, with: .linearGradient(
                Gradient(colors: [Color(white: 0.22), Color(white: 0.06)]),
                startPoint: rodEnd,
                endPoint: headEnd
            ), style: StrokeStyle(lineWidth: headW, lineCap: .butt))

            var tipAccent = Path()
            tipAccent.move(to: CGPoint(x: rodEnd.x - s * 0.012, y: rodEnd.y + s * 0.020))
            tipAccent.addLine(to: CGPoint(x: headEnd.x + s * 0.008, y: headEnd.y - s * 0.014))
            ctx.stroke(tipAccent, with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: max(0.9, s * 0.003), lineCap: .round))
        }
    }
}

// MARK: - 飞行层与设置页实时动态预览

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

    var body: some View {
        if isCoverPlacement {
            let side = max(min(rect.width, rect.height), 1)
            NowPlayingTurntableDeckView(
                subject: subject,
                renderSize: side,
                isCoverPlacement: true,
                isPlaying: isPlaying,
                isSurfaceAwake: isSurfaceAwake,
                loadsHighResolution: loadsHighResolution,
                isLightAppearance: isLightAppearance,
                tonearmInteraction: tonearmInteraction
            )
            .frame(width: side, height: side)
            .position(x: rect.midX, y: rect.midY)
            .transaction { $0.animation = nil }
        } else {
            NowPlayingTurntableDeckView(
                subject: subject,
                renderSize: renderSize,
                isCoverPlacement: false,
                isPlaying: false,
                isSurfaceAwake: false,
                loadsHighResolution: loadsHighResolution,
                isLightAppearance: isLightAppearance
            )
            .modifier(LyricsArtworkMotion(flight: LyricsArtworkFlight(
                rect: rect,
                cornerRadius: cornerRadius,
                shadow: shadow,
                bottomFade: 0,
                trailingFade: 0,
                renderSize: renderSize,
                usesShadowSprite: true,
                shadowCornerRadius: shadowCornerRadius
            ), usesCompositorTransform: false))
        }
    }
}

struct NowPlayingTurntablePreviewCard<Cover: View>: View {
    let side: CGFloat
    let seed: String
    let song: Song?
    let coverRevision: Int
    let accentColor: Color
    let secondaryColor: Color
    let isLight: Bool
    let isPlaying: Bool
    private var pressing = TurntablePressingPreferences()
    @Environment(SourceManager.self) private var sources: SourceManager?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var resolvedCover: TurntableCover?
    @ViewBuilder var cover: (CGFloat) -> Cover

    init(
        side: CGFloat,
        seed: String,
        song: Song? = nil,
        coverRevision: Int = 0,
        accentColor: Color,
        secondaryColor: Color,
        isLight: Bool,
        isPlaying: Bool,
        @ViewBuilder cover: @escaping (CGFloat) -> Cover
    ) {
        self.side = side
        self.seed = seed
        self.song = song
        self.coverRevision = coverRevision
        self.accentColor = accentColor
        self.secondaryColor = secondaryColor
        self.isLight = isLight
        self.isPlaying = isPlaying
        self.cover = cover
    }

    var body: some View {
        let platterCenter = CGPoint(x: side * 0.452, y: side * 0.512)
        let vinylDiameter = side * 0.905
        let style = pressing.style
        let subject = NowPlayingArtworkSwapSubject(song: song, coverRevision: coverRevision)
        let coverKey = subject.turntableCoverKey
        let artwork = resolvedCover?.matching(coverKey)

        ZStack {
            VinylMetalDiscView(
                style: style,
                seed: seed,
                colors: pressing.colors(fallback: VinylPressingColors(accent: accentColor, secondary: secondaryColor)),
                diameter: vinylDiameter,
                isSpinning: isPlaying,
                spinPeriod: style.turntableSpinPeriod,
                fallbackBass: isPlaying ? 0.30 : 0,
                coverImage: artwork?.image,
                coverCacheKey: artwork?.key ?? "",
                rotatesCover: pressing.rotatesCover,
                reduceMotion: reduceMotion,
                stagePriority: .settingsPreview
            )
            .position(platterCenter)

            #if os(iOS)
            ProMotionTonearmRepresentable(
                stageSize: CGSize(width: side, height: side),
                isPlaying: isPlaying && !VinylMetalStageArbiter.shared.hasActivePlayerStage,
                isSurfaceAwake: !VinylMetalStageArbiter.shared.hasActivePlayerStage,
                isLiftedForSwitch: false,
                isLight: isLight,
                reduceMotion: reduceMotion,
                dragAngleDegrees: nil,
                progressProvider: { 0.22 }
            )
            .frame(width: side, height: side)
            .allowsHitTesting(false)
            #else
            PrecisionFloatingTonearmView(
                canvasSide: side,
                angleDegrees: isPlaying ? 23 : 0,
                stylusLift: isPlaying ? 0 : 1,
                isLight: isLight
            )
            #endif
        }
        .frame(width: side, height: side)
        .task(id: coverKey) {
            let result = await subject.resolveTurntableCover(using: sources)
            guard !Task.isCancelled else { return }
            resolvedCover = result
        }
    }
}

#if os(iOS)
struct NowPlayingInsetArtworkPreview<Cover: View>: View {
    let side: CGFloat
    let artworkStyleRawValue: String
    let duoStyle: DuoMusicStyle
    let song: Song?
    let coverRevision: Int
    let accentColor: Color
    let secondaryColor: Color
    let isLight: Bool
    let isPlaying: Bool
    @ViewBuilder var cover: (CGFloat, CGFloat) -> Cover

    var body: some View {
        if duoStyle != .vinyl && PlayerAppearancePreferences.artworkStyle(rawValue: artworkStyleRawValue) == .turntable {
            NowPlayingTurntablePreviewCard(
                side: side,
                seed: NowPlayingTurntableDeckView.pressingSeed(for: song),
                song: song,
                coverRevision: coverRevision,
                accentColor: accentColor,
                secondaryColor: secondaryColor,
                isLight: isLight,
                isPlaying: isPlaying
            ) { labelSide in
                cover(labelSide, 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            cover(CGFloat(duoStyle.jacketSide(in: Double(side))), duoStyle == .vinyl ? 6 : 12)
                .modifier(DuoRecordSleeve(style: duoStyle, width: side))
                .modifier(ArtworkCardStaticLook(
                    subject: ArtworkCardGlowSubject(song: song, coverRevision: coverRevision),
                    side: side,
                    cornerRadius: 12,
                    classicShadow: .init(opacity: 0.3, radius: 20, y: 8)
                ))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
#endif
