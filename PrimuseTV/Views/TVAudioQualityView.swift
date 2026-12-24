#if os(tvOS)
import AVFoundation
import Combine
import SwiftUI
import PrimuseKit

struct TVAudioQualityBadge: View {
    let tier: TVPlaybackAudioInfo.Tier
    /// 写成文字、图标还是两样都有。播放页按设置里选的来;详情那张卡始终两样都有,在那里认得出图标是什么意思。
    var content = AudioQualityBadgeContent.televisionDefault
    @Environment(\.colorScheme) private var colorScheme

    var symbol: String {
        switch tier {
        case .cd: "opticaldisc"
        // 旁边没有文字时换成和手机一样的圆底波形,不只靠金色和无损分开。
        case .highResolution where !content.showsWords:
            NowPlayingAudioTagBadgePolicy.symbolName(for: .hiRes, isTranscoded: false)
        case .highResolution, .lossless: "waveform"
        case .dsd: "waveform.circle"
        case .dts: "speaker.wave.3"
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
            if content.showsSymbol {
                Image(systemName: symbol)
                    .font(.system(size: 19, weight: .semibold))
                    .accessibilityHidden(true)
            }
            if content.showsWords {
                Text(verbatim: tier.title)
                    .tvFont(size: 21, weight: tier == .highResolution ? .heavy : .semibold, relativeTo: .caption)
                    .tracking(tier == .highResolution ? 0.85 : 0)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(solid ? Color.black.opacity(0.88) : Color.primary.opacity(0.9))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
        .overlay { shape.strokeBorder(solid && colorScheme == .dark ? .white.opacity(0.3) : .primary.opacity(0.2)) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: tier.title))
        .accessibilityIdentifier("tv.player.quality.\(String(describing: tier))")
    }
}

/// 设置 › 播放器 ›「音质标签」:播放页那枚标签写成文字、图标加文字,还是只画图标。只存在这台电视上。
struct TVQualityBadgeSettingsRow: View {
    @AppStorage(AudioQualityBadgeContent.televisionStorageKey)
    private var storedContent = AudioQualityBadgeContent.televisionDefault.rawValue

    var body: some View {
        let selected = AudioQualityBadgeContent.resolved(rawValue: storedContent, fallback: .televisionDefault)
        let title = String(localized: "audio_quality_badge_title")
        TVSettingsSegmentedRow(
            icon: "waveform",
            title: title,
            options: AudioQualityBadgeContent.allCases.map { content in
                TVSettingsSegmentOption(
                    id: content.rawValue,
                    title: String(localized: String.LocalizationValue(content.titleKey)),
                    isSelected: content == selected,
                    action: { storedContent = content.rawValue }
                )
            },
            contextEntry: TVSettingsContextEntry(
                icon: "waveform",
                title: title,
                value: String(localized: String.LocalizationValue(selected.titleKey)),
                note: .app("audio_quality_badge_tv_help")
            )
        )
    }
}

struct TVAudioQualityButton: View {
    @Environment(TVStore.self) private var store
    @AppStorage(TVPlaybackAudioInfo.showsFullSpecsKey) private var showsFullSpecs = false
    @AppStorage(AudioQualityBadgeContent.televisionStorageKey)
    private var badgeContent = AudioQualityBadgeContent.televisionDefault.rawValue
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
        let info = TVPlaybackAudioInfo(playing: np, song: song, decoded: store.engine.decodedAudioInfo)
        let album = !compact && (showsAlbum || store.currentItemIsSpokenWord) ? store.nowPlayingAlbumTitle : ""
        TVFocusButton(radius: 14, scale: 1.025, lift: 0, action: {
            onInteraction()
            action()
        }, onFocusChanged: { if $0 { onInteraction() } }) { focused in
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 12) {
                    TVAudioQualityBadge(
                        tier: info.tier, content: .resolved(rawValue: badgeContent, fallback: .televisionDefault)
                    ).fixedSize()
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
    @State private var inspection: TrackInspectionRequest?
    @State private var output = Output.current
    @State private var nativeChannels: String?
    @State private var routeRevision = 0
    @FocusState private var focusedAction: String?

    private struct Output {
        let port: String
        let rate: String?
        let channels: String?

        static var current: Self {
            let session = AVAudioSession.sharedInstance()
            let hz = session.sampleRate
            let rate = hz.isFinite && hz > 0 ? Int(exactly: hz.rounded()) : nil
            let port = session.currentRoute.outputs.first
            return Self(port: port?.portName ?? "",
                        rate: OutputSampleRateTextPolicy.text(sourceSampleRate: rate, outputSampleRate: nil),
                        channels: TVAudioChannels.output(session, labels: port?.channels?.map(\.channelLabel) ?? []))
        }
    }

    private struct ReadKey: Equatable {
        let songID: String
        let status: TVAudioEngine.Status
        let route: Int
    }

    var body: some View {
        let np = store.nowPlaying
        let song = store.playableSong(id: np.songID)
        let decoded = store.engine.decodedAudioInfo
        let info = TVPlaybackAudioInfo(playing: np, song: song, decoded: decoded)
        let gain = store.replayGainPlaybackInfo
        ZStack {
            TVModalDimScrim(tint: np.tint, tint2: np.tint2)
            GeometryReader { geometry in
                let availableWidth = max(640, geometry.size.width - 192)
                let cardWidth = gain.showsDetails ? min(1240, availableWidth) : min(900, availableWidth)
                VStack(alignment: .leading, spacing: 26) {
                    HStack(spacing: 24) {
                        TVAudioQualityBadge(tier: info.tier).fixedSize()
                        Text(verbatim: store.nowPlayingItemText.title).tvFont(.sectionTitle).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    Divider()
                    HStack(alignment: .top, spacing: gain.showsDetails ? 32 : 0) {
                        VStack(alignment: .leading, spacing: 16) {
                            row("format_label", info.format)
                            row("tv_audio_source_channels", decoded?.audioVividLayout ?? decoded?.channels ?? nativeChannels)
                            row("bit_depth_label", info.depthDetail)
                            row("sample_rate_label", info.sampleRateText)
                            row("songs_column_bitrate", info.bitRate.map { "\($0) kbps" })
                            row("file_size_label", info.fileSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) })
                            row("audio_output", [output.port, output.rate ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            if !store.engine.isExternallyDriven {
                                row("tv_audio_output_channels", output.channels)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        if gain.showsDetails {
                            Divider().frame(height: 280)
                            ReplayGainInfoView(info: gain, song: song)
                                .frame(width: min(440, max(320, cardWidth * 0.36)), alignment: .leading)
                        }
                    }
                    HStack(spacing: 24) {
                        Spacer()
                        if let song, store.currentSongID == song.id, !store.isLiveRadio, !store.currentItemIsSpokenWord,
                           !store.isMusicVideoPlaybackActive, !store.isMedleyActive, TrackInspectionRequest.supports(song) {
                            TVPillButton(title: String(localized: "inspection_title"), systemImage: "waveform.badge.magnifyingglass") {
                                inspection = TrackInspectionRequest(song: song)
                            }
                            .accessibilityIdentifier("nowPlaying.inspectTrack")
                        }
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
                .padding(gain.showsDetails ? 40 : 44)
                .frame(width: cardWidth)
                .modifier(TVSpeakerGlass(radius: 42))
                .tvModalCardEntrance()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .padding(.horizontal, 96)
        }
        .task {
            await Task.yield()
            focusedAction = "close"
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in routeRevision &+= 1 }
        .task(id: ReadKey(songID: np.songID, status: store.engine.status, route: routeRevision)) {
            output = .current
            // HDMI 重新协商可能晚于路由通知及引擎的声道申请。
            for delay in [600, 1600, 2600] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                output = .current
            }
        }
        .task(id: ReadKey(songID: np.songID, status: store.engine.status, route: 0)) {
            nativeChannels = nil
            guard decoded == nil, !store.engine.isExternallyDriven,
                  let item = store.engine.displayPlayer.currentItem, item.status == .readyToPlay,
                  let track = item.tracks.first(where: { $0.isEnabled && $0.assetTrack?.mediaType == .audio })?.assetTrack,
                  let description = try? await track.load(.formatDescriptions).first,
                  !Task.isCancelled, item === store.engine.displayPlayer.currentItem else { return }
            nativeChannels = TVAudioChannels.text(format: AVAudioFormat(cmAudioFormatDescription: description))
        }
        .onExitCommand { dismiss() }
        .tvFullScreenCover(item: $inspection) { item in
            TrackInspectionScreen(request: item) { inspection = nil }
        }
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
