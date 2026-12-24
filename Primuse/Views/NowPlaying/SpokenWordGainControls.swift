import PrimuseKit
import SwiftUI

extension SpokenWordGainPolicy {
    /// 档位的写法:「关闭」「+6 dB」。
    static func title(forGainDB gainDB: Int) -> String {
        gainDB <= 0
            ? String(localized: "spoken_word_gain_off")
            : String(format: String(localized: "spoken_word_gain_level_format"), gainDB)
    }
}

/// 有声内容音效面板里的「音量增益」。本机的效果链此刻放不出增益时(投放到别的设备、这一集由系统播放器播)
/// 照样显示:看得出不可用,点了说明原因;投放时给一键改回本机播放。
struct SpokenWordGainSection: View {
    let gainDB: Int
    let availability: SpokenWordGainPolicy.Availability
    let apply: (Int) -> Void

    @Environment(AudioPlayerService.self) private var player
    @State private var explainsUnavailable = false

    private var isAvailable: Bool { availability == .available }

    private var unavailableNote: String? {
        switch availability {
        case .available: nil
        case .casting: String(localized: "spoken_word_gain_unavailable_casting_short")
        case .systemPlayback: String(localized: "spoken_word_gain_unavailable_system_short")
        }
    }

    private var unavailableMessage: String {
        switch availability {
        case .casting: String(localized: "spoken_word_gain_unavailable_casting")
        case .available, .systemPlayback: String(localized: "spoken_word_gain_unavailable_system")
        }
    }

    var body: some View {
        let levelBinding = Binding<Int>(snapshot: gainDB, set: { apply($0) })
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label("spoken_word_gain", systemImage: "speaker.wave.3")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if let unavailableNote {
                    Text(verbatim: unavailableNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Picker(selection: levelBinding) {
                ForEach(SpokenWordGainPolicy.levels, id: \.self) { level in
                    Text(verbatim: SpokenWordGainPolicy.title(forGainDB: level)).tag(level)
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .opacity(isAvailable ? 1 : 0.4)
            .allowsHitTesting(isAvailable)

            Text("spoken_word_gain_desc")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            if !isAvailable {
                Button {
                    explainsUnavailable = true
                } label: {
                    Color.clear.contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("spoken_word_gain"))
                .accessibilityValue(Text(verbatim: unavailableNote ?? ""))
            }
        }
        .alert("spoken_word_gain_unavailable_title", isPresented: $explainsUnavailable) {
            if availability == .casting {
                Button("spoken_word_gain_play_here") {
                    Task { await player.stopCasting() }
                }
            }
            Button("ok", role: .cancel) {}
        } message: {
            Text(verbatim: unavailableMessage)
        }
    }
}

/// 设置里语音增强下面那一行(全局的档位;节目、书单独的档位在有声内容音效面板里调)。
struct SpokenWordGainSettingsRow: View {
    @Environment(PlaybackSettingsStore.self) private var playbackSettings

    var body: some View {
        @Bindable var settings = playbackSettings
        Picker(selection: $settings.spokenWordGainDB) {
            ForEach(SpokenWordGainPolicy.levels, id: \.self) { level in
                Text(verbatim: SpokenWordGainPolicy.title(forGainDB: level)).tag(level)
            }
        } label: {
            SettingsInfoLabel("spoken_word_gain") {
                Text("spoken_word_gain_desc")
            }
        }
        .settingsAnchor("playback.spokenWordGain")
    }
}

#if os(macOS)
/// Mac 设置 › 播放里语音增强下面那一行。
struct MacSpokenWordGainSettingsRow: View {
    @Environment(PlaybackSettingsStore.self) private var playbackSettings

    var body: some View {
        @Bindable var settings = playbackSettings
        MacSTRow(String(localized: "spoken_word_gain"), hint: String(localized: "spoken_word_gain_desc"), hintLineLimit: 3) {
            MacSTPicker(
                selection: $settings.spokenWordGainDB,
                options: SpokenWordGainPolicy.levels.map { ($0, SpokenWordGainPolicy.title(forGainDB: $0)) },
                width: 140
            )
        }
        .settingsAnchor("playback.spokenWordGain")
    }
}
#endif
