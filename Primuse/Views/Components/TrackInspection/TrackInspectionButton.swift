#if !os(tvOS)
import SwiftUI
import PrimuseKit

struct TrackInspectionButton: View {
    let song: Song
    var present: ((TrackInspectionRequest) -> Void)?
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?
    @State private var inspection: TrackInspectionRequest?

    var body: some View {
        Group {
            if let player, player.currentSong?.id == song.id, player.currentSong?.sourceID == song.sourceID,
               !player.currentItemIsSpokenWord, !player.isLiveRadio, !player.isMusicVideoPlaybackActive,
               TrackInspectionRequest.supports(song) {
                Button {
                    guard let current = player.currentSong, current.id == song.id, current.sourceID == song.sourceID else { return }
                    let request = TrackInspectionRequest(song: current)
                    #if os(macOS)
                    MacTrackInspectionPanel.open(request, player: player)
                    present?(request)
                    #else
                    if let present { present(request) }
                    else { inspection = request }
                    #endif
                } label: {
                    Label("inspection_title", systemImage: "waveform.badge.magnifyingglass")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("nowPlaying.inspectTrack")
            }
        }
        #if os(iOS)
        // 弹窗宿主挂在无条件外层，避免自然切歌时按钮消失连带撕毁正在查看的分析面板。
        .sheet(item: $inspection) { item in
            TrackInspectionScreen(request: item) { inspection = nil }
        }
        #endif
    }
}

#if os(macOS)
import AppKit

/// A single floating utility window can stay alongside the transport. Its host
/// and analysis are released on close, including Cmd-W and the window button.
@MainActor
private final class MacTrackInspectionPanel: NSObject, NSWindowDelegate {
    private static let shared = MacTrackInspectionPanel()
    private var panel: NSPanel?
    private var run: TrackInspectionRun?

    static func open(_ request: TrackInspectionRequest, player: AudioPlayerService) {
        shared.show(request, player: player)
    }

    private func show(_ request: TrackInspectionRequest, player: AudioPlayerService) {
        panel?.close()
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 660),
                             styleMask: [.titled, .closable, .resizable, .utilityWindow],
                             backing: .buffered, defer: false)
        let run = TrackInspectionRun()
        let screen = TrackInspectionScreen(request: request, run: run) { [weak window] in window?.close() }
        window.title = String(localized: "inspection_title")
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.collectionBehavior.insert(.fullScreenAuxiliary)
        window.contentView = NSHostingView(rootView: screen.environment(player))
        window.contentMinSize = NSSize(width: 430, height: 380)
        window.delegate = self
        window.center()
        self.run = run
        panel = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSPanel === panel else { return }
        run?.stop()
        run = nil
        panel = nil
    }
}
#endif
#endif
