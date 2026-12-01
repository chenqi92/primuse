import SwiftUI

/// "Keep albums as mastered": in Smart crossfade, an album's consecutive
/// tracks (and neighbouring CUE tracks of one file) join gapless instead of
/// being blended. Shown only where it applies, so both settings screens mount
/// this one row and neither has to know when.
struct KeepAlbumsAsMasteredRow: View {
    @Bindable var settings: PlaybackSettingsStore

    var body: some View {
        if settings.crossfadeEnabled, settings.crossfadeMode == .smart {
            Toggle(isOn: $settings.keepAlbumsAsMastered) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("keep_albums_as_mastered")
                    Text("keep_albums_as_mastered_desc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .settingsAnchor("playback.keepAlbums")
            .disabled(settings.outputMode == .highFidelity)
        }
    }
}
