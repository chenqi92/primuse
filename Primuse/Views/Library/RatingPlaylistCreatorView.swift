import PrimuseKit
import SwiftUI

/// 按评分新建歌单:勾几个分数,再定以后打了这些分数的歌要不要自己进来。
/// 自动更新的存成规则歌单,之后能在「编辑规则」里改;不自动的是普通歌单,只收眼下这些歌。
struct RatingPlaylistCreatorView: View {
    let onCreate: (CreatedPlaylist) -> Void

    @Environment(MusicLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    @AppStorage(LibraryReviewPreferences.enabledKey) private var reviewsEnabled = false
    @State private var name = ""
    @State private var selection = SmartPlaylistRatingPolicy.defaultSelection
    @State private var updatesAutomatically = true
    /// 照眼下勾的分数去数歌的那一份,不存进曲库。勾选变了才换:规则的 id 每建一次都不同,放在 `body` 里现建会一直重数。
    @State private var draft: SmartPlaylist?
    /// 数好的首数;还没数好或曲库读不了时为 nil。
    @State private var matchedCount: Int?
    @State private var isCreating = false
    @State private var showsReadFailure = false

    private static let draftID = "rating-playlist-draft"

    var body: some View {
        platformBody
            .onChange(of: selection, initial: true) { _, selection in
                matchedCount = nil
                draft = SmartPlaylistRatingPolicy.smartPlaylist(id: Self.draftID, name: "", selection: selection)
            }
            .task(id: draft.map { SmartPlaylistEngine.matchToken(for: $0, in: library, history: .shared) }) {
                guard let draft else { return }
                let ids = await SmartPlaylistEngine.matchedSongIDsReportingFailure(draft, in: library, history: .shared)
                guard !Task.isCancelled else { return }
                matchedCount = ids?.count
            }
            .alert("rating_playlist_read_failed", isPresented: $showsReadFailure) {
                Button("ok", role: .cancel) {}
            }
    }

    private var defaultName: String {
        guard !selection.isEmpty else { return String(localized: "playlist_name") }
        return String(
            format: String(localized: "rating_playlist_default_name_format"),
            SmartPlaylistRatingPolicy.label(for: selection)
        )
    }

    /// 一首都没有时不建普通歌单:建出来是空的,以后也不会有歌进来。
    private var canCreate: Bool {
        !selection.isEmpty && !isCreating && (updatesAutomatically || matchedCount != 0)
    }

    private var countText: String {
        if selection.isEmpty { return String(localized: "rating_playlist_pick_hint") }
        guard let matchedCount else { return " " }
        return matchedCount == 0 ? String(localized: "rating_playlist_no_songs") : LibraryCountText.songs(matchedCount)
    }

    private var updateNote: LocalizedStringKey {
        updatesAutomatically ? "rating_playlist_auto_on_footer" : "rating_playlist_auto_off_footer"
    }

    private func create() {
        guard canCreate else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? defaultName : trimmed
        if updatesAutomatically {
            guard let smart = SmartPlaylistRatingPolicy.smartPlaylist(name: finalName, selection: selection) else { return }
            library.saveSmartPlaylist(smart)
            finish(.smart(smart))
            return
        }
        guard let draft else { return }
        isCreating = true
        Task {
            defer { isCreating = false }
            guard let ids = await SmartPlaylistEngine.matchedSongIDsReportingFailure(draft, in: library, history: .shared) else {
                showsReadFailure = true
                return
            }
            finish(.playlist(library.createPlaylist(name: finalName, songIDs: ids)))
        }
    }

    private func finish(_ created: CreatedPlaylist) {
        onCreate(created)
        dismiss()
    }

    #if os(iOS)
    private var platformBody: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("playlist_name", text: $name, prompt: Text(verbatim: defaultName))
                        .accessibilityIdentifier("ratingPlaylist.name")
                }
                Section {
                    RatingScorePicker(selection: $selection, height: 44)
                } header: {
                    Text("smart_field_rating")
                } footer: {
                    Text(verbatim: countText)
                }
                Section {
                    Toggle("rating_playlist_auto", isOn: $updatesAutomatically)
                        .accessibilityIdentifier("ratingPlaylist.auto")
                } footer: {
                    Text(updateNote)
                }
                if !reviewsEnabled {
                    Section {
                        Button("rating_playlist_enable_ratings") { reviewsEnabled = true }
                    } footer: {
                        Text("rating_playlist_ratings_off")
                    }
                }
            }
            .floatingInputPanelClearance()
            .navigationTitle("new_rating_playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("create", action: create).disabled(!canCreate)
                }
            }
        }
    }
    #elseif os(macOS)
    @FocusState private var isNameFocused: Bool

    private var platformBody: some View {
        VStack(spacing: 0) {
            MacSheetHeader(Text("new_rating_playlist"), systemImage: "star") {
                MacSheetCloseButton(handlesEscape: false) { dismiss() }
                    .accessibilityIdentifier("ratingPlaylist.close")
            }
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    MacSheetFieldLabel("smart_playlist_name")
                    TextField("", text: $name, prompt: Text(verbatim: defaultName).foregroundStyle(PMColor.textFaint))
                        .focused($isNameFocused)
                        .macSheetField(isFocused: isNameFocused)
                        .accessibilityIdentifier("ratingPlaylist.name")
                }
                VStack(alignment: .leading, spacing: 5) {
                    MacSheetFieldLabel("smart_field_rating")
                    RatingScorePicker(selection: $selection, height: 30)
                    note(Text(verbatim: countText))
                }
                VStack(alignment: .leading, spacing: 5) {
                    Toggle("rating_playlist_auto", isOn: $updatesAutomatically)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12.5))
                        .accessibilityIdentifier("ratingPlaylist.auto")
                    note(Text(updateNote))
                }
                if !reviewsEnabled {
                    VStack(alignment: .leading, spacing: 6) {
                        note(Text("rating_playlist_ratings_off"))
                        Button("rating_playlist_enable_ratings") { reviewsEnabled = true }
                            .buttonStyle(.macSheet)
                    }
                }
            }
            .padding(MacSheetMetrics.horizontalPadding)
            MacSheetFooter {
                Button("cancel") { dismiss() }
                    .buttonStyle(.macSheet)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ratingPlaylist.cancel")
                Button("create", action: create)
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreate)
                    .accessibilityIdentifier("ratingPlaylist.create")
            }
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .background(PMColor.bg)
        .tint(PMColor.brand)
    }

    private func note(_ text: Text) -> some View {
        text
            .font(.system(size: 11.5))
            .foregroundStyle(PMColor.textMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
    #endif
}

/// 一排五个分数,各自勾选。
private struct RatingScorePicker: View {
    @Binding var selection: Set<Int>
    let height: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            ForEach(SmartPlaylistRatingPolicy.stars, id: \.self) { score in
                let isSelected = selection.contains(score)
                Button {
                    if isSelected { selection.remove(score) } else { selection.insert(score) }
                } label: {
                    HStack(spacing: 3) {
                        Text(verbatim: "\(score)").monospacedDigit()
                        Image(systemName: "star.fill").imageScale(.small)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                    .frame(maxWidth: .infinity, minHeight: height)
                    .background(
                        isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary.opacity(0.14)),
                        in: .rect(cornerRadius: height * 0.24, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(String(format: String(localized: "library_review_star_format"), score)))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("ratingPlaylist.score.\(score)")
            }
        }
    }
}
