#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 自由排版区块编辑器内的「选中的歌单」挑选与排序组件(iOS / iPadOS / macOS 共用)。
///
/// 支持搜索、按歌单分组一键全选/取消、普通歌单与智能/AI 歌单混排、顺序调整,
/// 并保留其它设备经 iCloud 同步过来但当前设备暂不可见的歌单配置。
struct HomeFreeformPlaylistGroupPickerSections: View {
    @Binding var entries: [HomeFreeformCuratedEntry]
    @Binding var draftTitle: String
    var onSelectionCountChanged: (Int, Int) -> Void

    @Environment(MusicLibrary.self) private var library
    @AppStorage(PlaylistListOrder.storageKey) private var order = PlaylistListOrder.custom
    @State private var searchText = ""
    @State private var forgettingReferences: [String]?

    var body: some View {
        let hidden = PlaylistHiddenState.shared
        let visiblePlaylists = order.sorted(hidden.visible(library.playlistsForDisplay)) {
            library.playlistCountForDisplay($0)
        }
        let visibleSmart = hidden.visible(library.smartPlaylists)
        let resolvedChosen = HomeFreeformPlaylistGroupPolicy.resolveVisibleEntries(
            in: entries,
            playlists: visiblePlaylists,
            smartPlaylists: visibleSmart
        )
        let query = LibraryFindPolicy.query(searchText)
        let page = hidden.visibility.pageSections(
            playlists: visiblePlaylists.filter { matches(query, .playlist($0)) },
            smartPlaylists: visibleSmart.filter { matches(query, .smart($0)) },
            grouping: hidden.grouping,
            hiddenPage: false
        )
        let chosenSet = Set(HomeFreeformPlaylistGroupPolicy.references(in: entries))

        if query == nil {
            selectedSection(listed: resolvedChosen)
        }

        Section {
            searchRow
        }

        ForEach(page.groups) { group in
            groupSection(
                name: group.group.name,
                items: group.playlists.map(HomePlaylistEntry.playlist) + group.smartPlaylists.map(HomePlaylistEntry.smart),
                chosen: chosenSet
            )
        }

        if !page.playlists.isEmpty {
            Section(LocalizedStringKey(page.groups.isEmpty ? "playlists_section" : "playlist_group_ungrouped")) {
                choiceRows(page.playlists.map(HomePlaylistEntry.playlist), chosen: chosenSet)
            }
        }

        if !page.smartPlaylists.isEmpty {
            Section("smart_playlists_section") {
                choiceRows(page.smartPlaylists.map(HomePlaylistEntry.smart), chosen: chosenSet)
            }
        }

        if visiblePlaylists.isEmpty, visibleSmart.isEmpty {
            Section {
                Text("no_playlists")
                    .foregroundStyle(.secondary)
            }
        } else if query != nil,
                  page.playlists.isEmpty,
                  page.smartPlaylists.isEmpty,
                  page.groups.allSatisfy({ $0.count == 0 }) {
            Section {
                Text("no_results")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 已选歌单与排序

    private func selectedSection(listed: [HomePlaylistEntry]) -> some View {
        let shownRefs = listed.map(\.reference)
        let missingRefs = HomeFreeformPlaylistGroupPolicy.missingReferences(in: entries, from: shownRefs)

        return Section {
            if entries.isEmpty {
                Text("home_playlists_none_message")
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(listed.enumerated()), id: \.element.id) { index, item in
                selectedRow(item, index: index, total: listed.count, shownRefs: shownRefs)
            }
            .onMove { source, destination in
                mutateEntries { current in
                    HomeFreeformPlaylistGroupPolicy.moving(
                        listedReferences: shownRefs,
                        fromOffsets: source,
                        toOffset: destination,
                        in: current
                    )
                }
            }

            if !missingRefs.isEmpty {
                missingRow(missingRefs)
            }
        } header: {
            HStack {
                Text("home_spotlight_pinned_section")
                Spacer()
                if !shownRefs.isEmpty {
                    Button("home_spotlight_clear") {
                        mutateEntries { current in
                            HomeFreeformPlaylistGroupPolicy.removing(references: shownRefs, from: current)
                        }
                    }
                    .font(.caption)
                    .textCase(nil)
                    .accessibilityIdentifier("home.freeform.playlists.clear")
                }
            }
        }
        .alert(
            "home_playlists_forget_title",
            isPresented: Binding(
                get: { forgettingReferences != nil },
                set: { if !$0 { forgettingReferences = nil } }
            ),
            presenting: forgettingReferences
        ) { asked in
            Button("cancel", role: .cancel) {}
            Button("home_spotlight_remove", role: .destructive) {
                forgetMissing(asked)
            }
        } message: { _ in
            Text("home_playlists_forget_message")
        }
    }

    private func selectedRow(
        _ item: HomePlaylistEntry,
        index: Int,
        total: Int,
        shownRefs: [String]
    ) -> some View {
        HStack(spacing: 10) {
            HomePlaylistEntryArtwork(entry: item, size: 38, cornerRadius: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.displayName)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(verbatim: item.summary(in: library))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if total > 1 {
                Button {
                    mutateEntries { current in
                        HomeFreeformPlaylistGroupPolicy.movingSingle(
                            listedReferences: shownRefs,
                            reference: item.reference,
                            by: -1,
                            in: current
                        )
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(index > 0 ? .secondary : .quaternary)
                .disabled(index == 0)
                .accessibilityLabel(Text("home_edit_move_up"))

                Button {
                    mutateEntries { current in
                        HomeFreeformPlaylistGroupPolicy.movingSingle(
                            listedReferences: shownRefs,
                            reference: item.reference,
                            by: 1,
                            in: current
                        )
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(index < total - 1 ? .secondary : .quaternary)
                .disabled(index >= total - 1)
                .accessibilityLabel(Text("home_edit_move_down"))
            }

            Button(role: .destructive) {
                mutateEntries { current in
                    HomeFreeformPlaylistGroupPolicy.removing(references: [item.reference], from: current)
                }
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("home_spotlight_remove"))
        }
    }

    private func missingRow(_ missing: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: String(format: String(localized: "home_playlists_unlisted_format"), missing.count))
                Text("home_playlists_unavailable_message")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("home_spotlight_remove", role: .destructive) {
                forgettingReferences = missing
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
            .accessibilityIdentifier("home.freeform.playlists.forgetUnlisted")
        }
    }

    // MARK: - 搜索与分组候选列表

    private var searchRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("filter_playlists_placeholder", text: $searchText)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("home.freeform.playlists.search")
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("clear"))
            }
        }
        .frame(minHeight: 28)
    }

    @ViewBuilder
    private func groupSection(
        name: String,
        items: [HomePlaylistEntry],
        chosen: Set<String>
    ) -> some View {
        if !items.isEmpty {
            let refs = items.map(\.reference)
            let allChosen = refs.allSatisfy(chosen.contains)
            Section {
                choiceRows(items, chosen: chosen)
            } header: {
                HStack {
                    Label {
                        Text(verbatim: name)
                    } icon: {
                        Image(systemName: "folder")
                    }
                    Spacer()
                    Button(LocalizedStringKey(allChosen ? "radio_manage_deselect_all" : "batch_select_all")) {
                        let wasEmpty = entries.isEmpty
                        mutateEntries { current in
                            if allChosen {
                                return HomeFreeformPlaylistGroupPolicy.removing(references: refs, from: current)
                            }
                            return HomeFreeformPlaylistGroupPolicy.adding(items, to: current)
                        }
                        if !allChosen, wasEmpty, draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            draftTitle = name
                        }
                    }
                    .font(.caption)
                }
                .textCase(nil)
            }
        }
    }

    private func choiceRows(_ items: [HomePlaylistEntry], chosen: Set<String>) -> some View {
        ForEach(items) { item in
            let isChosen = chosen.contains(item.reference)
            Button {
                mutateEntries { current in
                    HomeFreeformPlaylistGroupPolicy.toggling(item, in: current)
                }
            } label: {
                HStack(spacing: 12) {
                    HomePlaylistEntryArtwork(entry: item, size: 40, cornerRadius: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.displayName)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(verbatim: item.summary(in: library))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isChosen ? .isSelected : [])
            .accessibilityIdentifier("home.freeform.playlists.choice.\(item.id)")
        }
    }

    // MARK: - Helpers

    private func matches(_ query: LibraryFindPolicy.Query?, _ entry: HomePlaylistEntry) -> Bool {
        guard let query else { return true }
        return LibraryFindPolicy.matches(query, fields: [entry.displayName])
    }

    private func forgetMissing(_ asked: [String]) {
        let hidden = PlaylistHiddenState.shared
        let listed = HomeFreeformPlaylistGroupPolicy.resolveVisibleEntries(
            in: entries,
            playlists: hidden.visible(library.playlistsForDisplay),
            smartPlaylists: hidden.visible(library.smartPlaylists)
        )
        mutateEntries { current in
            HomeFreeformPlaylistGroupPolicy.forgetting(
                asked: asked,
                listedReferences: listed.map(\.reference),
                in: current
            )
        }
    }

    private func mutateEntries(_ transform: ([HomeFreeformCuratedEntry]) -> [HomeFreeformCuratedEntry]) {
        let previousCount = HomeFreeformPlaylistGroupPolicy.references(in: entries).count
        let updated = transform(entries)
        entries = updated
        let newCount = HomeFreeformPlaylistGroupPolicy.references(in: updated).count
        if newCount != previousCount {
            onSelectionCountChanged(previousCount, newCount)
        }
    }
}

/// 自由排版编辑器「组合磁贴」页的混合条目管理区块(流派、推荐、普通歌单、智能歌单混排)。
struct HomeFreeformCuratedGroupSectionView: View {
    @Binding var curatedEntries: [HomeFreeformCuratedEntry]
    let suggestions: [HomeFreeformLibrarySuggestion]
    let commonPresets: [HomeFreeformPreset]
    let genres: [LibraryGenre]
    var onEntriesChanged: ([HomeFreeformCuratedEntry]) -> Void

    @Environment(MusicLibrary.self) private var library

    var body: some View {
        let hidden = PlaylistHiddenState.shared
        let visiblePlaylists = hidden.visible(library.playlistsForDisplay)
        let visibleSmart = hidden.visible(library.smartPlaylists)

        Section(HomeFreeformText.string("home_freeform_default_curated_title")) {
            ForEach(curatedEntries) { entry in
                HStack {
                    Image(systemName: entry.symbolName ?? entry.kind.icon)
                        .foregroundStyle(Color(freeformHex: entry.tintHex) ?? .accentColor)
                    Text(entry.title)
                    Spacer()
                    Button(role: .destructive) {
                        curatedEntries.removeAll { $0.id == entry.id }
                        onEntriesChanged(curatedEntries)
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }
            }

            Menu {
                Section(HomeFreeformText.string("home_freeform_tab_suggestions")) {
                    ForEach(suggestions.filter { $0.kind != .genre }) { suggestion in
                        Button(suggestion.title) {
                            curatedEntries.append(suggestion.curatedEntry())
                            onEntriesChanged(curatedEntries)
                        }
                    }
                    ForEach(commonPresets) { preset in
                        Button {
                            curatedEntries.append(HomeFreeformCuratedEntry(
                                kind: .presetRule,
                                targetID: preset.rawValue,
                                title: HomeFreeformText.presetTitle(preset),
                                tintHex: preset.tintHex,
                                symbolName: preset.icon,
                                ruleGroup: preset.ruleGroup
                            ))
                            onEntriesChanged(curatedEntries)
                        } label: {
                            Label(HomeFreeformText.presetTitle(preset), systemImage: preset.icon)
                        }
                    }
                }
                if !genres.isEmpty {
                    Section(String(localized: "tab_genres")) {
                        ForEach(genres.prefix(20)) { genre in
                            Button(genre.name) {
                                curatedEntries.append(HomeFreeformCuratedEntry(
                                    kind: .genre, targetID: genre.id, title: genre.name, symbolName: "guitars"
                                ))
                                onEntriesChanged(curatedEntries)
                            }
                        }
                    }
                }
                if !visiblePlaylists.isEmpty {
                    Section(String(localized: "tab_playlists")) {
                        ForEach(visiblePlaylists.prefix(30)) { pl in
                            Button(pl.name) {
                                curatedEntries.append(HomeFreeformPlaylistGroupPolicy.curatedEntry(for: .playlist(pl)))
                                onEntriesChanged(curatedEntries)
                            }
                        }
                    }
                }
                if !visibleSmart.isEmpty {
                    Section(HomeFreeformText.string("home_freeform_entry_kind_smartPlaylist")) {
                        ForEach(visibleSmart.prefix(30)) { smart in
                            Button(smart.name) {
                                curatedEntries.append(HomeFreeformPlaylistGroupPolicy.curatedEntry(for: .smart(smart)))
                                onEntriesChanged(curatedEntries)
                            }
                        }
                    }
                }
            } label: {
                Label(HomeFreeformText.string("home_freeform_add_curated_entry"), systemImage: "plus.circle")
            }
        }
    }
}

/// 自由排版编辑器「动态与组件」页的数据源列表,在「全部歌单」旁提供「选中的歌单」直达入口。
struct HomeFreeformFeedsAndWidgetsSectionView: View {
    let selectedSource: HomeFreeformBlockSource
    var onSelectFeed: (HomeFreeformDynamicFeedKind) -> Void
    var onChoosePlaylists: () -> Void
    var onSelectWidget: (HomeFreeformClassicWidgetKind) -> Void

    var body: some View {
        Section(HomeFreeformText.string("home_freeform_feeds_header")) {
            ForEach(HomeFreeformDynamicFeedKind.allCases) { feed in
                let selected: Bool = {
                    if case .dynamicFeed(let f) = selectedSource { return f == feed }
                    return false
                }()
                Button {
                    onSelectFeed(feed)
                } label: {
                    HStack {
                        Label(HomeFreeformText.string(feed.titleKey), systemImage: feed.icon)
                            .foregroundStyle(.primary)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                }
                if feed == .allPlaylists {
                    Button(action: onChoosePlaylists) {
                        HStack {
                            Label(String(localized: "home_playlists_scope_chosen"), systemImage: "checklist")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .accessibilityIdentifier("home.freeform.editorSheet.choosePlaylists")
                }
            }
        }

        Section(HomeFreeformText.string("home_freeform_widgets_header")) {
            ForEach(HomeFreeformClassicWidgetKind.allCases) { widget in
                let selected: Bool = {
                    if case .classicWidget(let w) = selectedSource { return w == widget }
                    return false
                }()
                Button {
                    onSelectWidget(widget)
                } label: {
                    HStack {
                        Label(HomeFreeformText.string(widget.titleKey), systemImage: widget.icon)
                            .foregroundStyle(.primary)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                }
            }
        }
    }
}
#endif
