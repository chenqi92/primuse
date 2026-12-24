#if os(iOS)
import PrimuseKit
import SwiftUI

/// 艺人页头图上的动态视频(#613)：设了才有。不动的时候(关了动态封面、低电量、减少动态效果、发热)
/// 停在视频首帧；视频还没备好时透出底下的静态头图。
struct ArtistMotionHeaderLayer: View {
    let artistID: String
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityPlayAnimatedImages) private var playAnimatedImages

    var body: some View {
        if let asset = MotionCoverStore.shared.asset(for: .artist(artistID)) {
            MotionArtworkVideoView(
                url: MotionCoverStore.videoURL(for: asset),
                displayMode: displayMode,
                posterURL: MotionCoverStore.posterURL(for: asset)
            ) {
                Color.clear
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var displayMode: ArtworkAnimationDisplayMode {
        ArtworkAnimationPolicy(
            isEnabled: AnimatedArtworkPreferences.shared.animatedArtworkEnabled,
            presentationRole: .animatedHero,
            isVisible: true,
            isSceneActive: scenePhase == .active,
            requiresPlayback: false,
            isPlaying: false,
            reduceMotion: reduceMotion,
            playAnimatedImages: playAnimatedImages,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalCondition: Self.thermalCondition(ProcessInfo.processInfo.thermalState)
        ).displayMode
    }

    private static func thermalCondition(_ state: ProcessInfo.ThermalState) -> ArtworkThermalCondition {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .critical
        }
    }
}

/// 艺人页「⋯ › 头图与颜色」(#613)：这一位艺人的动态头图和整页颜色。
struct ArtistPageAppearanceEditor: View {
    let artist: Artist
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ArtistPageColorPreferences.storageKey) private var colorsRaw = ""

    private var customHex: String? { ArtistPageColorPreferences.hex(for: artist.id, in: colorsRaw) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        MotionCoverEditorView(owner: .artist(artist.id)) {
                            ArtistArtworkView(artist: artist, size: 96, cornerRadius: 12)
                        }
                    } label: {
                        LabeledContent {
                            Text(MotionCoverDisplay.statusKey(owner: .artist(artist.id), albumID: nil))
                        } label: {
                            Label("artist_page_motion_header", systemImage: "play.rectangle")
                        }
                    }
                } footer: {
                    Text("artist_page_motion_header_footer")
                }

                Section {
                    Toggle(isOn: Binding(
                        snapshot: customHex != nil,
                        set: { on in setColor(on ? customHex ?? AppThemePreferences.defaultCustomBackdropHex : nil) }
                    )) {
                        Label("artist_page_custom_color", systemImage: "paintpalette")
                    }
                    if let customHex {
                        ColorPicker(
                            "artist_page_color",
                            selection: Binding(
                                snapshot: Color(hex: customHex),
                                set: { setColor(AppThemePreferences.hex(from: $0)) }
                            ),
                            supportsOpacity: false
                        )
                    }
                } footer: {
                    Text("artist_page_custom_color_footer")
                }
            }
            .navigationTitle("artist_page_appearance_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
        }
    }

    private func setColor(_ hex: String?) {
        colorsRaw = ArtistPageColorPreferences.setting(hex, for: artist.id, in: colorsRaw)
    }
}

/// The artist name and optional official wordmark share one stable layout,
/// including long names and Dynamic Type.
struct ArtistHeroTitleBlock: View {
    let name: String
    var nameArtwork: PlatformImage? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: name)
                .font(.largeTitle.weight(.heavy))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .shadow(color: .black.opacity(0.22), radius: 12, y: 2)
                .frame(maxWidth: .infinity)
                .opacity(showsNameArtwork ? 0 : 1)
                .overlay(alignment: .bottom) {
                    if let nameArtwork, showsNameArtwork {
                        GeometryReader { geometry in
                            let width = min(320, geometry.size.width * 0.73)
                            let aspect = nameArtwork.size.width / max(1, nameArtwork.size.height)
                            let height = min(80, width / max(0.01, aspect))
                            Image(uiImage: nameArtwork)
                                .renderingMode(.original)
                                .resizable()
                                .scaledToFit()
                                .frame(width: width, height: height)
                                .position(x: geometry.size.width / 2, y: geometry.size.height - height / 2)
                        }
                    }
                }
                // The invisible text remains a layout ruler. A graphic never
                // adds a second name or shifts the playback controls.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(name)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(showsNameArtwork ? "artistDetail.nameArtwork" : "artistDetail.artistName")
        }
        .frame(maxWidth: .infinity)
    }

    private var showsNameArtwork: Bool {
        nameArtwork != nil && !dynamicTypeSize.isAccessibilitySize
    }
}
#endif
