import SwiftUI
import PrimuseKit

#if os(iOS)
import AVFoundation
import UIKit

struct GramophoneDiscPicker: View {
    @AppStorage(VinylPressingStyle.storageKey) private var rawStyle = ""
    @AppStorage(VinylPressingStyle.legacyDuoDiscKey) private var legacyDisc = 0

    var body: some View {
        let binding = Binding<VinylPressingStyle>(
            get: {
                VinylPressingStyle.resolvedStored(
                    rawValue: rawStyle.isEmpty ? nil : rawStyle,
                    legacyDuoDisc: legacyDisc
                )
            },
            set: { newValue in
                rawStyle = newValue.rawValue
            }
        )
        VinylPressingMenuPicker(selection: binding, titleKey: "duo_disc")
    }
}
#endif

/// 仅挂在系统已识别的横向桌面折痕上。普通播放页及其歌词、队列选择保持不变。
struct DuoGramophoneMode: ViewModifier {
    let fold: NowPlayingTabletopGeometry
    let motion: NowPlayingFoldMotion
    let eligible: Bool
    let active: Bool
    @AppStorage(GramophoneProjection.enabledKey) private var enabled = true
    @State private var inRange: Bool?
    @State private var showsPlayer = false
    @State private var unavailable = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        #if os(iOS)
        let isTabletop = inRange ?? GramophoneProjection.isTabletop(degrees: motion.displayAngle, wasTabletop: false)
        let offered = enabled && eligible && isTabletop && !unavailable
        Group {
            if offered && !showsPlayer {
                GramophoneStage(fold: fold, motion: motion, active: active,
                                showPlayer: { showsPlayer = true }, failed: { unavailable = true })
                    .transition(.opacity)
            } else {
                content.overlay(alignment: .topLeading) {
                    if offered {
                        Button { showsPlayer = false } label: {
                            Image(systemName: "opticaldisc.fill")
                                .font(.system(size: 21)).frame(width: 44, height: 44)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, fold.leading + 14).padding(.top, fold.topSafeArea + 2)
                        .accessibilityLabel(Text("duo_gramophone"))
                        .accessibilityIdentifier("player.duo.gramophone.show")
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showsPlayer)
        .onChange(of: motion.displayAngle, initial: true) { _, angle in
            inRange = GramophoneProjection.isTabletop(degrees: angle, wasTabletop: inRange == true)
        }
        .onChange(of: offered) { _, available in
            if !available { showsPlayer = false }
        }
        #else
        content
        #endif
    }
}

#if os(iOS)
private struct GramophoneStage: View {
    let fold: NowPlayingTabletopGeometry
    let motion: NowPlayingFoldMotion
    let active: Bool
    let showPlayer: () -> Void
    let failed: () -> Void
    @Environment(AudioPlayerService.self) private var player
    @Environment(ThemeService.self) private var theme
    @Environment(SourceManager.self) private var sources: SourceManager?
    @Environment(\.scenePhase) private var phase
    @Environment(\.playerSurfaceIsAwake) private var awake
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(VinylPressingStyle.storageKey) private var rawPressingStyle = ""
    @AppStorage(VinylPressingStyle.legacyDuoDiscKey) private var legacyDisc = 0
    @AppStorage(GramophoneEraBlend.storageKey) private var evolution = GramophoneEraBlend.defaultProgress
    @State private var camera: GramophoneViewpoint?
    @State private var requesting = false
    @AppStorage(GramophoneProjection.trackingKey) private var tracking = false
    @State private var unavailable = false
    @State private var viewpoint = SIMD2<Float>.zero
    @GestureState private var drag = CGSize.zero
    @State private var cover: CGImage?
    @State private var loadedCoverSubject: ArtworkCardGlowSubject?

    private struct CoverLoadKey: Equatable {
        let subject: ArtworkCardGlowSubject?
        let isVisible: Bool
    }

    private var visible: Bool { active && awake && phase == .active }

    private var seed: String {
        NowPlayingTurntableDeckView.pressingSeed(for: player.currentSong)
    }

    private var resolvedPressing: VinylPressingStyle {
        VinylPressingStyle.resolvedStored(
            rawValue: rawPressingStyle.isEmpty ? nil : rawPressingStyle,
            legacyDuoDisc: legacyDisc
        ).resolved(seed: seed)
    }

    private var stageBackgroundColors: [Color] {
        let blend = GramophoneEraBlend(progress: evolution)
        let w = blend.weights
        if w.w > 0.45 {
            return [
                theme.artworkAccentColor.opacity(0.36),
                Color(red: 0.08, green: 0.09, blue: 0.14),
                Color(red: 0.02, green: 0.02, blue: 0.03)
            ]
        } else if w.z > 0.45 {
            return [
                Color(red: 0.19, green: 0.21, blue: 0.26),
                Color(red: 0.08, green: 0.09, blue: 0.12),
                Color(red: 0.02, green: 0.022, blue: 0.028)
            ]
        } else if w.y > 0.45 {
            return [
                Color(red: 0.34, green: 0.25, blue: 0.16),
                Color(red: 0.13, green: 0.10, blue: 0.07),
                Color(red: 0.03, green: 0.024, blue: 0.022)
            ]
        }
        return [
            Color(red: 0.39, green: 0.205, blue: 0.095),
            Color(red: 0.14, green: 0.08, blue: 0.055),
            Color(red: 0.032, green: 0.021, blue: 0.022)
        ]
    }

    var body: some View {
        let subject = ArtworkCardGlowSubject(song: player.currentSong, coverRevision: player.coverRevision)
        GeometryReader { geo in
            let hinge = (fold.foldMinY + fold.foldMaxY) * 0.5
            let span = max(1, geo.size.width * 0.37)
            let offset = SIMD2(Float(drag.width / span), Float(-drag.height / span))
            ZStack(alignment: .top) {
                RadialGradient(colors: stageBackgroundColors,
                               center: UnitPoint(x: 0.44, y: 0.47),
                               startRadius: 0, endRadius: geo.size.height * 0.64)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: GramophoneEraBlend(progress: evolution).dominantEra)

                GramophoneCanvas(
                    hinge: hinge,
                    safeTop: fold.topSafeArea + 16,
                    safeBottom: fold.bottomSafeArea + 58,
                    degrees: Float(motion.displayAngle),
                    viewpoint: viewpoint + offset,
                    disc: resolvedPressing.metalShaderIndex,
                    discSeedPhase: Float(VinylPressingStyle.phaseUnit(seed: seed)),
                    evolution: evolution,
                    spinning: visible && player.isPlaying && !reduceMotion
                        && !ProcessInfo.processInfo.isLowPowerModeEnabled,
                    isVisible: visible,
                    cover: cover,
                    failed: failed
                )
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 8)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        guard !tracking else { return }
                        viewpoint.x = max(-1, min(1, viewpoint.x + Float(value.translation.width / span)))
                        viewpoint.y = max(-1, min(1, viewpoint.y - Float(value.translation.height / span)))
                    })
                .onTapGesture(perform: showPlayer)
                .accessibilityElement()
                .accessibilityLabel(Text("duo_gramophone"))
                .accessibilityAction(named: Text("now_playing"), showPlayer)
                .accessibilityAdjustableAction { direction in
                    viewpoint.x = max(-1, min(1, viewpoint.x + (direction == .increment ? 0.25 : -0.25)))
                }
                Capsule().fill(.white.opacity(0.42)).frame(width: 48, height: 5)
                    .playerGrabberVisibility().padding(.top, fold.topSafeArea + 6)

                HStack {
                    menu
                    Spacer()
                    Button {
                        if tracking { tracking = false }
                        else { requesting = true }
                    } label: {
                        Image(systemName: tracking ? "camera.fill" : "camera")
                            .foregroundStyle(tracking ? Color.green : Color.white.opacity(0.83))
                            .frame(width: 44, height: 44).contentShape(Circle())
                    }
                    .accessibilityLabel(Text("duo_viewpoint"))
                    .accessibilityAddTraits(tracking ? .isSelected : [])
                    .accessibilityIdentifier("player.duo.gramophone.camera")
                }
                .font(.system(size: 19, weight: .regular))
                .buttonStyle(.plain)
                .padding(.leading, fold.leading + 16).padding(.trailing, fold.trailing + 16)
                .padding(.top, fold.topSafeArea + 3)

                // 下半屏桌面边缘的留声机跨年代演变拖动小组件（不叠加多余文字说明，由器物轮廓自然呈现）
                VStack {
                    Spacer()
                    GramophoneEvolutionScrubber(
                        progress: $evolution,
                        accentColor: theme.artworkAccentColor,
                        reduceMotion: reduceMotion
                    )
                    .padding(.horizontal, max(24, fold.leading + 24))
                    .padding(.bottom, max(16, fold.bottomSafeArea + 10))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .preferredColorScheme(.dark)
        .task(id: CoverLoadKey(subject: subject, isVisible: visible)) {
            if subject != loadedCoverSubject {
                cover = nil
                loadedCoverSubject = nil
            }
            guard visible, let subject, let sources else { return }
            guard loadedCoverSubject != subject || cover == nil else { return }
            let image = await CachedArtworkView.resolveImage(
                coverRef: subject.coverRef, songID: subject.songID, size: 512,
                sourceID: subject.sourceID, filePath: subject.filePath, fileFormat: subject.fileFormat,
                sourceManager: sources, cacheDiscriminator: String(subject.coverRevision)
            )
            guard !Task.isCancelled, visible else { return }
            cover = image?.platformCGImage
            loadedCoverSubject = subject
        }
        .task(id: requesting) {
            guard requesting else { return }
            guard AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil else {
                requesting = false
                unavailable = true
                return
            }
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled && requesting else { return }
            requesting = false
            tracking = granted
            unavailable = !granted
        }
        .onChange(of: visible && tracking, initial: true) { _, shouldTrack in
            if shouldTrack && AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                startTracking()
            } else {
                if shouldTrack { tracking = false }
                stopTracking()
            }
        }
        .onChange(of: phase) { _, value in
            if value == .background { stopTracking() }
        }
        .onDisappear { stopTracking() }
        .alert("duo_camera_unavailable", isPresented: $unavailable) {
            if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                Button("transcript_generation_open_settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
            Button("cancel", role: .cancel) {}
        }
    }

    private var menu: some View {
        Menu {
            GramophoneDiscPicker().pickerStyle(.inline)
            Divider()
            Button(action: showPlayer) {
                Label("now_playing", systemImage: "playpause")
            }
            Button {
                tracking = false
                viewpoint = .zero
            } label: {
                Label("duo_reset_view", systemImage: "scope")
            }
        } label: {
            Image(systemName: "opticaldisc")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.84))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .accessibilityLabel(Text("duo_gramophone"))
        .accessibilityIdentifier("player.duo.gramophone")
    }

    private func startTracking() {
        guard camera == nil else { return }
        viewpoint = .zero
        let source = GramophoneViewpoint { offset in
            guard tracking, camera != nil else { return }
            if let offset { viewpoint = offset }
            else { tracking = false; stopTracking(); unavailable = true }
        }
        camera = source
        source.start()
    }

    private func stopTracking() {
        requesting = false
        camera?.stop()
        camera = nil
    }
}

/// 留声机从古典号角向现代悬浮唱机连续演变的触觉拖动轨道小组件。
private struct GramophoneEvolutionScrubber: View {
    @Binding var progress: Double
    let accentColor: Color
    let reduceMotion: Bool
    @State private var lastSnappedEra: GramophoneEra?

    var body: some View {
        let clamped = min(max(progress, 0), 1)
        let dominant = GramophoneEraBlend(progress: clamped).dominantEra

        HStack(spacing: 12) {
            Image(systemName: GramophoneEra.antiqueHorn.symbolName)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(clamped < 0.2 ? 0.92 : 0.45))

            GeometryReader { trackGeo in
                let trackWidth = max(1, trackGeo.size.width)
                let thumbX = trackWidth * CGFloat(clamped)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.14))
                        .frame(height: 4)

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.88, green: 0.62, blue: 0.30), accentColor],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(4, thumbX), height: 4)

                    // 四个纪元刻度锚点，可点选直达或拖动磁吸
                    ForEach(GramophoneEra.allCases) { era in
                        let markX = trackWidth * CGFloat(era.landmark)
                        Circle()
                            .fill(era.landmark <= clamped + 0.01 ? Color.white : Color.white.opacity(0.32))
                            .frame(width: era == dominant ? 7 : 5, height: era == dominant ? 7 : 5)
                            .position(x: markX, y: trackGeo.size.height * 0.5)
                    }

                    Circle()
                        .fill(.white)
                        .frame(width: 20, height: 20)
                        .shadow(color: .black.opacity(0.36), radius: 5, y: 2)
                        .overlay {
                            Circle()
                                .fill(accentColor)
                                .frame(width: 7, height: 7)
                        }
                        .position(x: thumbX, y: trackGeo.size.height * 0.5)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let raw = Double(value.location.x / trackWidth)
                            let snapped = GramophoneEraBlend.snapped(raw)
                            if let landmark = snapped.landmark, landmark != lastSnappedEra {
                                lastSnappedEra = landmark
                                UISelectionFeedbackGenerator().selectionChanged()
                            } else if snapped.landmark == nil {
                                lastSnappedEra = nil
                            }
                            progress = snapped.progress
                        }
                )
            }
            .frame(height: 28)

            Image(systemName: GramophoneEra.modernAcrylic.symbolName)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(clamped > 0.8 ? 0.92 : 0.45))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: 320)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.6)
        }
        .accessibilityElement()
        .accessibilityLabel(Text("duo_era_evolution"))
        .accessibilityValue(Text(LocalizedStringKey(dominant.accessibilityKey)))
        .accessibilityAdjustableAction { direction in
            let nextIndex = min(max(dominant.rawValue + (direction == .increment ? 1 : -1), 0), 3)
            if let target = GramophoneEra(rawValue: nextIndex) {
                withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.82)) {
                    progress = target.landmark
                }
            }
        }
        .accessibilityIdentifier("player.duo.gramophone.evolution")
    }
}
#endif
