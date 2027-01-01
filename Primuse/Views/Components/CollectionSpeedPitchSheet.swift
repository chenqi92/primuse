import PrimuseKit
import SwiftUI

/// 歌单、专辑「⋯」菜单里的「速度与音调」(#743)点开的那一张。
struct CollectionSpeedPitchTarget: Identifiable, Equatable {
    let collection: SpeedPitchCollection
    let name: String

    var id: String { collection.key }

    static func playlist(_ playlist: Playlist) -> Self { Self(collection: .playlist(playlist.id), name: playlist.name) }
    static func playlist(_ playlist: SmartPlaylist) -> Self { Self(collection: .playlist(playlist.id), name: playlist.name) }

    /// 有声书、Apple Music 的专辑变不了速,不给这一项。
    @MainActor
    static func album(_ album: Album, songs: [Song]) -> Self? {
        guard songs.contains(where: { SongSpeedPitchAvailability.supports($0) }) else { return nil }
        return Self(collection: .album(album.id), name: album.displayTitle)
    }

    /// 设过的值,「1.25× · 原调」;没设过为 nil。
    @MainActor
    var summary: String? {
        SongSpeedPitchStore.shared.value(for: collection).map(SongSpeedPitchText.summary)
    }
}

extension SongSpeedPitchText {
    static let collectionSymbol = "speedometer"

    /// 「歌单」「专辑」:速度旁边的短注、设置里列表的第二行。
    static func kindName(_ collection: SpeedPitchCollection) -> String {
        switch collection.kind {
        case .playlist: String(localized: "Playlist")
        case .album: String(localized: "Album")
        }
    }

    /// 打开的页面里开关下面的小字。
    static func sheetNote(_ collection: SpeedPitchCollection) -> String {
        switch collection.kind {
        case .playlist: String(localized: "collection_speed_pitch_playlist_note")
        case .album: String(localized: "collection_speed_pitch_album_note")
        }
    }

    /// 播放页上:现在用的是歌单、专辑的那一份,在这里调改的也是它。
    static func inUseNote(_ collection: SpeedPitchCollection) -> String {
        switch collection.kind {
        case .playlist: String(localized: "collection_speed_pitch_playlist_in_use")
        case .album: String(localized: "collection_speed_pitch_album_in_use")
        }
    }
}

extension View {
    func collectionSpeedPitchSheet(_ target: Binding<CollectionSpeedPitchTarget?>) -> some View {
        sheet(item: target) { CollectionSpeedPitchSheet(target: $0) }
    }
}

/// 歌单、专辑菜单里的那一项;设过的第二行写着现在是多少。
struct CollectionSpeedPitchMenuButton: View {
    let target: CollectionSpeedPitchTarget
    @Binding var presented: CollectionSpeedPitchTarget?

    var body: some View {
        Button { presented = target } label: {
            Label {
                Text("player_carousel_card_speed_pitch")
                if let summary = target.summary { Text(verbatim: summary) }
            } icon: {
                Image(systemName: SongSpeedPitchText.collectionSymbol)
            }
        }
        .accessibilityIdentifier("collection.speedPitch")
    }
}

#if os(macOS)
extension MacHeaderMoreMenu.Item {
    @MainActor
    static func speedPitch(
        _ target: CollectionSpeedPitchTarget, presenting: Binding<CollectionSpeedPitchTarget?>
    ) -> Self {
        Self(
            icon: SongSpeedPitchText.collectionSymbol, title: String(localized: "player_carousel_card_speed_pitch"),
            trailing: target.summary
        ) { presenting.wrappedValue = target }
    }
}
#endif

/// 给一张歌单、专辑设自己的速度与升降调。改了马上记下;正从它那里放着的歌也马上跟着变。
struct CollectionSpeedPitchSheet: View {
    let target: CollectionSpeedPitchTarget

    @Environment(\.dismiss) private var dismiss
    @Environment(AudioPlayerService.self) private var player
    /// 关掉时的值:在这一页里再打开就接着用。
    @State private var switchedOff: MusicSpeedPitch?

    private var store: SongSpeedPitchStore { player.songSpeedPitchStore }

    var body: some View {
        #if os(macOS)
        form
            .macFormSheet(
                title: Text("player_carousel_card_speed_pitch"), subtitle: Text(verbatim: target.name),
                systemImage: SongSpeedPitchText.collectionSymbol, onClose: { dismiss() }
            ) {
                Button(String(localized: "done")) { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
            .frame(width: 460, height: 440)
        #else
        NavigationStack {
            form
                .navigationTitle(Text("player_carousel_card_speed_pitch"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("done") { dismiss() } }
                }
        }
        .presentationDetents([.medium, .large])
        #endif
    }

    private var form: some View {
        let value = store.value(for: target.collection)
        return Form {
            Section {
                Toggle("collection_speed_pitch_own", isOn: Binding(snapshot: value != nil) { setOwn($0) })
                    .accessibilityIdentifier("collection.speedPitch.own")
            } header: {
                #if os(iOS)
                Text(verbatim: target.name)
                #endif
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: SongSpeedPitchText.sheetNote(target.collection))
                    if player.playbackSettings.outputMode == .highFidelity {
                        Text("song_speed_pitch_unavailable_high_fidelity")
                    }
                }
            }
            if let value {
                MusicSpeedPitchEditorSection(value: value) { store.set($0, for: target.collection, name: target.name) }
            }
        }
    }

    /// 打开时从通用的那一档起步,听起来先不变。
    private func setOwn(_ isOn: Bool) {
        if isOn {
            let value = switchedOff ?? player.playbackSettings.musicSpeedPitch
            pmWithAnimation(.control) { store.set(value, for: target.collection, name: target.name) }
        } else {
            switchedOff = store.value(for: target.collection)
            pmWithAnimation(.control) { store.set(nil, for: target.collection, name: target.name) }
        }
    }
}

/// 一份速度与升降调的控件:控制方式、速度、升降调,或者变速变调联动的那一根滑杆。
struct MusicSpeedPitchEditorSection: View {
    let value: MusicSpeedPitch
    let onChange: @MainActor @Sendable (MusicSpeedPitch) -> Void

    var body: some View {
        Section {
            Picker("speed_pitch_mode", selection: binding(\.mode) { $0.setMode($1) }) {
                ForEach(PlaybackSpeedPitchMode.allCases) { mode in
                    Text(verbatim: VarispeedText.modeTitle(mode)).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            switch value.mode {
            case .independent: independentControls
            case .varispeed: varispeedControls
            }

            if !isAtNormal {
                Button("playback_rate_reset") { change { $0.resetActiveMode() } }
            }
        }
    }

    @ViewBuilder
    private var independentControls: some View {
        reading("playback_rate", String(format: "%.2fx", Double(value.independentRate)))
        Slider(value: binding(\.independentRate) { $0.setRate($1) }, in: VarispeedPolicy.rateRange, step: 0.05) {
            Text("playback_rate")
        } minimumValueLabel: {
            Text(verbatim: "0.5x").font(.caption2)
        } maximumValueLabel: {
            Text(verbatim: "2.0x").font(.caption2)
        }
        let pitch = PlaybackPitchText.valueLabel(value.pitchSemitones)
        Stepper(value: binding(\.pitchSemitones) { $0.setPitchSemitones($1) }, in: PlaybackPitchPolicy.range) {
            reading("karaoke_key", pitch)
        }
        .accessibilityValue(Text(verbatim: pitch))
    }

    @ViewBuilder
    private var varispeedControls: some View {
        let rate = value.varispeedRate
        reading(
            "varispeed_percent",
            "\(VarispeedPolicy.signedPercentLabel(forRate: rate)) · \(VarispeedText.semitoneDisplay(forRate: rate))"
        )
        Slider(
            value: Binding(snapshot: VarispeedPolicy.percentChange(forRate: rate)) { percent in
                change { $0.setVarispeedRate(VarispeedPolicy.rate(forPercentChange: percent)) }
            },
            in: VarispeedPolicy.percentChangeRange, step: 0.5
        ) {
            Text("varispeed_percent")
        } minimumValueLabel: {
            Text(verbatim: "-50%").font(.caption2)
        } maximumValueLabel: {
            Text(verbatim: "+100%").font(.caption2)
        }
    }

    private var isAtNormal: Bool {
        value.rate == VarispeedPolicy.defaultRate && (value.mode == .varispeed || value.pitchSemitones == 0)
    }

    private func reading(_ title: LocalizedStringKey, _ shown: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(verbatim: shown)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func binding<Value: Sendable>(
        _ path: KeyPath<MusicSpeedPitch, Value>,
        _ write: @escaping @MainActor @Sendable (inout MusicSpeedPitch, Value) -> Void
    ) -> Binding<Value> {
        Binding(snapshot: value[keyPath: path]) { new in change { write(&$0, new) } }
    }

    private func change(_ edit: (inout MusicSpeedPitch) -> Void) {
        var changed = value
        edit(&changed)
        onChange(changed)
    }
}
