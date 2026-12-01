import PrimuseKit
import SwiftUI

extension SmartSpeedLevel {
    var localizedTitle: String {
        switch self {
        case .off: return String(localized: "smart_speed_level_off")
        case .mild: return String(localized: "smart_speed_level_mild")
        case .standard: return String(localized: "smart_speed_level_standard")
        case .strong: return String(localized: "smart_speed_level_strong")
        }
    }
}

/// 统一的有声内容音频效果面板（参考 Overcast 的智能倍速调节模式）。
/// 播客与有声书、iOS 与 macOS、播放页与书籍/节目详情页共用同一套视图：
/// - 作用域切换：当前节目/书籍 vs 全局默认，支持一键恢复默认；
/// - 0.5×–3.0× 非线性智能刻度滑块（0.8×–1.5× 为 0.05× 精细步进）、微调 −/+ 键、常用倍速预设与实时剩余时长估算；
/// - 多档智能速度（关闭 / 轻柔 / 标准 / 强力）+ 实时等效倍速与累计已节省时间；
/// - 语音增强开关；有声书同时保留片头/片尾跳过入口。
struct SpokenWordAudioEffectsSheet: View {
    enum Scope: String, CaseIterable, Identifiable {
        case item
        case global

        var id: String { rawValue }
    }

    /// 指定某本书或节目时直接编辑该条目；为 nil 时跟随当前正在播放的条目。
    var targetBookID: String? = nil
    var isPodcastContext: Bool? = nil
    var introOutroSong: Song? = nil

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var scope: Scope = .item

    private static let quickPresets: [Float] = [1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    private var activeScopeID: String? {
        targetBookID ?? player.currentBookID
    }

    private var effectiveScope: Scope {
        activeScopeID == nil ? .global : scope
    }

    private var isPodcast: Bool {
        if let isPodcastContext { return isPodcastContext }
        return player.currentListeningSpace == .podcast
    }

    private var isEditingCurrentPlayingItem: Bool {
        guard let scopeID = activeScopeID, let currentID = player.currentBookID else { return false }
        return scopeID == currentID
    }

    private var supportsLocalDSP: Bool {
        if targetBookID != nil, !isEditingCurrentPlayingItem { return true }
        return !player.isSystemMediaPlaybackActive
    }

    private var displayedRate: Float {
        _ = SpokenWordStore.shared.revision
        if effectiveScope == .item, let scopeID = activeScopeID {
            return player.spokenWordRate(forBookID: scopeID)
        }
        return SpokenWordPlaybackRatePolicy.clamped(player.playbackSettings.spokenWordPlaybackRate)
    }

    private var displayedSmartSpeedLevel: SmartSpeedLevel {
        _ = SpokenWordAudioEffectsPreferences.shared.revision
        let global = player.globalSmartSpeedLevel
        if effectiveScope == .item, let scopeID = activeScopeID {
            return SpokenWordAudioEffectsPreferences.shared.override(forScopeID: scopeID)?.smartSpeedLevel ?? global
        }
        return global
    }

    private var displayedVoiceBoost: Bool {
        _ = SpokenWordAudioEffectsPreferences.shared.revision
        let global = player.playbackSettings.spokenWordVoiceBoostEnabled
        if effectiveScope == .item, let scopeID = activeScopeID {
            return SpokenWordAudioEffectsPreferences.shared.override(forScopeID: scopeID)?.voiceBoostEnabled ?? global
        }
        return global
    }

    private var hasCustomOverrideForItem: Bool {
        _ = SpokenWordStore.shared.revision
        _ = SpokenWordAudioEffectsPreferences.shared.revision
        guard let scopeID = activeScopeID else { return false }
        return SpokenWordStore.shared.playbackRate(forBookID: scopeID) != nil
            || SpokenWordAudioEffectsPreferences.shared.hasOverride(forScopeID: scopeID)
    }

    private var liveAdjustedRemainingText: String? {
        guard isEditingCurrentPlayingItem,
              let contentRemaining = player.spokenWordPartRemaining else { return nil }
        let isWholeEpisode = player.currentListeningSpace == .podcast && player.spokenWordChapters.isEmpty
        switch SpokenWordNowPlayingPolicy.remainingTimeDisplay(forContent: contentRemaining, rate: displayedRate) {
        case .underAMinute:
            let key: String.LocalizationValue = isWholeEpisode
                ? "podcast_remaining_under_minute" : "spoken_word_part_remaining_under_minute"
            return String(localized: key)
        case .roundedMinutes(let rounded):
            let key: String.LocalizationValue = isWholeEpisode
                ? "podcast_remaining_format" : "spoken_word_part_remaining_format"
            return String(format: String(localized: key), SpokenWordPlayerText.approximateDuration(rounded))
        }
    }

    private var liveEffectiveRate: Float? {
        guard isEditingCurrentPlayingItem, effectiveScope == .item || !hasCustomOverrideForItem else { return nil }
        return player.currentSmartSpeedEffectiveRate
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerRow
                if activeScopeID != nil { scopeRow }
                speedSection
                if supportsLocalDSP {
                    smartSpeedSection
                    voiceBoostSection
                }
                if let song = introOutroSong ?? (isEditingCurrentPlayingItem && player.currentItemIsAudiobook ? player.currentSong : nil),
                   let scopeID = activeScopeID {
                    introOutroSection(bookID: scopeID, song: song)
                }
            }
            .padding(20)
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: displayedRate)
        #endif
    }

    private var headerRow: some View {
        HStack {
            Text("spoken_word_speed_short")
                .font(.headline)
            Spacer()
            if effectiveScope == .item, hasCustomOverrideForItem, let scopeID = activeScopeID {
                Button("audio_effects_reset_custom") {
                    resetCustomOverrides(forScopeID: scopeID)
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            }
            #if os(iOS)
            Button("done") { dismiss() }
                .font(.subheadline.weight(.semibold))
            #endif
        }
    }

    private var scopeRow: some View {
        Picker(selection: $scope) {
            Text(isPodcast ? "audio_effects_scope_this_show" : "audio_effects_scope_this_book")
                .tag(Scope.item)
            Text("audio_effects_scope_all")
                .tag(Scope.global)
        } label: {
            EmptyView()
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private var speedSection: some View {
        let rate = displayedRate
        let slower = SpokenWordPlaybackRatePolicy.adjacentSliderStop(to: rate, faster: false)
        let faster = SpokenWordPlaybackRatePolicy.adjacentSliderStop(to: rate, faster: true)
        let maxIndex = Double(max(0, SpokenWordPlaybackRatePolicy.sliderStops.count - 1))
        let sliderBinding = Binding<Double>(
            get: { Double(SpokenWordPlaybackRatePolicy.nearestSliderIndex(for: rate)) },
            set: { applyRate(SpokenWordPlaybackRatePolicy.rate(forSliderIndex: Int($0.rounded()))) }
        )

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: SpokenWordPlaybackRatePolicy.label(for: rate))
                    .font(.system(.title, design: .rounded).weight(.bold).monospacedDigit())
                    .contentTransition(.numericText(value: Double(rate)))
                    .animation(.snappy(duration: 0.18), value: rate)

                if let effective = liveEffectiveRate {
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.caption2)
                        Text(verbatim: String(
                            format: String(localized: "audio_effects_effective_rate_format"),
                            SpokenWordPlaybackRatePolicy.label(for: effective)
                        ))
                        .font(.caption.weight(.semibold).monospacedDigit())
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 4)

                if let remaining = liveAdjustedRemainingText {
                    Text(verbatim: remaining)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 10) {
                Button {
                    if let slower { applyRate(slower) }
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(slower == nil ? Color.secondary.opacity(0.35) : Color.primary)
                }
                .buttonStyle(.plain)
                .disabled(slower == nil)
                .accessibilityLabel(Text("transcript_reader_speed_slower"))

                Slider(value: sliderBinding, in: 0...maxIndex, step: 1)
                    .accessibilityLabel(Text("spoken_word_speed_short"))
                    .accessibilityValue(Text(verbatim: SpokenWordPlaybackRatePolicy.label(for: rate)))

                Button {
                    if let faster { applyRate(faster) }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(faster == nil ? Color.secondary.opacity(0.35) : Color.primary)
                }
                .buttonStyle(.plain)
                .disabled(faster == nil)
                .accessibilityLabel(Text("transcript_reader_speed_faster"))
            }

            HStack(spacing: 6) {
                ForEach(Self.quickPresets, id: \.self) { preset in
                    let isSelected = abs(rate - preset) < 0.005
                    Button {
                        applyRate(preset)
                    } label: {
                        Text(verbatim: SpokenWordPlaybackRatePolicy.label(for: preset))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .background(
                                isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var smartSpeedSection: some View {
        let levelBinding = Binding<SmartSpeedLevel>(
            get: { displayedSmartSpeedLevel },
            set: { applySmartSpeedLevel($0) }
        )
        let savedSeconds = SpokenWordSmartSpeedSavings.shared.totalSeconds

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("spoken_word_smart_speed", systemImage: "hare")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if savedSeconds >= 1 {
                    Text(verbatim: "\(String(localized: "spoken_word_smart_speed_saved")) \(SpokenWordSmartSpeedSavings.shared.formattedTotal)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Picker(selection: levelBinding) {
                ForEach(SmartSpeedLevel.allCases) { level in
                    Text(level.localizedTitle).tag(level)
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text("spoken_word_smart_speed_desc")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var voiceBoostSection: some View {
        let boostBinding = Binding<Bool>(
            get: { displayedVoiceBoost },
            set: { applyVoiceBoost($0) }
        )
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: boostBinding) {
                Label("spoken_word_voice_boost", systemImage: "waveform")
                    .font(.subheadline.weight(.semibold))
            }
            Text("spoken_word_voice_boost_desc")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func introOutroSection(bookID: String, song: Song) -> some View {
        HStack {
            SpokenWordIntroOutroMenu(bookID: bookID, song: song)
            Spacer()
        }
        .padding(14)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Actions

    private func applyRate(_ rate: Float) {
        let clamped = SpokenWordPlaybackRatePolicy.clamped(rate)
        if effectiveScope == .item, let scopeID = activeScopeID {
            player.setSpokenWordRate(clamped, forBookID: scopeID)
        } else {
            player.playbackSettings.spokenWordPlaybackRate = clamped
        }
    }

    private func applySmartSpeedLevel(_ level: SmartSpeedLevel) {
        if effectiveScope == .item, let scopeID = activeScopeID {
            let stored = SpokenWordAudioEffectsPolicy.storedSmartSpeedOverride(
                for: level,
                global: player.globalSmartSpeedLevel
            )
            SpokenWordAudioEffectsPreferences.shared.setSmartSpeedLevel(stored, forScopeID: scopeID)
        } else {
            player.setGlobalSmartSpeedLevel(level)
        }
    }

    private func applyVoiceBoost(_ enabled: Bool) {
        if effectiveScope == .item, let scopeID = activeScopeID {
            let stored = SpokenWordAudioEffectsPolicy.storedVoiceBoostOverride(
                for: enabled,
                global: player.playbackSettings.spokenWordVoiceBoostEnabled
            )
            SpokenWordAudioEffectsPreferences.shared.setVoiceBoostEnabled(stored, forScopeID: scopeID)
        } else {
            player.playbackSettings.spokenWordVoiceBoostEnabled = enabled
        }
    }

    private func resetCustomOverrides(forScopeID scopeID: String) {
        player.setSpokenWordRate(nil, forBookID: scopeID)
        SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: scopeID)
    }
}

/// 直播电台播放页快捷人声增强键（iOS 与 macOS 共用，按电台保存覆盖并复用统一 Voice Boost DSP）。
struct RadioVoiceBoostToggleButton: View {
    enum Style {
        case capsule(primary: Color, accent: Color)
        case circle(primary: Color, onAccent: Color, accent: Color)
    }

    let style: Style
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        if player.canToggleCurrentRadioVoiceBoost {
            let active = player.currentEffectiveVoiceBoostEnabled
            Button {
                player.toggleCurrentRadioVoiceBoost()
            } label: {
                switch style {
                case let .capsule(primary, accent):
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                            .font(.caption.weight(.semibold))
                        Text("spoken_word_voice_boost")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(active ? Color.white : primary)
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(active ? AnyShapeStyle(accent) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
                case let .circle(primary, onAccent, accent):
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(active ? onAccent : primary)
                        .frame(width: 34, height: 34)
                        .background(active ? accent.opacity(0.9) : Color.clear, in: Circle())
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: active)
            #else
            .pmGlassControl(Circle())
            .help(Text("radio_voice_boost"))
            #endif
            .accessibilityLabel(Text("radio_voice_boost"))
            .accessibilityAddTraits(active ? .isSelected : [])
        }
    }
}
