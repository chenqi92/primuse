#if os(macOS)
import AppKit
#endif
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

/// Shared spoken-word speed, pause-shortening, voice-enhancement and volume-boost sheet for podcasts and audiobooks.
struct SpokenWordAudioEffectsSheet: View {
    enum Scope: String, CaseIterable, Identifiable {
        case item
        case global

        var id: String { rawValue }
    }

    var targetBookID: String? = nil
    var isPodcastContext: Bool? = nil
    var introOutroSong: Song? = nil
    var onClose: (() -> Void)? = nil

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

    private var displayedGainDB: Int {
        _ = SpokenWordAudioEffectsPreferences.shared.revision
        let global = player.playbackSettings.spokenWordGainDB
        if effectiveScope == .item, let scopeID = activeScopeID {
            return SpokenWordAudioEffectsPreferences.shared.override(forScopeID: scopeID)?.gainDB ?? global
        }
        return global
    }

    /// 改的是别的节目或书(不在放)时不看眼下怎么放;否则看本机的效果链此刻放不放得出增益。
    private var gainAvailability: SpokenWordGainPolicy.Availability {
        if targetBookID != nil, !isEditingCurrentPlayingItem { return .available }
        return player.spokenWordGainAvailability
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

    #if os(macOS)
    static func macPopoverMaxHeight(visibleScreenHeight: CGFloat) -> CGFloat {
        min(540, max(320, visibleScreenHeight - 120))
    }

    private var macBoundedMaxHeight: CGFloat {
        let screenHeight = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.height ?? 820
        return Self.macPopoverMaxHeight(visibleScreenHeight: screenHeight)
    }
    #endif

    private func closeSheet() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    var body: some View {
        #if os(macOS)
        PlayerMoreMenuBoundedScroll(maxHeight: macBoundedMaxHeight) {
            sheetContent
        }
        .frame(width: 340)
        .focusEffectDisabled()
        #else
        ScrollView {
            sheetContent
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: displayedRate)
        #endif
        #endif
    }

    private var sheetContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            headerRow
            if activeScopeID != nil { scopeRow }
            speedSection
            if supportsLocalDSP {
                smartSpeedSection
                voiceBoostSection
            }
            SpokenWordGainSection(gainDB: displayedGainDB, availability: gainAvailability, apply: applyGain)
            if let song = introOutroSong ?? (isEditingCurrentPlayingItem && player.currentItemIsAudiobook ? player.currentSong : nil),
               let scopeID = activeScopeID {
                introOutroSection(bookID: scopeID, song: song)
            }
        }
        .padding(20)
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
            Button("done") { closeSheet() }
                .font(.subheadline.weight(.semibold))
            #elseif os(macOS)
            MacSheetCloseButton(action: closeSheet)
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
            snapshot: Double(SpokenWordPlaybackRatePolicy.nearestSliderIndex(for: rate)),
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
            snapshot: displayedSmartSpeedLevel,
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
            snapshot: displayedVoiceBoost,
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

    private func applyGain(_ gainDB: Int) {
        if effectiveScope == .item, let scopeID = activeScopeID {
            let stored = SpokenWordGainPolicy.storedOverride(
                for: gainDB,
                global: player.playbackSettings.spokenWordGainDB
            )
            SpokenWordAudioEffectsPreferences.shared.setGainDB(stored, forScopeID: scopeID)
        } else {
            player.playbackSettings.spokenWordGainDB = gainDB
        }
    }

    private func resetCustomOverrides(forScopeID scopeID: String) {
        player.setSpokenWordRate(nil, forBookID: scopeID)
        SpokenWordAudioEffectsPreferences.shared.clear(forScopeID: scopeID)
    }
}

struct SpokenWordListeningAidSettingsRows: View {
    @Environment(PlaybackSettingsStore.self) private var playbackSettings

    var body: some View {
        @Bindable var settings = playbackSettings
        Toggle(isOn: $settings.spokenWordSmartSpeedEnabled) {
            SettingsInfoLabel("spoken_word_smart_speed") {
                Text("spoken_word_smart_speed_desc")
            }
        }
        .settingsAnchor("playback.spokenWordSmartSpeed")
        if settings.spokenWordSmartSpeedEnabled {
            Picker("smart_speed_level_title", selection: $settings.spokenWordSmartSpeedLevel) {
                ForEach(SmartSpeedLevel.enabledLevels) { level in
                    Text(level.localizedTitle).tag(level)
                }
            }
            SpokenWordSmartSpeedSavedRow()
        }
        Toggle(isOn: $settings.spokenWordVoiceBoostEnabled) {
            SettingsInfoLabel("spoken_word_voice_boost") {
                Text("spoken_word_voice_boost_desc")
            }
        }
        .settingsAnchor("playback.spokenWordVoiceBoost")
        SpokenWordGainSettingsRow()
    }
}

private struct SpokenWordSmartSpeedSavedRow: View {
    var body: some View {
        LabeledContent("spoken_word_smart_speed_saved") {
            Text(verbatim: SpokenWordSmartSpeedSavings.shared.formattedTotal)
                .monospacedDigit()
        }
    }
}
