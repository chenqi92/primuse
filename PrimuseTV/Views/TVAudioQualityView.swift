#if os(tvOS)
import AVFoundation
import Combine
import SwiftUI
import PrimuseKit

struct TVAudioQualityBadge: View {
    let tier: TVPlaybackAudioInfo.Tier
    @Environment(\.colorScheme) private var colorScheme

    private var symbol: String {
        switch tier {
        case .cd: "opticaldisc"
        case .highResolution, .lossless: "waveform"
        case .dsd: "waveform.circle"
        case .standard: "waveform.path"
        case .appleMusic: "music.note"
        case .unknown: "info.circle"
        }
    }

    private var colors: [Color] {
        switch tier {
        case .highResolution:
            [Color(red: 1, green: 0.91, blue: 0.61), Color(red: 0.92, green: 0.68, blue: 0.26)]
        case .cd:
            [Color(red: 0.94, green: 0.97, blue: 1), Color(red: 0.74, green: 0.82, blue: 0.91)]
        case .dsd:
            [Color(red: 0.92, green: 0.87, blue: 1), Color(red: 0.75, green: 0.69, blue: 1)]
        default:
            [.primary.opacity(0.12), .primary.opacity(0.07)]
        }
    }

    var body: some View {
        let solid = tier == .highResolution || tier == .cd || tier == .dsd
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .accessibilityHidden(true)
            Text(verbatim: tier.title)
                .tvFont(size: 21, weight: tier == .highResolution ? .heavy : .semibold, relativeTo: .caption)
                .tracking(tier == .highResolution ? 0.85 : 0)
                .lineLimit(1)
        }
        .foregroundStyle(solid ? Color.black.opacity(0.88) : Color.primary.opacity(0.9))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
        .overlay { shape.strokeBorder(solid && colorScheme == .dark ? .white.opacity(0.3) : .primary.opacity(0.2)) }
        .accessibilityIdentifier("tv.player.quality.\(String(describing: tier))")
    }
}

struct TVAudioQualityButton: View {
    @Environment(TVStore.self) private var store
    @AppStorage(TVPlaybackAudioInfo.showsFullSpecsKey) private var showsFullSpecs = false
    @AppStorage(PlayerAppearancePreferences.showsReplayGainBadgeKey)
    private var showsReplayGain = PlayerAppearancePreferences.showsReplayGainBadgeByDefault
    @AppStorage(PlayerAppearancePreferences.showsAlbumInSubtitleKey)
    private var showsAlbum = PlayerAppearancePreferences.showsAlbumInSubtitleByDefault
    var compact = false
    var onInteraction: () -> Void
    var action: () -> Void

    var body: some View {
        let np = store.nowPlaying
        let song = store.library.song(id: np.songID)
        let info = TVPlaybackAudioInfo(playing: np, song: song)
        let album = !compact && (showsAlbum || store.currentItemIsSpokenWord) ? np.albumDisplayTitle : ""
        TVFocusButton(radius: 14, scale: 1.025, lift: 0, action: {
            onInteraction()
            action()
        }, onFocusChanged: { if $0 { onInteraction() } }) { focused in
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 12) {
                    TVAudioQualityBadge(tier: info.tier).fixedSize()
                    if !compact, showsReplayGain, store.replayGainPlaybackInfo.showsBadge {
                        ReplayGainBadge(info: store.replayGainPlaybackInfo, song: song, tint: TVColor.textMuted)
                            .fixedSize()
                    }
                    if !album.isEmpty {
                        Text(verbatim: album)
                            .tvFont(.caption)
                            .foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
                    }
                }
                if showsFullSpecs { TVAudioSpecsLine(info: info) }
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(focused ? TVColor.surfaceStrong : .clear, in: .rect(cornerRadius: 14))
        }
        .padding(.leading, compact ? 0 : -9)
        .accessibilityIdentifier("nowPlaying.audioInfo")
        .accessibilityHint(Text("now_playing_audio_info_hint"))
    }
}

private struct TVAudioSpecsLine: View {
    let info: TVPlaybackAudioInfo
    @State private var rate = AVAudioSession.sharedInstance().sampleRate

    var body: some View {
        let specs = info.specs(outputRate: rate)
        if !specs.isEmpty {
            Text(verbatim: specs)
                .monospacedDigit().tvFont(size: 25, weight: .medium, relativeTo: .caption)
                .foregroundStyle(TVColor.textMuted)
                .lineLimit(1).minimumScaleFactor(0.76)
                .accessibilityIdentifier("tv.player.audioSpecs")
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                    .receive(on: DispatchQueue.main)) { _ in rate = AVAudioSession.sharedInstance().sampleRate }
                .onChange(of: info) { _, _ in rate = AVAudioSession.sharedInstance().sampleRate }
        }
    }
}

struct TVAudioDetailsView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TVTuningView.pinKey) private var pinTuning = false
    @State private var showsTuning = false
    @State private var output = Output.current
    @FocusState private var focusedAction: String?

    private struct Output {
        let port: String
        let rate: String?

        static var current: Self {
            let session = AVAudioSession.sharedInstance()
            let hz = session.sampleRate
            let rate = hz.isFinite && hz > 0 ? Int(exactly: hz.rounded()) : nil
            return Self(port: session.currentRoute.outputs.first?.portName ?? "",
                        rate: OutputSampleRateTextPolicy.text(sourceSampleRate: rate, outputSampleRate: nil))
        }
    }

    var body: some View {
        let np = store.nowPlaying
        let song = store.library.song(id: np.songID)
        let info = TVPlaybackAudioInfo(playing: np, song: song)
        let gain = store.replayGainPlaybackInfo
        ZStack {
            TVAmbientBackdrop(tint: np.tint, tint2: np.tint2, strength: 0.75)
            VStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 24) {
                    TVAudioQualityBadge(tier: info.tier).fixedSize()
                    Text(verbatim: np.title).tvFont(.sectionTitle).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                Divider()
                HStack(alignment: .top, spacing: 44) {
                    VStack(alignment: .leading, spacing: 20) {
                        row("format_label", info.format)
                        row("bit_depth_label", info.depthDetail)
                        row("sample_rate_label", info.sampleRateText)
                        row("songs_column_bitrate", info.bitRate.map { "\($0) kbps" })
                        row("file_size_label", info.fileSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) })
                        row("audio_output", [store.engine.audioVividLayout ?? "", output.port, output.rate ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                    .frame(maxWidth: .infinity)
                    if gain.showsDetails {
                        Divider().frame(height: 300)
                        ReplayGainInfoView(info: gain, song: song)
                            .frame(width: 540, alignment: .leading)
                    }
                }
                HStack(spacing: 24) {
                    Spacer()
                    if pinTuning, store.engine.supportsDSP, !store.currentItemIsSpokenWord {
                        TVPillButton(title: PMString("ext.tv.tune.title"), systemImage: "slider.horizontal.2.square") {
                            showsTuning = true
                        }
                        .accessibilityIdentifier("tv.audioDetails.tuning")
                    }
                    TVPillButton(title: String(localized: "close"), systemImage: "xmark", style: .solid,
                                 focusBinding: $focusedAction, focusID: "close") { dismiss() }
                        .accessibilityIdentifier("tv.audioDetails.close")
                }
                .padding(.top, 12)
            }
            .foregroundStyle(TVColor.text)
            .frame(width: gain.showsDetails ? 1430 : 840)
            .padding(48)
            .modifier(TVSpeakerGlass(radius: 42))
        }
        .task {
            await Task.yield()
            focusedAction = "close"
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in output = .current }
        .onChange(of: np.songID) { _, _ in output = .current }
        .onExitCommand { dismiss() }
        .tvFullScreenCover(isPresented: $showsTuning) { TVTuningView(sound: .shared) }
    }

    @ViewBuilder private func row(_ title: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 28) {
                Text(title).tvFont(.body).foregroundStyle(TVColor.textMuted)
                Spacer(minLength: 0)
                Text(verbatim: value)
                    .tvFont(.body, weight: .medium).monospacedDigit()
                    .multilineTextAlignment(.trailing)
            }
            .lineLimit(2).minimumScaleFactor(0.8)
            .accessibilityElement(children: .combine)
        }
    }
}
#endif
