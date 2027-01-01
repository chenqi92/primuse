import CoreGraphics
import Foundation
import PrimuseKit
import SwiftUI

// 三端（iOS / macOS / tvOS）共用的无底座、融入沉浸背景的 3D 立体悬浮光学黑胶舞台与菜单。

enum ImmersiveVinylStereoPreferences {
    static let stereoStorageKey = "immersiveVinylStereo"
    static let stereoEnabledByDefault = true
}

@MainActor
struct ImmersiveVinylPreferences: DynamicProperty {
    @AppStorage(VinylPressingStyle.storageKey) private var rawValue = VinylPressingStyle.defaultValue.rawValue
    @AppStorage(VinylPressingStyle.prefersDiscFaceKey) var prefersDiscFace = VinylPressingStyle.prefersDiscFaceByDefault

    var pressing: VinylPressingStyle {
        get { VinylPressingStyle(storedValue: rawValue) }
        nonmutating set { rawValue = newValue.rawValue }
    }

    func usesDiscFace(for style: ImmersiveDiscStyle) -> Bool {
        style == .compactDisc || pressing.usesDiscFace(preferred: prefersDiscFace)
    }
}

struct ImmersiveDiscMenu: View {
    @Binding var style: ImmersiveDiscStyle
    var position: ImmersiveDiscPosition
    @AppStorage(ImmersiveVinylStereoPreferences.stereoStorageKey)
    private var stereoEnabled = ImmersiveVinylStereoPreferences.stereoEnabledByDefault
    private var vinyl = ImmersiveVinylPreferences()

    var body: some View {
        Picker("immersive_disc_style", selection: $style) {
            ForEach(ImmersiveDiscStyle.allCases) { item in
                Label(LocalizedStringKey(item.titleKey), systemImage: item.symbol).tag(item)
            }
        }
        .pickerStyle(.inline)

        if style == .vinyl {
            Toggle(isOn: $stereoEnabled) {
                Label("immersive_vinyl_stereo", systemImage: "cube.transparent")
            }
            Menu {
                VinylPressingMenuPicker(
                    selection: Binding(
                        get: { vinyl.pressing },
                        set: { vinyl.pressing = $0 }
                    ),
                    titleKey: "vinyl_pressing_title"
                )
                .pickerStyle(.inline)
            } label: {
                Label(
                    LocalizedStringKey(vinyl.pressing.titleKey),
                    systemImage: "swatchpalette"
                )
            }
            if vinyl.pressing.supportsDiscFace {
                Toggle(isOn: vinyl.$prefersDiscFace) {
                    Label("immersive_vinyl_prefer_disc_face", systemImage: "opticaldisc")
                }
                .accessibilityIdentifier("immersiveVinylPrefersDiscFaceToggle")
            }
        }

        Section("immersive_disc_position") {
            ImmersiveDiscPositionActions(position: position)
        }
    }
}

extension EnvironmentValues {
    /// 只在沉浸唱盘内指定节拍，普通播放页的唱盘保留原来的刷新策略。
    @Entry var immersiveVinylFramesPerSecond: Int? = nil
    @Entry var immersiveVinylRotation: ImmersiveVinylRotation? = nil
}

struct ImmersiveDiscFace {
    let songID: String
    let image: CGImage
    let cacheKey: String

    init(songID: String, image: CGImage, assetID: String = UUID().uuidString) {
        self.songID = songID
        self.image = image
        cacheKey = "disc-face|" + assetID
    }

    func matching(_ track: String) -> Self? {
        songID == track ? self : nil
    }
}

/// 由 Metal 转盘的显示回调发布角度，圆标跟随同一段启停惯性。
@MainActor @Observable
final class ImmersiveVinylRotation {
    var radians: Double = 0
    /// 转盘和唱臂自己的图层,给切歌词的转场直接摆位置(`TurntableLyricsMotion`)。
    @ObservationIgnored fileprivate(set) weak var surface: AnyObject?
    @ObservationIgnored weak var arm: AnyObject?
    @ObservationIgnored var surfaceDidAttach: (@MainActor () -> Void)?
    /// 画面放得很大时按几倍密度画。
    @ObservationIgnored var resolutionBoost: Double = 1
}

extension ImmersiveVinylRotation {
    func attach(surface: AnyObject) {
        guard self.surface !== surface else { return }
        self.surface = surface
        surfaceDidAttach?()
    }
}

/// 平面和立体唱台切换时会短暂共存，各自的封面只读自己的转盘。
private struct VinylRotationScope: ViewModifier {
    @State private var rotation = ImmersiveVinylRotation()

    func body(content: Content) -> some View {
        content.environment(\.immersiveVinylRotation, rotation)
    }
}

private struct VinylLabelRotation: ViewModifier {
    let enabled: Bool
    @Environment(\.immersiveVinylRotation) private var rotation

    func body(content: Content) -> some View {
        content.rotationEffect(.radians(enabled ? (rotation?.radians ?? 0) : 0))
    }
}

/// 盘面常驻，切歌退场使用轻量快照，避免重建 Metal 图层。
struct ImmersiveStereoTurntableView<Artwork: View>: View {
    var track: ImmersiveStageTrack
    var palette: ImmersiveArtworkPalette
    var levelsProvider: (@MainActor () -> [CGFloat])? = nil
    var fallbackLevels: [CGFloat] = []
    var diameter: CGFloat
    var discStyle: ImmersiveDiscStyle
    var discFace: ImmersiveDiscFace?
    var isSpinning: Bool
    var reduceMotion: Bool
    @ViewBuilder var artwork: (CGFloat) -> Artwork

    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motionIntensity
    #if os(tvOS)
    @AppStorage(VinylPressingStyle.turntableCoverRotatesKey)
    private var rotatesCover = VinylPressingStyle.turntableCoverRotatesByDefault
    #else
    private var rotatesCover: Bool { true }
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?
    @Environment(SourceManager.self) private var sources: SourceManager?
    @State private var tonearmInteraction = TurntableTonearmInteraction()
    #endif

    @AppStorage(ImmersiveVinylStereoPreferences.stereoStorageKey)
    private var stereoEnabled = ImmersiveVinylStereoPreferences.stereoEnabledByDefault
    private var vinyl = ImmersiveVinylPreferences()

    @State private var displayedSeed = ""
    @State private var displayedPalette = ImmersiveArtworkPalette.fallback
    #if !os(tvOS)
    @State private var resolvedCover: TurntableCover?

    private var coverSubject: NowPlayingArtworkSwapSubject {
        let song = player?.currentSong
        return NowPlayingArtworkSwapSubject(song: song?.id == track.songID ? song : nil, coverRevision: player?.coverRevision ?? 0)
    }
    #endif
    @State private var outgoingGhost: OutgoingStageGhost?
    @State private var outgoingProgress: Double = 0
    @State private var incomingProgress: Double = 0
    @State private var activeSwapDirection: ArtworkSwapDirection?
    @State private var isArmLiftedForSwitch = false
    @State private var switchGeneration: UInt = 0
    @State private var stageMotion = StereoStageMotionBox()

    private struct StageFramePose {
        let smoothBass: Double
        let pitch: Double
        let roll: Double
        let parallaxX: CGFloat
        let parallaxY: CGFloat
    }

    @MainActor
    private final class StereoStageMotionBox {
        var smoothedBass: Double = 0
        var lastTimestamp: Double?
        var baselineGravityZ: Double?
        var filteredParallax = SIMD2<Double>.zero
        let specularBox = VinylSpecularShiftBox()

        func evaluatePose(
            rawBass: CGFloat,
            now: Double,
            reduceMotion: Bool,
            motionSpeed: Double
        ) -> StageFramePose {
            let target = min(max(Double(rawBass), 0), 1)
            let dt = lastTimestamp.map { min(max(now - $0, 1.0 / 240.0), 0.05) } ?? (1.0 / 120.0)
            lastTimestamp = now
            let tau = target > smoothedBass ? 16.0 : 5.5
            smoothedBass += (target - smoothedBass) * (1.0 - exp(-dt * tau))

            if reduceMotion {
                filteredParallax = .zero
            } else {
                let sensor = VinylMotionSensor.shared
                let gz = Double(sensor.gravityZ)
                if baselineGravityZ == nil {
                    baselineGravityZ = gz
                } else if let baseZ = baselineGravityZ {
                    baselineGravityZ = baseZ * 0.994 + gz * 0.006
                }
                let rawX = min(max(Double(sensor.gravityScreen.x) / 0.42, -1), 1)
                let rawY = min(max((gz - (baselineGravityZ ?? gz)) / 0.36, -1), 1)
                let follow = 1.0 - exp(-dt * 12.0)
                filteredParallax += (SIMD2(rawX, rawY) - filteredParallax) * follow
            }

            let ambientRoll: Double = reduceMotion ? 0 : sin(now * 0.44 * motionSpeed) * 2.8
            let ambientPitch: Double = reduceMotion ? 0 : cos(now * 0.32 * motionSpeed) * 1.9 + smoothedBass * 1.5
            let pitch = (reduceMotion ? 16.0 : 22.0) + ambientPitch + filteredParallax.y * 6.5
            let roll = -3.4 + ambientRoll + filteredParallax.x * 7.2
            let shiftDeg = roll * 3.0 + (pitch - 20.0) * 1.6
            specularBox.radians = Float(shiftDeg * .pi / 180.0)
            return StageFramePose(
                smoothBass: smoothedBass,
                pitch: pitch,
                roll: roll,
                parallaxX: CGFloat(roll * 0.62),
                parallaxY: CGFloat((pitch - 20.0) * 0.48)
            )
        }
    }

    private struct OutgoingStageGhost: Identifiable {
        let id: UInt
        let seed: String
        let palette: ImmersiveArtworkPalette
        let coverImage: CGImage?
        let style: VinylPressingStyle
        let direction: ArtworkSwapDirection?
    }

    private var trackIdentity: String {
        if let id = track.songID, !id.isEmpty { return id }
        return "\(track.title)|\(track.artist)|\(track.album)"
    }

    private var currentSeed: String {
        let album = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
        if !album.isEmpty && album != "—" {
            return "\(track.artist)|\(album)"
        }
        return trackIdentity
    }

    private struct Platter: Equatable {
        let track: String
        let style: VinylPressingStyle
        let key: String
        let image: CGImage?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.track == rhs.track && lhs.style == rhs.style && lhs.key == rhs.key && lhs.image === rhs.image
        }
    }

    private var platter: Platter {
        let pressingStyle = vinyl.pressing
        if vinyl.usesDiscFace(for: .vinyl), let face = discFace?.matching(trackIdentity) {
            return Platter(track: trackIdentity, style: .pictureDisc, key: face.cacheKey, image: face.image)
        }
        #if !os(tvOS)
        if let cover = resolvedCover?.matching(coverSubject.turntableCoverKey) {
            return Platter(track: trackIdentity, style: pressingStyle, key: cover.key, image: cover.image)
        }
        #endif
        return Platter(track: trackIdentity, style: pressingStyle, key: "", image: nil)
    }

    private var isDraggingTonearm: Bool {
        #if !os(tvOS)
        tonearmInteraction.isDragging
        #else
        false
        #endif
    }

    private func effectiveTonearmAngle(resting: Double) -> Double {
        #if !os(tvOS)
        tonearmInteraction.dragAngleDegrees ?? resting
        #else
        resting
        #endif
    }

    var body: some View {
        let canvasWidth = diameter * 1.14
        let fps = frameRate.vinylFramesPerSecond(
            displayMaximumFramesPerSecond: ImmersiveDisplayRefresh.maximumFramesPerSecond
        )

        ZStack {
            if discStyle == .compactDisc {
                ImmersiveVinylRecord(
                    palette: palette,
                    isSpinning: isSpinning,
                    reduceMotion: reduceMotion,
                    diameter: diameter,
                    face: discFace?.matching(trackIdentity)?.image,
                    isCompactDisc: true
                ) { side in
                    artwork(side)
                }
            } else if stereoEnabled {
                stereoFloatingStage(canvasWidth: canvasWidth, framesPerSecond: fps)
            } else {
                flatFloatingStage(canvasWidth: canvasWidth)
            }
        }
        .frame(width: canvasWidth, height: diameter)
        .environment(\.immersiveVinylFramesPerSecond, fps)
        .animation(.easeInOut(duration: reduceMotion ? 0 : 0.32), value: discStyle)
        .animation(.easeInOut(duration: reduceMotion ? 0 : 0.36), value: stereoEnabled)
        #if !os(tvOS)
        .task(id: coverSubject.turntableCoverKey) {
            let cover = await coverSubject.resolveTurntableCover(using: sources)
            guard !Task.isCancelled else { return }
            resolvedCover = cover
        }
        #endif
        .onAppear {
            displayedSeed = currentSeed
            displayedPalette = palette
        }
        .onChange(of: palette.primary) { _, _ in
            displayedPalette = palette
        }
        .onChange(of: platter) { previous, current in
            guard previous.track != current.track else { return }
            handleTrackChange(previous: previous)
        }
    }

    // MARK: - 无底座五层景深 3D 悬浮立体黑胶舞台

    private func stereoFloatingStage(canvasWidth: CGFloat, framesPerSecond: Int) -> some View {
        let stageSide = diameter
        let vinylDiameter = diameter * 0.90
        let platterCenter = CGPoint(x: canvasWidth * 0.458, y: stageSide * 0.505)

        let restingAngle = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: track.isPlaying,
            isLiftedForSwitch: isArmLiftedForSwitch,
            playbackProgress: track.progress
        )
        let armAngle = effectiveTonearmAngle(resting: restingAngle)
        let stylusLift = TurntableChoreographyPolicy.stylusLiftFraction(
            isPlaying: track.isPlaying,
            isLiftedForSwitch: isArmLiftedForSwitch,
            isDraggingTonearm: isDraggingTonearm
        )

        let current = platter
        return TimelineView(.animation(
            minimumInterval: 1.0 / Double(framesPerSecond),
            paused: reduceMotion || !isSpinning
        )) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            let rawBass = ImmersiveSpectrumSummary.bass(levelsProvider?() ?? fallbackLevels)
            let pose = stageMotion.evaluatePose(
                rawBass: rawBass,
                now: now,
                reduceMotion: reduceMotion,
                motionSpeed: motionIntensity.speed
            )

            ZStack {
                stereoStageUnderglow(
                    vinylDiameter: vinylDiameter,
                    platterCenter: platterCenter,
                    pose: pose
                )

                ZStack {
                    if let ghost = outgoingGhost {
                        outgoingStageDiscGhost(ghost: ghost, diameter: vinylDiameter)
                            .position(x: platterCenter.x + pose.parallaxX * 0.16, y: platterCenter.y - diameter * 0.006)
                            .zIndex(1)
                    }

                    activeMetalDiscLayer(current, diameter: vinylDiameter, specBox: stageMotion.specularBox)
                        .position(x: platterCenter.x + pose.parallaxX * 0.16, y: platterCenter.y - diameter * 0.006)
                        .zIndex(2)

                    ImmersiveFloatingRecordStabilizer(diameter: vinylDiameter * 0.118, accent: palette.primary)
                        .position(
                            x: platterCenter.x + pose.parallaxX * 0.36,
                            y: platterCenter.y - diameter * 0.018 - pose.parallaxY * 0.24
                        )
                        .zIndex(3)

                    #if os(iOS)
                    ProMotionTonearmRepresentable(
                        stageSize: CGSize(width: canvasWidth, height: stageSide),
                        isPlaying: track.isPlaying,
                        isSurfaceAwake: isSpinning || track.isPlaying,
                        isLiftedForSwitch: isArmLiftedForSwitch,
                        isLight: false,
                        reduceMotion: reduceMotion,
                        dragAngleDegrees: tonearmInteraction.dragAngleDegrees,
                        parallaxOffset: CGSize(width: pose.parallaxX * 0.52, height: -pose.parallaxY * 0.36 - diameter * 0.014),
                        pivotNormalized: CGPoint(x: 0.895, y: 0.185),
                        progressProvider: { [player] in
                            guard let player else { return track.progress }
                            let total = player.duration
                            return total > 0.5 ? min(max(player.interpolatedTime() / total, 0), 1) : track.progress
                        }
                    )
                    .frame(width: canvasWidth, height: stageSide)
                    .allowsHitTesting(false)
                    .zIndex(4)
                    #else
                    ImmersiveStereoFloatingTonearm(
                        stageSize: CGSize(width: canvasWidth, height: stageSide),
                        vinylDiameter: vinylDiameter,
                        angleDegrees: armAngle,
                        stylusLift: stylusLift,
                        parallaxOffset: CGSize(width: pose.parallaxX * 0.52, height: -pose.parallaxY * 0.36 - diameter * 0.014)
                    )
                    .zIndex(4)
                    .animation(
                        reduceMotion || isDraggingTonearm ? nil : .spring(response: 0.42, dampingFraction: 0.80),
                        value: armAngle
                    )
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: stylusLift)
                    #endif

                    #if !os(tvOS)
                    immersiveTonearmGestureOverlay(
                        stageSize: CGSize(width: canvasWidth, height: stageSide),
                        restingAngle: restingAngle
                    )
                    .zIndex(5)
                    #endif
                }
                .frame(width: canvasWidth, height: stageSide)
                .rotation3DEffect(.degrees(pose.pitch), axis: (x: 1, y: 0, z: 0), perspective: 0.42)
                .rotation3DEffect(.degrees(pose.roll), axis: (x: 0, y: 1, z: 0), perspective: 0.42)
            }
        }
    }

    @ViewBuilder
    private func stereoStageUnderglow(
        vinylDiameter: CGFloat,
        platterCenter: CGPoint,
        pose: StageFramePose
    ) -> some View {
        let glowColors: [Color] = [
            palette.primary.opacity(0.40 + pose.smoothBass * 0.16),
            palette.secondary.opacity(0.20),
            palette.secondary.opacity(0.06),
            .clear
        ]
        let shadowColors: [Color] = [
            .black.opacity(0.56),
            .black.opacity(0.32),
            .black.opacity(0.10),
            .clear
        ]
        Ellipse()
            .fill(
                RadialGradient(
                    colors: glowColors,
                    center: .center,
                    startRadius: vinylDiameter * 0.04,
                    endRadius: vinylDiameter * 0.72
                )
            )
            .frame(width: vinylDiameter * 1.38, height: vinylDiameter * 0.98)
            .position(
                x: platterCenter.x - pose.parallaxX * 0.9,
                y: platterCenter.y + diameter * 0.115 + pose.parallaxY * 0.7
            )

        Ellipse()
            .fill(
                RadialGradient(
                    colors: shadowColors,
                    center: .center,
                    startRadius: vinylDiameter * 0.10,
                    endRadius: vinylDiameter * 0.56
                )
            )
            .frame(width: vinylDiameter * 1.14, height: vinylDiameter * 0.86)
            .position(
                x: platterCenter.x - pose.parallaxX * 0.55,
                y: platterCenter.y + diameter * 0.075
            )
    }

    // MARK: - 平面悬浮光学彩胶舞台（关闭立体透视时）

    private func flatFloatingStage(canvasWidth: CGFloat) -> some View {
        let platterCenter = CGPoint(x: diameter * 0.5, y: diameter * 0.5)
        let vinylDiameter = diameter * 0.94
        let restingAngle = TurntableChoreographyPolicy.tonearmAngleDegrees(
            isPlaying: track.isPlaying,
            isLiftedForSwitch: isArmLiftedForSwitch,
            playbackProgress: track.progress
        )
        let armAngle = effectiveTonearmAngle(resting: restingAngle)
        let stylusLift = TurntableChoreographyPolicy.stylusLiftFraction(
            isPlaying: track.isPlaying,
            isLiftedForSwitch: isArmLiftedForSwitch,
            isDraggingTonearm: isDraggingTonearm
        )

        return ZStack {
            if let ghost = outgoingGhost {
                outgoingStageDiscGhost(ghost: ghost, diameter: vinylDiameter)
                    .position(platterCenter)
                    .zIndex(0)
            }

            activeMetalDiscLayer(platter, diameter: vinylDiameter, specBox: nil)
                .position(platterCenter)
                .zIndex(1)

            #if os(iOS)
            ProMotionTonearmRepresentable(
                stageSize: CGSize(width: canvasWidth, height: diameter),
                isPlaying: track.isPlaying,
                isSurfaceAwake: isSpinning || track.isPlaying,
                isLiftedForSwitch: isArmLiftedForSwitch,
                isLight: false,
                reduceMotion: reduceMotion,
                dragAngleDegrees: tonearmInteraction.dragAngleDegrees,
                pivotNormalized: CGPoint(x: 0.895, y: 0.185),
                progressProvider: { [player] in
                    guard let player else { return track.progress }
                    let total = player.duration
                    return total > 0.5 ? min(max(player.interpolatedTime() / total, 0), 1) : track.progress
                }
            )
            .frame(width: canvasWidth, height: diameter)
            .allowsHitTesting(false)
            .zIndex(2)
            #else
            ImmersiveStereoFloatingTonearm(
                stageSize: CGSize(width: canvasWidth, height: diameter),
                vinylDiameter: vinylDiameter,
                angleDegrees: armAngle,
                stylusLift: stylusLift,
                parallaxOffset: .zero
            )
            .zIndex(2)
            .animation(
                reduceMotion || isDraggingTonearm ? nil : .spring(response: 0.42, dampingFraction: 0.80),
                value: armAngle
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: stylusLift)
            #endif

            #if !os(tvOS)
            immersiveTonearmGestureOverlay(
                stageSize: CGSize(width: canvasWidth, height: diameter),
                restingAngle: restingAngle
            )
            .zIndex(3)
            #endif
        }
        .frame(width: canvasWidth, height: diameter)
    }

    #if !os(tvOS)
    @ViewBuilder
    private func immersiveTonearmGestureOverlay(stageSize: CGSize, restingAngle: Double) -> some View {
        if let player {
            let side = min(stageSize.width, stageSize.height)
            TurntableTonearmGestureSurface(
                interaction: tonearmInteraction,
                restingArmAngle: restingAngle,
                isPlaying: player.isPlaying,
                hasSong: player.currentSong != nil,
                isEnabled: true,
                registersGlobalClaim: false,
                onPause: { if player.isPlaying { player.togglePlayPause() } },
                onPlay: { if !player.isPlaying { player.togglePlayPause() } }
            )
            .frame(width: side, height: side)
            .position(x: stageSize.width - side * 0.5, y: stageSize.height * 0.5)
        }
    }
    #endif

    private func outgoingStageDiscGhost(ghost: OutgoingStageGhost, diameter: CGFloat) -> some View {
        VinylOutgoingDiscGhostView(
            style: ghost.style,
            seed: ghost.seed,
            colors: VinylPressingColors(palette: ghost.palette),
            diameter: diameter,
            coverImage: ghost.coverImage
        )
        .modifier(StereoStageDiscSwapMotion(
            progress: outgoingProgress,
            direction: ghost.direction,
            platterDiameter: Double(diameter)
        ))
    }

    private func activeMetalDiscLayer(
        _ current: Platter, diameter: CGFloat,
        specBox: VinylSpecularShiftBox?
    ) -> some View {
        let seed = currentSeed
        #if os(tvOS)
        // 电视的盘面图和动态封面共用一层，避免换图时移除封面再等 Metal 上传。
        let labelSide = diameter * (current.style == .pictureDisc ? 0.947 : 0.352)
        let texture: CGImage? = nil
        #else
        let labelSide = diameter * 0.352
        let texture = current.image
        #endif
        let activeStyle = current.style
        let priority: VinylMetalStagePriority = diameter < 220 ? .settingsPreview : .immersiveModal

        return ZStack {
            if texture == nil {
                Group {
                    #if os(tvOS)
                    if let face = current.image {
                        Image(decorative: face, scale: 1).resizable().scaledToFill()
                    } else {
                        artwork(labelSide)
                    }
                    #else
                    artwork(labelSide)
                    #endif
                }
                .id(current.track)
                .frame(width: labelSide, height: labelSide)
                .clipShape(Circle())
                .modifier(VinylLabelRotation(enabled: rotatesCover && !reduceMotion))
            }

            VinylMetalDiscView(
                style: activeStyle,
                seed: seed,
                colors: VinylPressingColors(palette: palette),
                diameter: diameter,
                isSpinning: isSpinning,
                isPausedForSwitch: isArmLiftedForSwitch,
                spinPeriod: activeStyle.turntableSpinPeriod,
                bassProvider: { [levelsProvider, fallbackLevels] in
                    ImmersiveSpectrumSummary.bass(levelsProvider?() ?? fallbackLevels)
                },
                specularShiftDegrees: 0,
                specularShiftBox: specBox,
                coverImage: texture,
                coverCacheKey: texture == nil ? "" : current.key,
                rotatesCover: rotatesCover,
                reduceMotion: reduceMotion,
                stagePriority: priority
            )
        }
        .modifier(VinylRotationScope())
        .modifier(StereoStageDiscSwapMotion(
            progress: incomingProgress,
            direction: activeSwapDirection,
            platterDiameter: Double(diameter)
        ))
    }

    private func handleTrackChange(previous: Platter) {
        let outgoingSeed = displayedSeed.isEmpty ? currentSeed : displayedSeed
        let outgoingPalette = displayedPalette

        displayedSeed = currentSeed
        displayedPalette = palette

        #if os(iOS) || os(macOS)
        let intent = ManualTrackTraversal.take()
        let direction: ArtworkSwapDirection? = (intent != nil && intent!.age <= 1.2) ? intent?.direction : nil
        #else
        let direction: ArtworkSwapDirection? = nil
        #endif

        guard !reduceMotion, discStyle == .vinyl else {
            outgoingGhost = nil
            outgoingProgress = 0
            incomingProgress = 0
            return
        }

        switchGeneration &+= 1
        let gen = switchGeneration
        isArmLiftedForSwitch = true
        activeSwapDirection = direction

        var resetTx = Transaction(animation: nil)
        resetTx.disablesAnimations = true
        withTransaction(resetTx) {
            outgoingGhost = OutgoingStageGhost(
                id: gen,
                seed: outgoingSeed,
                palette: outgoingPalette,
                coverImage: previous.image,
                style: previous.style,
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
            if switchGeneration == gen {
                isArmLiftedForSwitch = false
            }
            try? await Task.sleep(for: .seconds(max(0.08, duration - liftHold + 0.06)))
            guard switchGeneration == gen else { return }
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) {
                outgoingGhost = nil
                outgoingProgress = 0
            }
        }
    }
}

private struct StereoStageDiscSwapMotion: ViewModifier, Animatable {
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

// MARK: - 无底座沉浸 3D 悬浮组件

private struct ImmersiveFloatingRecordStabilizer: View {
    let diameter: CGFloat
    let accent: Color

    var body: some View {
        ZStack {
            Ellipse()
                .fill(.black.opacity(0.50))
                .frame(width: diameter * 1.18, height: diameter * 1.10)
                .offset(y: diameter * 0.22)
                .blur(radius: diameter * 0.08)

            Circle()
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.20), Color(white: 0.52), Color(white: 0.14)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(width: diameter, height: diameter)
                .offset(y: diameter * 0.13)

            Circle()
                .fill(
                    AngularGradient(
                        colors: [
                            Color(white: 0.42),
                            Color(white: 0.94),
                            Color(white: 0.34),
                            Color(white: 0.86),
                            Color(white: 0.42)
                        ],
                        center: .center
                    )
                )
                .frame(width: diameter, height: diameter)
                .overlay {
                    Circle()
                        .strokeBorder(accent.opacity(0.60), lineWidth: max(1, diameter * 0.04))
                        .padding(diameter * 0.16)
                }
                .overlay {
                    Circle()
                        .fill(Color(white: 0.14))
                        .frame(width: diameter * 0.22, height: diameter * 0.22)
                }
        }
        .allowsHitTesting(false)
    }
}

private struct ImmersiveStereoFloatingTonearm: View {
    let stageSize: CGSize
    let vinylDiameter: CGFloat
    let angleDegrees: Double
    let stylusLift: Double
    let parallaxOffset: CGSize

    var body: some View {
        let s = min(stageSize.width, stageSize.height)
        let pivot = CGPoint(x: stageSize.width * 0.895, y: stageSize.height * 0.185)
        let baseW = s * 0.155
        let baseH = s * 0.28
        let anchor = UnitPoint(x: pivot.x / max(stageSize.width, 1), y: pivot.y / max(stageSize.height, 1))
        let drop = s * CGFloat(0.018 + stylusLift * 0.030)

        ZStack {
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.08))
                .frame(width: baseW, height: baseH)
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.28), .white.opacity(0.04), .black.opacity(0.32)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                }
                .shadow(color: .black.opacity(0.36), radius: s * 0.02, y: s * 0.01)
                .position(x: pivot.x, y: pivot.y + baseH * 0.13)

            stereoArmCanvas(scale: s, pivot: pivot, isShadow: true)
                .rotationEffect(.degrees(angleDegrees * 0.72), anchor: anchor)
                .offset(x: -drop * 0.72, y: drop)
                .blur(radius: s * CGFloat(0.010 + stylusLift * 0.018))
                .opacity(0.45 - stylusLift * 0.14)

            stereoArmCanvas(scale: s, pivot: pivot, isShadow: false)
                .rotationEffect(.degrees(angleDegrees * 0.72), anchor: anchor)
                .scaleEffect(1.0 + stylusLift * 0.022, anchor: anchor)
                .offset(parallaxOffset)
        }
        .frame(width: stageSize.width, height: stageSize.height)
        .allowsHitTesting(false)
    }

    private func stereoArmCanvas(scale s: CGFloat, pivot: CGPoint, isShadow: Bool) -> some View {
        Canvas(rendersAsynchronously: true) { ctx, _ in
            let rodEnd = CGPoint(x: pivot.x - s * 0.056, y: pivot.y + s * 0.505)
            let headEnd = CGPoint(x: rodEnd.x - s * 0.050, y: rodEnd.y + s * 0.084)

            if isShadow {
                var arm = Path()
                arm.move(to: CGPoint(x: pivot.x, y: pivot.y - s * 0.05))
                arm.addLine(to: rodEnd)
                arm.addLine(to: headEnd)
                ctx.stroke(arm, with: .color(.black), style: StrokeStyle(lineWidth: s * 0.026, lineCap: .round, lineJoin: .round))
                return
            }

            let weightRect = CGRect(x: pivot.x - s * 0.045, y: pivot.y - s * 0.080, width: s * 0.090, height: s * 0.058)
            ctx.fill(Path(roundedRect: weightRect, cornerRadius: s * 0.012), with: .linearGradient(
                Gradient(colors: [Color(white: 0.25), Color(white: 0.09), Color(white: 0.17)]),
                startPoint: CGPoint(x: weightRect.minX, y: weightRect.minY),
                endPoint: CGPoint(x: weightRect.maxX, y: weightRect.maxY)
            ))

            let turretRect = CGRect(x: pivot.x - s * 0.055, y: pivot.y - s * 0.032, width: s * 0.110, height: s * 0.098)
            let turretPath = Path(roundedRect: turretRect, cornerRadius: s * 0.016)
            ctx.fill(turretPath, with: .linearGradient(
                Gradient(colors: [Color(white: 0.22), Color(white: 0.07), Color(white: 0.13)]),
                startPoint: CGPoint(x: turretRect.minX, y: turretRect.minY),
                endPoint: CGPoint(x: turretRect.maxX, y: turretRect.maxY)
            ))
            ctx.stroke(turretPath, with: .color(.white.opacity(0.22)), lineWidth: 0.9)

            var tube = Path()
            tube.move(to: CGPoint(x: pivot.x, y: pivot.y + s * 0.02))
            tube.addLine(to: rodEnd)
            let tubeW = max(3.4, s * 0.022)
            ctx.stroke(tube, with: .color(Color(white: 0.24)), style: StrokeStyle(lineWidth: tubeW, lineCap: .round))
            ctx.stroke(tube, with: .linearGradient(
                Gradient(colors: [Color(white: 0.86), Color(white: 0.60), Color(white: 0.76)]),
                startPoint: pivot,
                endPoint: rodEnd
            ), style: StrokeStyle(lineWidth: tubeW * 0.74, lineCap: .round))

            var ridge = Path()
            ridge.move(to: CGPoint(x: pivot.x - tubeW * 0.14, y: pivot.y + s * 0.02))
            ridge.addLine(to: CGPoint(x: rodEnd.x - tubeW * 0.14, y: rodEnd.y))
            ctx.stroke(ridge, with: .color(.white.opacity(0.95)), style: StrokeStyle(lineWidth: tubeW * 0.26, lineCap: .round))

            var fingerLift = Path()
            fingerLift.move(to: CGPoint(x: rodEnd.x - s * 0.015, y: rodEnd.y + s * 0.025))
            fingerLift.addQuadCurve(
                to: CGPoint(x: rodEnd.x + s * 0.027, y: rodEnd.y + s * 0.018),
                control: CGPoint(x: rodEnd.x + s * 0.018, y: rodEnd.y + s * 0.035)
            )
            ctx.stroke(fingerLift, with: .color(Color(white: 0.84)), style: StrokeStyle(lineWidth: max(1.2, s * 0.005), lineCap: .round))

            var headshell = Path()
            headshell.move(to: CGPoint(x: rodEnd.x + s * 0.004, y: rodEnd.y - s * 0.006))
            headshell.addLine(to: headEnd)
            ctx.stroke(headshell, with: .linearGradient(
                Gradient(colors: [Color(white: 0.24), Color(white: 0.06)]),
                startPoint: rodEnd,
                endPoint: headEnd
            ), style: StrokeStyle(lineWidth: max(5.2, s * 0.039), lineCap: .butt))
        }
    }
}
