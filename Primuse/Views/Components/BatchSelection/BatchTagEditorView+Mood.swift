import PrimuseKit
import SwiftUI

struct BatchMoodEditRow: View {
    @Binding var isOn: Bool
    @Binding var edit: MoodTagEdit
    @Binding var text: String
    /// 没打开时显示的现状：几种不同的值、唯一的值或者空。
    let summary: String
    let selectionTags: () -> [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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
    let existing: () -> [String]

    @Environment(MusicLibrary.self) private var library
    @State private var tags: [String] = []

    var body: some View {
        let selected = Set(GenreTagValues.names(in: text).map { LibraryGenreIndexBuilder.normalizedID(for: $0) })
        VStack(alignment: .leading, spacing: 0) {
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
        case .albumArtist: 7
        case .album: 2
        case .genre: 3
        case .year: 4
        case .trackNumber: 5
        case .discNumber: 6
        case .mood: 8
        }
    }
}
