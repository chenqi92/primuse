#if os(iOS)
import SwiftUI
import AVKit
import PrimuseKit

struct FloatingLyricsRootModifier: ViewModifier {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PlayerAppearancePreferences.miniPlayerLyricsKey) private var miniLyrics = false
    @State private var consumerID = UUID()
    @State private var pictureInPicture = LyricsPictureInPicture.shared

    func body(content: Content) -> some View {
        content
            .onAppear { updateDemand() }
            .onChange(of: miniLyrics) { _, _ in updateDemand() }
            .onChange(of: scenePhase) { _, _ in updateDemand() }
            .onDisappear { FloatingLyricsService.shared.setConsumer(consumerID, active: false, player: player) }
            .sheet(isPresented: $pictureInPicture.showsPreview) {
                LyricsPictureInPictureSheet().environment(player)
            }
    }

    private func updateDemand() {
        FloatingLyricsService.shared.setConsumer(consumerID, active: miniLyrics && scenePhase == .active, player: player)
    }
}

struct MiniPlayerLyricsToggles: View {
    let inMenu: Bool
    @AppStorage(PlayerAppearancePreferences.miniPlayerLyricsKey) private var enabled = false
    @AppStorage(PlayerAppearancePreferences.miniPlayerArtistInGapsKey) private var showsArtistInGaps = false

    var body: some View {
        let toggle = Toggle(isOn: $enabled) {
            Label("mini_player_show_lyrics", systemImage: "captions.bubble")
        }
        .accessibilityIdentifier("miniPlayerLyricsToggle")
        if inMenu {
            toggle
        } else {
            toggle.settingsAnchor("player.miniPlayerLyrics")
        }
        if enabled {
            Toggle(isOn: $showsArtistInGaps) {
                Label("mini_player_show_artist_in_gaps", systemImage: "person")
            }
            .accessibilityIdentifier("miniPlayerArtistInGapsToggle")
        }
    }
}

struct FloatingLyricsMenuItems: View {
    var item: NowPlayingMenuItem? = nil
    @Environment(AudioPlayerService.self) private var player
    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var controlsStorage = ""

    private func shows(_ option: NowPlayingMenuItem) -> Bool {
        (item == nil || item == option) && NowPlayingControlLayoutCache.layout(for: controlsStorage).showsMenuItem(option)
    }

    var body: some View {
        if player.currentSong != nil, !player.currentItemIsSpokenWord, !player.isLiveRadio {
            if shows(.miniPlayerLyrics) {
                MiniPlayerLyricsToggles(inMenu: true)
            }
            if shows(.floatingLyrics), LyricsPictureInPicture.isSupported,
               !player.isMusicVideoPlaybackActive {
                Button { LyricsPictureInPicture.shared.showsPreview = true } label: {
                    Label("lyrics_pip_title", systemImage: "pip")
                }
                .accessibilityIdentifier("lyricsPictureInPicture")
            }
        }
    }
}

private struct LyricsPictureInPictureSheet: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var consumerID = UUID()
    @State private var pictureInPicture = LyricsPictureInPicture.shared
    private let service = FloatingLyricsService.shared

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                LyricsPictureInPicturePreview()
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(service.presentation.current ?? service.title)
                Button {
                    if pictureInPicture.isActive { pictureInPicture.stop() }
                    else { pictureInPicture.start() }
                } label: {
                    Label(pictureInPicture.isActive ? "lyrics_pip_stop" : "lyrics_pip_start",
                          systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!pictureInPicture.isActive && (!pictureInPicture.isPossible || pictureInPicture.isStarting || !service.isAvailable))
                .accessibilityIdentifier("lyricsPictureInPictureStart")
            }
            .padding(24)
            .navigationTitle("lyrics_pip_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("done") { dismiss() } } }
            .alert("lyrics_pip_title", isPresented: Binding(
                get: { pictureInPicture.errorMessage != nil }, set: { if !$0 { pictureInPicture.errorMessage = nil } }
            )) {
                Button("done", role: .cancel) { pictureInPicture.errorMessage = nil }
            } message: { Text(pictureInPicture.errorMessage ?? "") }
        }
        .presentationDetents([.medium, .large])
        .onAppear { updateDemand() }
        .onChange(of: scenePhase) { _, _ in updateDemand() }
        .onDisappear { service.setConsumer(consumerID, active: false, player: player) }
    }

    private func updateDemand() {
        service.setConsumer(consumerID, active: scenePhase == .active, player: player)
    }
}

private struct LyricsPictureInPicturePreview: UIViewRepresentable {
    func makeUIView(context: Context) -> LyricsSampleBufferView {
        let view = LyricsSampleBufferView()
        LyricsPictureInPicture.shared.attach(view)
        return view
    }
    func updateUIView(_ uiView: LyricsSampleBufferView, context: Context) {}
    static func dismantleUIView(_ uiView: LyricsSampleBufferView, coordinator: ()) {
        LyricsPictureInPicture.shared.detach(uiView)
    }
}
#endif
