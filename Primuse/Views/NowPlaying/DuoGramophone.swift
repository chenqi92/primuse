import SwiftUI
import PrimuseKit

#if os(iOS)
import AVFoundation

private enum RecordFinish {
    static let key = "primuse.player.duo.gramophone.disc"
    static let marble = 0
    static let vinyl = 1
    static let picture = 2
}

struct GramophoneDiscPicker: View {
    @AppStorage(RecordFinish.key) private var finish = RecordFinish.marble

    var body: some View {
        Picker("duo_disc", selection: $finish) {
            Text("duo_marble").tag(RecordFinish.marble)
            Text("immersive_disc_vinyl").tag(RecordFinish.vinyl)
            Text("cover").tag(RecordFinish.picture)
        }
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
    @Environment(SourceManager.self) private var sources: SourceManager?
    @Environment(\.scenePhase) private var phase
    @Environment(\.playerSurfaceIsAwake) private var awake
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(RecordFinish.key) private var finish = RecordFinish.marble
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

    var body: some View {
        let subject = ArtworkCardGlowSubject(song: player.currentSong, coverRevision: player.coverRevision)
        GeometryReader { geo in
            let hinge = (fold.foldMinY + fold.foldMaxY) * 0.5
            let span = max(1, geo.size.width * 0.37)
            let offset = SIMD2(Float(drag.width / span), Float(-drag.height / span))
            ZStack(alignment: .top) {
                RadialGradient(colors: [Color(red: 0.39, green: 0.205, blue: 0.095),
                                        Color(red: 0.14, green: 0.08, blue: 0.055),
                                        Color(red: 0.032, green: 0.021, blue: 0.022)],
                               center: UnitPoint(x: 0.44, y: 0.47),
                               startRadius: 0, endRadius: geo.size.height * 0.62)
                GramophoneCanvas(hinge: hinge, safeTop: fold.topSafeArea + 16, safeBottom: fold.bottomSafeArea,
                                 degrees: Float(motion.displayAngle), viewpoint: viewpoint + offset,
                                 disc: finish, spinning: visible && player.isPlaying && !reduceMotion
                                    && !ProcessInfo.processInfo.isLowPowerModeEnabled,
                                 isVisible: visible,
                                 cover: cover, failed: failed)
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
#endif
