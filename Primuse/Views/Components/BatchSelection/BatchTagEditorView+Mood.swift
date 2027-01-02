import PrimuseKit
import SwiftUI

struct BatchMoodEditRow: View {
    @Binding var isOn: Bool
    @Binding var edit: MoodTagEdit
    @Binding var text: String
    /// 没打开时显示的现状：几种不同的值、唯一的值或者空。
    let summary: String
    var songs: [Song] = [] // crash-pattern: allow library-array-property bounded selected songs in BatchTagEditorView
    var onAIReview: ((TagChangeReviewInput) -> Void)? = nil
    let selectionTags: () -> [String]

    @Environment(MusicIntelligenceService.self) private var envIntelligence: MusicIntelligenceService?
    @State private var settings = AISongTaggingSettingsStore.shared
    @State private var aiProgress: (done: Int, total: Int)?
    @State private var aiTask: Task<Void, Never>?
    @State private var aiStatus: String?

    private var intelligence: MusicIntelligenceService {
        envIntelligence ?? AppServices.shared.musicIntelligence
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $isOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("tag_editor_mood")
                    if !isOn {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            if isOn {
                Picker("tag_editor_mood", selection: $edit) {
                    ForEach(MoodTagEdit.allCases) { edit in
                        Text(edit.titleKey).tag(edit)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                #if os(macOS)
                SwiftUI.TextField("", text: $text, prompt: Text(LocalizedStringKey(edit.promptKey)))
                    .labelsHidden()
                    .macSheetField()
                #else
                SwiftUI.TextField(String(localized: String.LocalizationValue(edit.promptKey)), text: $text)
                    .textFieldStyle(.roundedBorder)
                #endif
                CustomTagChips(text: $text, includeLibrary: edit != .remove, existing: selectionTags)
            }
            if !songs.isEmpty, onAIReview != nil {
                batchAIGenerationBar
            }
        }
        .onDisappear {
            aiTask?.cancel()
            aiTask = nil
        }
    }

    @ViewBuilder
    private var batchAIGenerationBar: some View {
        if let aiProgress {
            HStack(spacing: 10) {
                ProgressView(value: Double(aiProgress.done), total: Double(max(1, aiProgress.total)))
                Text("\(aiProgress.done)/\(aiProgress.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("cancel", role: .cancel) {
                    aiTask?.cancel()
                    aiTask = nil
                    self.aiProgress = nil
                }
                .font(.caption)
            }
        } else {
            HStack(spacing: 10) {
                Button {
                    startBatchAIGeneration()
                } label: {
                    Label(String(localized: "ai_song_tagging_generate"), systemImage: "sparkles")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                Spacer(minLength: 0)
                Menu {
                    ForEach(SongAITagCountPreset.allCases) { preset in
                        Button {
                            settings.setCountPreset(preset)
                        } label: {
                            if settings.configuration.countPreset == preset {
                                Label(preset.localizedTitle, systemImage: "checkmark")
                            } else {
                                Text(preset.localizedTitle)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(settings.configuration.countPreset.localizedTitle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            if let aiStatus {
                Text(aiStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func startBatchAIGeneration() {
        aiStatus = nil
        switch intelligence.songTaggingReadiness(settings: settings) {
        case .ready:
            break
        case .needsRemoteConsent:
            do {
                try intelligence.grantRemoteConsent()
            } catch {
                aiStatus = String(localized: "tag_tidy_ai_consent_failed")
                return
            }
        case .noOwnService:
            aiStatus = String(localized: "ai_song_tagging_status_no_service")
            return
        case .regionUnavailable:
            aiStatus = String(localized: "ai_region_unavailable_title")
            return
        }

        let limitedSongs = Array(songs.prefix(SongAITaggingAIExchange.maximumSelectionSongs))
        let inputs = limitedSongs.map(MusicIntelligenceService.songTaggingInput)
        var effectiveConfig = settings.configuration
        if isOn, edit == .replace {
            effectiveConfig.writeMode = .replace
        }

        aiTask = Task {
            let result = await intelligence.generateSongCustomTags(
                for: inputs,
                configuration: effectiveConfig,
                settings: settings
            ) { done, total in
                aiProgress = (done, total)
            }
            guard !Task.isCancelled else {
                aiProgress = nil
                return
            }
            aiProgress = nil
            aiTask = nil

            let songByID = Dictionary(limitedSongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let proposals: [TagCleanupProposal] = result.proposals.compactMap { item in
                guard let song = songByID[item.songID], item.mergedMood != song.mood else { return nil }
                return TagCleanupProposal(
                    songID: song.id,
                    field: .mood,
                    oldValue: song.mood,
                    newValue: item.mergedMood,
                    reason: .assistant
                )
            }
            if proposals.isEmpty {
                aiStatus = String(localized: "ai_song_tagging_selection_empty")
                return
            }
            let changedIDs = Set(proposals.map(\.songID))
            let reviewSongs = limitedSongs.filter { changedIDs.contains($0.id) }
            onAIReview?(TagChangeReviewInput(
                songs: reviewSongs,
                proposals: proposals,
                coverData: nil,
                showsReasons: false
            ))
        }
    }

    static func summary(of songs: [Song]) -> String {
        let distinct = Set(songs.map { $0.mood ?? "" })
        if distinct.count > 1 {
            return String(format: String(localized: "batch_edit_mixed_values_format"), distinct.count)
        }
        let only = distinct.first ?? ""
        return only.isEmpty ? String(localized: "batch_edit_value_empty") : only
    }
}

struct CustomTagChips: View {
    @Binding var text: String
    var includeLibrary = true
    var aiSong: (() -> SongAITaggingInputSong)? = nil
    let existing: () -> [String]

    @Environment(MusicLibrary.self) private var envLibrary: MusicLibrary?
    @Environment(MusicIntelligenceService.self) private var envIntelligence: MusicIntelligenceService?
    @State private var settings = AISongTaggingSettingsStore.shared
    @State private var tags: [String] = []
    @State private var isGeneratingAI = false
    @State private var aiTask: Task<Void, Never>?
    @State private var aiStatus: String?

    private var library: MusicLibrary { envLibrary ?? AppServices.shared.musicLibrary }
    private var intelligence: MusicIntelligenceService { envIntelligence ?? AppServices.shared.musicIntelligence }

    var body: some View {
        let selected = Set(GenreTagValues.names(in: text).map { LibraryGenreIndexBuilder.normalizedID(for: $0) })
        VStack(alignment: .leading, spacing: 6) {
            if aiSong != nil {
                singleSongAIBar
            }
            if !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(tags, id: \.self) { tag in
                            let chosen = selected.contains(LibraryGenreIndexBuilder.normalizedID(for: tag))
                            Button {
                                text = MoodTagEdit.toggling(tag, in: text)
                            } label: {
                                HStack(spacing: 4) {
                                    if chosen { Image(systemName: "checkmark").accessibilityHidden(true) }
                                    Text(verbatim: tag).lineLimit(1)
                                }
                                .font(.subheadline)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(chosen ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12), in: Capsule())
                                #if os(iOS)
                                .frame(minHeight: 44)
                                #endif
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(chosen ? .isSelected : [])
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .pmStopsAtVerticalBar()
            }
        }
        .task(id: includeLibrary) {
            let local = existing()
            tags = local
            guard includeLibrary, let reader = await library.catalogReaderCaughtUp(),
                  let more = try? await reader.read({ try $0.customTagSuggestions() }),
                  !Task.isCancelled else { return }
            tags = MoodTagEdit.suggestions(in: (local + more).lazy.map { Optional($0) }, limit: 48)
        }
        .onDisappear {
            aiTask?.cancel()
            aiTask = nil
        }
    }

    @ViewBuilder
    private var singleSongAIBar: some View {
        HStack(spacing: 10) {
            if isGeneratingAI {
                ProgressView().controlSize(.small)
                Text("ai_song_tagging_generating")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("cancel", role: .cancel) {
                    aiTask?.cancel()
                    aiTask = nil
                    isGeneratingAI = false
                }
                .font(.caption)
            } else {
                Button {
                    generateSingleSongTags()
                } label: {
                    Label(String(localized: "ai_song_tagging_generate"), systemImage: "sparkles")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)

                Menu {
                    ForEach(SongAITagCountPreset.allCases) { preset in
                        Button {
                            settings.setCountPreset(preset)
                        } label: {
                            if settings.configuration.countPreset == preset {
                                Label(preset.localizedTitle, systemImage: "checkmark")
                            } else {
                                Text(preset.localizedTitle)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(settings.configuration.countPreset.localizedTitle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        if let aiStatus {
            Text(aiStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func generateSingleSongTags() {
        guard let makeSong = aiSong else { return }
        aiStatus = nil
        switch intelligence.songTaggingReadiness(settings: settings) {
        case .ready:
            break
        case .needsRemoteConsent:
            do {
                try intelligence.grantRemoteConsent()
            } catch {
                aiStatus = String(localized: "tag_tidy_ai_consent_failed")
                return
            }
        case .noOwnService:
            aiStatus = String(localized: "ai_song_tagging_status_no_service")
            return
        case .regionUnavailable:
            aiStatus = String(localized: "ai_region_unavailable_title")
            return
        }

        var snapshot = makeSong()
        snapshot.existingMood = text
        isGeneratingAI = true
        aiTask = Task {
            let execution = await intelligence.generateSongCustomTags(
                for: [snapshot],
                configuration: settings.configuration,
                settings: settings
            )
            guard !Task.isCancelled else {
                isGeneratingAI = false
                return
            }
            isGeneratingAI = false
            aiTask = nil
            guard let proposal = execution.proposals.first, !proposal.tags.isEmpty else {
                aiStatus = String(localized: "ai_song_tagging_selection_empty")
                return
            }
            text = proposal.mergedMood ?? proposal.tags.joined(separator: "; ")
            tags = MoodTagEdit.suggestions(
                in: (proposal.tags + tags).lazy.map { Optional($0) },
                limit: 56
            )
        }
    }
}

extension SongAITagCountPreset {
    var localizedTitle: String {
        switch self {
        case .threeToFive: String(localized: "ai_song_tagging_count_3_5")
        case .fiveToEight: String(localized: "ai_song_tagging_count_5_8")
        case .nineToTwelve: String(localized: "ai_song_tagging_count_9_12")
        }
    }
}

extension SongAITagWriteMode {
    var localizedTitle: String {
        switch self {
        case .append: String(localized: "ai_song_tagging_mode_append")
        case .replace: String(localized: "ai_song_tagging_mode_replace")
        }
    }
}

extension MoodTagEdit {
    var titleKey: LocalizedStringKey {
        switch self {
        case .add: "batch_edit_mood_add"
        case .remove: "batch_edit_mood_remove"
        case .replace: "batch_edit_mood_replace"
        }
    }

    var promptKey: String {
        switch self {
        case .add: "batch_edit_mood_add_prompt"
        case .remove: "batch_edit_mood_remove_prompt"
        case .replace: "batch_edit_empty_clears"
        }
    }
}

extension TagCleanupField {
    var titleKey: LocalizedStringKey {
        switch self {
        case .title: "tag_editor_title"
        case .artist: "tag_editor_artist"
        case .albumArtist: "album_metadata_album_artist"
        case .album: "tag_editor_album"
        case .genre: "tag_editor_genre"
        case .year: "tag_editor_year"
        case .trackNumber: "tag_editor_track"
        case .discNumber: "tag_editor_disc"
        case .mood: "tag_editor_mood"
        }
    }

    var sortOrder: Int {
        switch self {
        case .title: 0
        case .artist: 1
        case .albumArtist: 2
        case .album: 3
        case .genre: 4
        case .year: 5
        case .trackNumber: 6
        case .discNumber: 7
        case .mood: 8
        }
    }
}
