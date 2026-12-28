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

/// 环境音混音页:从环境音页已经列出的那些段里挑几段一起循环,各自调音量,一起暂停、接着放或全部停掉,
/// 也可以存成一份混音下次一点就放。
/// 混音器归 App(`AmbientSoundMixer.shared`),这一页只是打开它:关掉这一页混音接着放,要停点「停止混音」;
/// 主播放器只在混音开始出声时被暂停,队列不动。
struct AmbientSoundMixerView: View {
    let mixer: AmbientSoundMixer
    let songs: [Song] // crash-pattern: allow library-array-property bounded ambient sounds already listed on the ambient page
    /// 从一段都没有到第一段出声的那一刻(环境音页据此带上快捷定时,和点声音卡开播一样)。
    var onMixStarted: () -> Void = {}

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AmbientSoundMixerContent(mixer: mixer, songs: songs, onMixStarted: onMixStarted)
                .navigationTitle("ambient_mixer_title")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("done") { dismiss() }
                    }
                }
        }
        .onDisappear {
            mixer.mixerPageDidClose()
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
    let onMixStarted: () -> Void

    @State private var isNamingNewMix = false
    @State private var nameDraft = ""

    private var store: AmbientSoundMixStore { .shared }

    var body: some View {
        let tint = ListeningSpace.ambient.tint
        List {
            Section {
                Toggle("ambient_mixer_play_alongside_music", isOn: Binding(
                    snapshot: mixer.playsAlongsideMusic,
                    set: { mixer.setPlaysAlongsideMusic($0) }
                ))
                .tint(tint)

                if !mixer.channels.isEmpty {
                    HStack(spacing: 12) {
                        Label("ambient_mixer_master_volume", systemImage: "speaker.wave.2")
                            .font(.subheadline)
                            .lineLimit(1)
                        Slider(
                            value: Binding(
                                snapshot: mixer.masterVolume,
                                set: { mixer.setMasterVolume($0) }
                            ),
                            in: 0...1
                        )
                        .tint(tint)
                    }
                }
            }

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
                    saveRow(tint: tint)
                }
            } footer: {
                if !mixer.channels.isEmpty {
                    Text("ambient_mixer_keeps_playing_hint")
                }
            }
            Section {
                ForEach(songs, id: \.id) { song in
                    soundRow(song, tint: tint)
                }
            }
        }
        .ambientMixNamingAlert(
            title: "ambient_mix_save_as_new",
            message: "ambient_mix_save_message",
            isPresented: $isNamingNewMix,
            name: $nameDraft
        ) { name in
            if let saved = store.save(named: name, channels: mixer.channels) {
                mixer.adoptSavedMix(id: saved.id)
            }
        }
    }

    private func beginSavingNewMix() {
        nameDraft = store.suggestedName
        isNamingNewMix = true
    }

    /// 「存为混音」;这份混音本来就是从一份存下的混音放起来的(或刚存过)时,换成「更新那一份 / 另存一份」。
    @ViewBuilder
    private func saveRow(tint: Color) -> some View {
        if let saved = store.mix(id: mixer.loadedMixID) {
            let isUnchanged = store.isUnchanged(saved, channels: mixer.channels)
            Menu {
                Button {
                    store.update(id: saved.id, channels: mixer.channels)
                } label: {
                    Label {
                        Text(verbatim: String(format: String(localized: "ambient_mix_update_format"), saved.name))
                    } icon: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                }
                .disabled(isUnchanged)
                Button(action: beginSavingNewMix) {
                    Label("ambient_mix_save_as_new", systemImage: "plus.square.on.square")
                }
                .disabled(!store.canSaveNew)
            } label: {
                saveLabel(
                    detail: Text(verbatim: saved.name),
                    systemImage: isUnchanged ? "checkmark.circle" : "square.and.arrow.down",
                    tint: tint
                )
            }
        } else {
            Button(action: beginSavingNewMix) {
                saveLabel(detail: nil, systemImage: "square.and.arrow.down", tint: tint)
            }
            .disabled(!store.canSaveNew)
        }
    }

    private func saveLabel(detail: Text?, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Label("ambient_mix_save", systemImage: systemImage)
                .foregroundStyle(tint)
            Spacer(minLength: 8)
            if let detail {
                detail
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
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
                        snapshot: Double(channel.volume),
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
                let startsMix = mixer.channels.isEmpty && mixer.pendingRequests.isEmpty
                Task {
                    await mixer.add(song)
                    if startsMix, mixer.isPlaying { onMixStarted() }
                }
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

/// 环境音页上混音那一块(iPhone / iPad,#636):
/// - 没在混时是「环境音混音器」入口;混着(放着或暂停着)时换成正在混的那张卡:点卡回到混音器,
///   旁边暂停 / 接着放、停止。关掉混音器、离开这一页,混音都接着放。
/// - 下面一排是存下的混音:点一下换上就放,放着的那份再点是暂停 / 接着放;长按可以重命名、删除。
struct AmbientSoundMixShelf: View {
    let mixer: AmbientSoundMixer
    let openMixer: () -> Void
    let playSavedMix: (AmbientSoundMix) -> Void

    @State private var renamingMix: AmbientSoundMix?
    @State private var nameDraft = ""

    private var store: AmbientSoundMixStore { .shared }

    var body: some View {
        let mixes = store.mixes
        VStack(alignment: .leading, spacing: 10) {
            if mixer.channels.isEmpty {
                AmbientSoundMixerEntryButton(action: openMixer)
            } else {
                AmbientNowMixingCard(
                    mixer: mixer,
                    savedName: store.mix(id: mixer.loadedMixID)?.name,
                    openMixer: openMixer
                )
            }
            if !mixes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(mixes) { mix in
                            chip(mix)
                        }
                    }
                }
                .scrollClipDisabled()
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("ambient_mix_saved_title"))
            }
        }
        .ambientMixNamingAlert(
            title: "ambient_mix_rename",
            isPresented: Binding(
                get: { renamingMix != nil },
                set: { if !$0 { renamingMix = nil } }
            ),
            name: $nameDraft
        ) { name in
            if let mix = renamingMix {
                store.rename(id: mix.id, to: name)
            }
        }
    }

    private func chip(_ mix: AmbientSoundMix) -> some View {
        let tint = ListeningSpace.ambient.tint
        let isLoaded = mixer.loadedMixID == mix.id && !mixer.channels.isEmpty
        let isPlaying = isLoaded && mixer.isPlaying
        let isLoading = mixer.loadingMixID == mix.id
        // 点它就是播放 / 暂停,画点下去的动作;是不是载入的那份看胶囊的实底。
        let symbol = PlaybackGlyph.button(isPlaying: isPlaying)
        return Button {
            if isLoaded {
                mixer.togglePlayback()
            } else {
                playSavedMix(mix)
            }
        } label: {
            HStack(spacing: 6) {
                Group {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: symbol)
                            .font(.caption.weight(.bold))
                    }
                }
                .frame(width: 14, height: 14)
                Text(verbatim: mix.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isLoaded ? Color.white : tint)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                Capsule().fill(isLoaded ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.14)))
            )
            .contentShape(Capsule())
            .animation(PMMotion.selection.animation, value: isLoaded)
        }
        .buttonStyle(.pmPressable)
        .disabled(isLoading)
        .contextMenu {
            Button {
                if isLoaded {
                    mixer.togglePlayback()
                } else {
                    playSavedMix(mix)
                }
            } label: {
                if isPlaying {
                    Label("pause", systemImage: "pause.fill")
                } else {
                    Label("play", systemImage: "play.fill")
                }
            }
            Button {
                nameDraft = mix.name
                renamingMix = mix
            } label: {
                Label("ambient_mix_rename", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                store.delete(id: mix.id)
            } label: {
                Label("ambient_mix_delete", systemImage: "trash")
            }
        }
        .accessibilityLabel(Text(verbatim: mix.name))
        .accessibilityValue(chipAccessibilityValue(isLoaded: isLoaded, isPlaying: isPlaying))
        .accessibilityAddTraits(isLoaded ? .isSelected : [])
        .accessibilityIdentifier("ambient.savedMix")
    }

    private func chipAccessibilityValue(isLoaded: Bool, isPlaying: Bool) -> Text {
        guard isLoaded else { return Text(verbatim: "") }
        return isPlaying ? Text("ambient_mixer_now_mixing") : Text("ambient_mixer_paused")
    }
}

/// 正在混的那份:存下的混音的名字(没存过时写「环境音混音器」)、在放的几段;点卡回到混音器,
/// 旁边暂停 / 接着放、停止。
private struct AmbientNowMixingCard: View {
    let mixer: AmbientSoundMixer
    let savedName: String?
    let openMixer: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let tint = ListeningSpace.ambient.tint
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let status = mixer.isPlaying
            ? String(localized: "ambient_mixer_now_mixing")
            : String(localized: "ambient_mixer_paused")
        let sounds = ListFormatter.localizedString(byJoining: mixer.channels.map(\.title))
        HStack(spacing: 4) {
            Button(action: openMixer) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.subheadline.weight(.semibold))
                        .symbolEffect(.variableColor.iterative, isActive: mixer.isPlaying && !reduceMotion)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: savedName ?? String(localized: "ambient_mixer_title"))
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(verbatim: "\(status) · \(sounds)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ambient.mixer.nowMixing")
            Button {
                mixer.togglePlayback()
            } label: {
                Image(systemName: mixer.isPlaying ? "pause.fill" : "play.fill")
                    .font(.body.weight(.semibold))
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(mixer.isPlaying ? Text("pause") : Text("play"))
            .accessibilityIdentifier("ambient.mixer.nowMixing.toggle")
            Button {
                mixer.stop()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("ambient_mixer_stop"))
            .accessibilityIdentifier("ambient.mixer.nowMixing.stop")
        }
        .foregroundStyle(tint)
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12), in: shape)
    }
}

extension View {
    /// 给存下的混音起名(存一份新的、重命名)的输入框;名字压掉空白后是空的时「存储」点不了。
    func ambientMixNamingAlert(
        title: LocalizedStringKey,
        message: LocalizedStringKey? = nil,
        isPresented: Binding<Bool>,
        name: Binding<String>,
        onSave: @escaping (String) -> Void
    ) -> some View {
        let nameIsUsable = AmbientSoundMixLibrary.normalizedName(name.wrappedValue) != nil
        return alert(title, isPresented: isPresented) {
            TextField("ambient_mix_name_placeholder", text: name)
            Button("cancel", role: .cancel) {}
            Button("save") { onSave(name.wrappedValue) }
                .disabled(!nameIsUsable)
        } message: {
            if let message {
                Text(message)
            }
        }
    }
}

/// 放一份存下的混音:按 id 回曲库取歌(曲库里已经没了的段就不在了),交给混音器换上;
/// 有几段或全部放不了时在底部说一句。换上并出声后,和点声音卡开播一样带上环境音页的快捷定时。
@MainActor
enum AmbientSavedMixPlayback {
    private static let toastKey = "ambient.savedMix"

    static func play(
        _ mix: AmbientSoundMix,
        mixer: AmbientSoundMixer,
        library: MusicLibrary,
        player: AudioPlayerService,
        timerMinutes: Int?
    ) {
        Task {
            let songs = await Self.catalogSongs(for: mix, library: library)
            switch await mixer.play(mix, songs: songs) {
            case .played(let skippedCount):
                if mixer.isPlaying, let timerMinutes, timerMinutes > 0 {
                    player.scheduleSleep(minutes: timerMinutes)
                }
                if skippedCount > 0 {
                    PMToastPresenter.shared.show(PMToastItem(
                        key: Self.toastKey,
                        message: String(format: String(localized: "ambient_mix_some_skipped_format"), mix.name),
                        systemImage: "exclamationmark.circle"
                    ))
                }
            case .noneAvailable:
                PMToastPresenter.shared.show(PMToastItem(
                    key: Self.toastKey,
                    message: String(format: String(localized: "ambient_mix_none_available_format"), mix.name),
                    systemImage: "exclamationmark.triangle.fill",
                    tone: .error
                ))
            case .cancelled:
                break
            }
        }
    }

    /// 存下的几段按 id 回曲库取(只取启用着的源;曲库里没了的不在结果里)。目录还读不了时一段也取不到。
    private static func catalogSongs(for mix: AmbientSoundMix, library: MusicLibrary) async -> [Song] {
        guard let host = library.catalogHost, host.revisions.isReadable else { return [] }
        do {
            return try await host.reader.songs(ids: mix.tracks.map(\.songID), visibility: .visible)
        } catch {
            plog("Ambient mixer could not read the sounds of a saved mix: \(error)")
            return []
        }
    }
}
#endif
