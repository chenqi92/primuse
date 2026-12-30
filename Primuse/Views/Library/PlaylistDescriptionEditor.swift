import SwiftUI
import PrimuseKit

/// 歌单页「⋯」里编辑歌单简介的弹框:Mac 是表单弹框,iPhone / iPad 是带导航栏的页。
struct PlaylistDescriptionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MusicIntelligenceService.self) private var intelligence
    let entry: HomePlaylistEntry
    @State private var generation: Task<Void, Never>?
    @State private var consent: BuiltInAIConsentRequest?
    @State private var text: String
    @State private var saving = false
    @State private var errorMessage: String?

    init(playlist: Playlist) {
        self.init(entry: .playlist(playlist))
    }

    init(entry: HomePlaylistEntry) {
        self.entry = entry
        switch entry {
        case .playlist(let playlist): _text = State(initialValue: playlist.descriptionText)
        case .smart(let smart): _text = State(initialValue: smart.displayDescription)
        }
    }

    var body: some View {
        editor
            .builtInAIConsentSheet($consent)
            .onDisappear { generation?.cancel() }
    }

    private var editor: some View {
        #if os(macOS)
        // Mac 弹框: 标题行写歌单名, 输入框是弹框那一种底, 取消 / 保存在底栏。
        VStack(alignment: .leading, spacing: 8) {
            fillControl
            TextEditor(text: $text)
                .disabled(saving || generation != nil)
                .onChange(of: text) { errorMessage = nil }
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .frame(maxHeight: .infinity)
                .background(PMColor.bgElev, in: .rect(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous)
                        .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
                }
                .accessibilityLabel(Text("library_insight_editor_summary"))
            if let errorMessage {
                Text(errorMessage).foregroundStyle(PMColor.bad).font(.system(size: 11.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(MacSheetMetrics.horizontalPadding)
        .macFormSheet(
            title: Text("library_insight_editor_summary"),
            subtitle: Text(verbatim: entry.name),
            systemImage: "text.alignleft"
        ) {
            Button("cancel") { dismiss() }
                .buttonStyle(.macSheet)
                .keyboardShortcut(.cancelAction)
                .disabled(saving)
            Button("save") { save() }
                .buttonStyle(.macSheetPrimary)
                .disabled(saving || generation != nil)
        }
        .interactiveDismissDisabled(saving)
        .frame(width: 520, height: 380)
        #else
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(entry.name).font(.headline)
                fillControl
                TextEditor(text: $text)
                    .disabled(saving || generation != nil)
                    .onChange(of: text) { errorMessage = nil }
                    .frame(minHeight: 180)
                    .accessibilityLabel(Text("library_insight_editor_summary"))
                if let errorMessage { Text(errorMessage).foregroundStyle(.red).font(.callout) }
            }
            .padding()
            .navigationTitle("library_insight_editor_summary")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("save") { save() }.disabled(saving || generation != nil)
                }
            }
            .interactiveDismissDisabled(saving)
        }
        #endif
    }

    @ViewBuilder private var fillControl: some View {
        if generation != nil {
            ProgressView("library_insight_ai_filling").controlSize(.small)
        } else if intelligence.isPersonalizedRecommendationsConfigured || intelligence.needsBuiltInConsent(for: .recommendations) {
            Button {
                if intelligence.needsBuiltInConsent(for: .recommendations) {
                    consent = BuiltInAIConsentRequest { fill() }
                } else {
                    fill()
                }
            } label: {
                Label(HomeFreeformText.string("home_editorial_ai"), systemImage: "sparkles")
            }
            .disabled(saving)
        } else if intelligence.shouldExposeRemoteConfiguration {
            LibraryInsightSettingsLink(title: "ai_song_discovery_open_settings", systemImage: "sparkles")
        }
    }

    private func fill() {
        guard !saving, generation == nil else { return }
        guard intelligence.isPersonalizedRecommendationsConfigured else {
            errorMessage = String(localized: "ai_playlist_configuration_required")
            return
        }
        errorMessage = nil
        generation = Task {
            defer { generation = nil }
            let songs: [Song]?
            switch entry {
            case .playlist(let playlist):
                songs = await library.playlistSongsOffTheMain(playlist.id, order: .playlist, limit: PlaylistIntroduction.limit)
            case .smart(let smart):
                let ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: .shared)
                songs = await library.visibleSongsOffTheMain(ids: Array(ids.prefix(PlaylistIntroduction.limit)))
            }
            guard !Task.isCancelled else { return }
            guard let request = PlaylistIntroduction.request(name: entry.name, songs: songs ?? []) else {
                errorMessage = String(localized: "ai_playlist_no_suggestions")
                return
            }
            let result = await intelligence.recommendationOutcome(for: request)
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let execution):
                if let draft = PlaylistIntroduction.draft(request: request, plan: execution.plan) {
                    text = draft
                } else {
                    errorMessage = String(localized: "ai_playlist_no_suggestions")
                }
            case .failed(let reason, _, let detail):
                errorMessage = AIRecommendationFailureDetail.playlistMessage(reason: reason, detail: detail)
            case .empty: errorMessage = String(localized: "ai_playlist_no_suggestions")
            case .unavailable: errorMessage = String(localized: "ai_playlist_configuration_required")
            }
        }
    }

    private func save() {
        guard !saving, generation == nil else { return }
        if case .smart(let original) = entry {
            guard var latest = library.allSmartPlaylists.first(where: { !$0.isDeleted && $0.id == original.id }) else {
                dismiss()
                return
            }
            let description = PlaylistDescriptionPolicy.normalized(text)
            if description != original.displayDescription {
                latest.descriptionText = description
                library.saveSmartPlaylist(latest)
            }
            dismiss()
            return
        }
        guard case .playlist(let playlist) = entry else { return }
        let submitted = text
        saving = true
        errorMessage = nil
        Task {
            do {
                try await PlaylistDescriptionService.save(submitted, playlist: playlist, library: library,
                    sourcesStore: sourcesStore, sourceManager: sourceManager)
                dismiss()
            } catch {
                errorMessage = SourceErrorPresentation.userFacingDescription(error)
            }
            saving = false
        }
    }
}

@MainActor
enum PlaylistIntroduction {
    static let limit = 36

    static func request(name: String, songs: [Song]) -> AIRecommendationRequest? {
        AIRecommendationContextBuilder.request(
            scene: .automatic, intent: name, candidates: songs, maximumResults: 3, minimumResults: 1,
            candidateLimit: limit, followsTimeOfDay: false, topSongs: []
        )
    }

    /// 有些服务会一并给出推荐摘要。只返回曲目时，用歌单内匹配到的曲名排导语。
    static func draft(request: AIRecommendationRequest, plan: AIRecommendationPlan) -> String? {
        let result = plan.normalized(for: request)
        guard !result.selections.isEmpty else { return nil }
        if !result.summary.isEmpty { return result.summary }
        var titles: [String] = []
        for pick in result.selections where pick.kind == .song {
            guard let track = request.candidates.first(where: { $0.songID == pick.songID }) else { continue }
            let title = track.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !title.isEmpty, !titles.contains(title) else { continue }
            titles.append(title)
            if titles.count == 2 { return HomeFreeformText.format("home_editorial_pair", titles[0], titles[1]) }
        }
        return titles.first.map { HomeFreeformText.format("home_editorial_start", $0) }
    }
}
