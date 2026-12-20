#if os(iOS)
import PrimuseKit
import SwiftUI

/// 环境音页上「混音」的入口。
struct AmbientSoundMixerEntryButton: View {
    let action: () -> Void

    var body: some View {
        let tint = ListeningSpace.ambient.tint
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "slider.vertical.3")
                    .font(.subheadline.weight(.semibold))
                VStack(alignment: .leading, spacing: 1) {
                    Text("ambient_mixer_title")
                        .font(.subheadline.weight(.semibold))
                    Text(verbatim: AmbientSoundMixerCopy.limitHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(tint.opacity(0.12), in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("ambient.mixer.open")
    }
}

/// 环境音混音页:从环境音页已经列出的那些段里挑几段一起循环,各自调音量,一起暂停、接着放或全部停掉。
/// 关掉这一页混音就停,播放器全部释放;主播放器只在混音开始出声时被暂停,队列不动。
struct AmbientSoundMixerView: View {
    let songs: [Song] // crash-pattern: allow library-array-property bounded ambient sounds already listed on the ambient page

    @Environment(\.dismiss) private var dismiss
    @Environment(SourceManager.self) private var sourceManager
    @Environment(AudioPlayerService.self) private var player
    @State private var mixer: AmbientSoundMixer?

    var body: some View {
        NavigationStack {
            Group {
                if let mixer {
                    AmbientSoundMixerContent(mixer: mixer, songs: songs)
                } else {
                    Color.clear
                }
            }
            .navigationTitle("ambient_mixer_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
        }
        .onAppear {
            if mixer == nil {
                mixer = .live(sourceManager: sourceManager, player: player)
            }
        }
        .onDisappear {
            mixer?.close()
            mixer = nil
        }
    }
}

private enum AmbientSoundMixerCopy {
    static var limitHint: String {
        String(format: String(localized: "ambient_mixer_limit_format"), AmbientSoundMixer.maximumChannels)
    }
}

private struct AmbientSoundMixerContent: View {
    let mixer: AmbientSoundMixer
    let songs: [Song] // crash-pattern: allow library-array-property bounded ambient sounds already listed on the ambient page

    var body: some View {
        let tint = ListeningSpace.ambient.tint
        List {
            Section {
                if mixer.channels.isEmpty {
                    Text(verbatim: AmbientSoundMixerCopy.limitHint)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(mixer.channels) { channel in
                        channelRow(channel, tint: tint)
                    }
                    transportRow(tint: tint)
                }
            }
            Section {
                ForEach(songs, id: \.id) { song in
                    soundRow(song, tint: tint)
                }
            }
        }
    }

    private func channelRow(_ channel: AmbientSoundMixerChannel, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let song = songs.first(where: { $0.id == channel.songID }) {
                    artwork(song, side: 32)
                }
                Text(verbatim: channel.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    mixer.remove(channel.songID)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("ambient_mixer_remove"))
            }
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Slider(
                    value: Binding(
                        get: { Double(channel.volume) },
                        set: { mixer.setVolume(Float($0), for: channel.songID) }
                    ),
                    in: 0...1
                )
                .tint(tint)
                .accessibilityLabel(Text(verbatim: String(
                    format: String(localized: "ambient_mixer_volume_format"), channel.title
                )))
                Image(systemName: "speaker.wave.3.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
    }

    private func transportRow(tint: Color) -> some View {
        HStack(spacing: 12) {
            Button {
                mixer.togglePlayback()
            } label: {
                Group {
                    if mixer.isPlaying {
                        Label("pause", systemImage: "pause.fill")
                    } else {
                        Label("play", systemImage: "play.fill")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
            Button(role: .destructive) {
                mixer.stop()
            } label: {
                Label("ambient_mixer_stop", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 2)
    }

    private func soundRow(_ song: Song, tint: Color) -> some View {
        let isMixing = mixer.isMixing(song.id)
        let isPending = mixer.isPending(song.id)
        let isUnavailable = mixer.lastUnavailableSongID == song.id
        return Button {
            if isMixing || isPending {
                mixer.remove(song.id)
            } else {
                Task { await mixer.add(song) }
            }
        } label: {
            HStack(spacing: 12) {
                artwork(song, side: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: song.title)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if isUnavailable {
                        Text("ambient_mixer_unavailable")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if isPending {
                    ProgressView()
                } else {
                    Image(systemName: isMixing ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title3)
                        .foregroundStyle(isMixing ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary))
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isMixing && !isPending && !mixer.canAddMore)
        .accessibilityAddTraits(isMixing ? .isSelected : [])
    }

    private func artwork(_ song: Song, side: CGFloat) -> some View {
        CachedArtworkView(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: side,
            cornerRadius: 8,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            showsPlaceholder: false
        )
        .frame(width: side, height: side)
        .background {
            AmbientSoundArtwork(song: song, symbolScale: 0.42, showsRipples: false)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityHidden(true)
    }
}
#endif
