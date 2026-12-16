#if os(tvOS)
import SwiftUI
import PrimuseKit

private typealias Texts = TVDiscoveryText

struct TVHomeSourcePicker: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let dimensions: TVHomeDimensions?
    let add: (HomeFreeformBlock) -> Void
    @State private var section = Section.genres

    private enum Section: CaseIterable {
        case genres, decades, playlists, languages, moods, feeds

        var title: String {
            switch self {
            case .genres: String(localized: "tab_genres")
            case .decades: Texts.string(HomeFreeformTagField.decade.titleKey)
            case .playlists: String(localized: "tab_playlists")
            case .languages: Texts.string(HomeFreeformTagField.language.titleKey)
            case .moods: Texts.string(HomeFreeformTagField.mood.titleKey)
            case .feeds: Texts.string("home_freeform_feeds_header")
            }
        }
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                Text(Texts.string("home_freeform_add_block")).tvFont(.pageTitle)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 20) {
                        ForEach(Section.allCases, id: \.self) { tab in
                            TVPillButton(title: tab.title, systemImage: tab == section ? "checkmark.circle.fill" : "circle",
                                         isSelected: tab == section) { section = tab }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
                .focusSection()
                ScrollView {
                    switch section {
                    case .genres:
                        grid(dimensions?.genres ?? [], title: { $0.name }, count: { $0.songCount }) {
                            TVHomeLayout.genre($0).makeBlock(style: .horizontalList)
                        }
                    case .decades: tags(dimensions?.tags.decades ?? [], field: .decade)
                    case .languages: tags(dimensions?.tags.languages ?? [], field: .language)
                    case .moods: tags(dimensions?.tags.moods ?? [], field: .mood)
                    case .playlists:
                        grid(store.playlists, title: { $0.name }, count: { $0.count }) { playlist in
                            let source: HomeFreeformBlockSource = playlist.kind == .smart
                                ? .smartPlaylist(smartPlaylistID: playlist.id, smartPlaylistName: playlist.name, granularity: .songs)
                                : .playlist(playlistID: playlist.id, playlistName: playlist.name)
                            return TVHomeLayout.block(title: playlist.name, icon: "music.note.list", source: source)
                        }
                    case .feeds:
                        grid(TVHomeLayout.feeds, title: { Texts.string($0.titleKey) }, count: { _ in nil }) {
                            TVHomeLayout.block(title: Texts.string($0.titleKey), icon: $0.icon, source: .dynamicFeed($0))
                        }
                    }
                }
                .id(section)
                .focusSection()
            }
            .foregroundStyle(TVColor.text)
            .padding(.horizontal, 76).padding(.vertical, 44)
        }
        .onExitCommand { dismiss() }
    }

    private func tags(_ values: [LibraryFreeformTagBucket], field: HomeFreeformTagField) -> some View {
        let title: (LibraryFreeformTagBucket) -> String = { field == .decade ? $0.value + "s" : $0.value }
        return grid(values, title: title, count: { $0.songCount }) {
            TVHomeLayout.block(title: title($0), icon: field.icon,
                               source: .tagValue(field: field, value: $0.value, granularity: .songs))
        }
    }

    @ViewBuilder
    private func grid<Item: Identifiable>(_ items: [Item], title: @escaping (Item) -> String,
                                         count: @escaping (Item) -> Int?,
                                         make: @escaping (Item) -> HomeFreeformBlock) -> some View {
        if items.isEmpty {
            TVEmptyState(icon: "music.note", title: Texts.string("home_freeform_slice_empty"))
                .frame(minHeight: 340)
        } else {
            TVPagedGrid(items, columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: 3),
                        spacing: 24) { _, item, focusChanged in
                TVFocusButton(radius: 18, scale: 1.03, lift: 0, action: { add(make(item)) },
                              onFocusChanged: focusChanged) { focused in
                    HStack {
                        Text(verbatim: title(item)).tvFont(.cardTitle).lineLimit(1)
                        Spacer()
                        if let total = count(item) {
                            Text(PMString("ext.tv.songsCount", total)).tvFont(.caption).foregroundStyle(TVColor.textMuted)
                        }
                        Image(systemName: "plus").padding(.leading, 8)
                    }
                    .padding(26)
                    .background(focused ? TVColor.surfaceStrong : TVColor.card)
                }
            }
            .padding(20)
        }
    }
}

struct TVHomeBlockEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var block: HomeFreeformBlock
    let save: (HomeFreeformBlock?) -> Void
    @State private var deleting = false

    var body: some View {
        let style = block.displayStyle
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack {
                        Text(Texts.string("home_freeform_edit_block")).tvFont(.pageTitle)
                        Spacer()
                        TVPillButton(title: String(localized: "save"), systemImage: "checkmark", style: .solid) {
                            block.title = String(block.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                            save(block)
                        }
                        .disabled(block.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        TVPillButton(title: String(localized: "delete"), systemImage: "trash") { deleting = true }
                    }
                    TVTextFieldBox { TextField(Texts.string("home_freeform_section_title_tint"), text: $block.title) }
                    VStack(spacing: 16) {
                        if let level = TVHomeLayout.granularity(block.source) {
                            option("home_freeform_granularity_label", Texts.string(level.titleKey)) {
                                ForEach(HomeFreeformContentGranularity.allCases) { choice in
                                    Button(Texts.string(choice.titleKey)) {
                                        if level != choice { TVHomeLayout.setGranularity(choice, on: &block) }
                                    }
                                }
                            }
                        }
                        option("home_freeform_section_style", Texts.string(style.titleKey)) {
                            ForEach(HomeFreeformPolicy.supportedStyles(for: block.source)) { choice in
                                Button(Texts.string(choice.titleKey)) {
                                    if style != choice { TVHomeLayout.setStyle(choice, on: &block) }
                                }
                            }
                        }
                        if TVHomeLayout.granularity(block.source) != .summaryCard {
                            number(String(localized: "home_count_label"), value: $block.itemLimit, range: limits)
                            if let rows = HomeFreeformPolicy.rowsRange(for: style) {
                                number(Texts.string("home_freeform_rows_label"), value: $block.rowCount, range: rows)
                            }
                            if let columns = HomeFreeformPolicy.columnsRange(for: style) {
                                number(Texts.string("home_freeform_columns_label"), value: $block.columnCount, range: columns)
                            }
                        }
                        if HomeFreeformPolicy.supportsCoverSize(style) {
                            option("home_freeform_section_options", coverTitle(block.coverSize)) {
                                ForEach(HomeCoverSize.allCases) { choice in
                                    Button(coverTitle(choice)) { block.coverSize = choice }
                                }
                            }
                        }
                        if HomeFreeformPolicy.supportsSortOrder(block.source) {
                            option("home_freeform_sort_label", Texts.string(block.sortOrder.titleKey)) {
                                ForEach(TVHomeLayout.sortOrders) { choice in
                                    Button(Texts.string(choice.titleKey)) { block.sortOrder = choice }
                                }
                            }
                        }
                        option("home_freeform_tap_label", Texts.string(block.tapBehavior.titleKey)) {
                            ForEach(HomeFreeformTapBehavior.allCases) { choice in
                                Button(Texts.string(choice.titleKey)) { block.tapBehavior = choice }
                            }
                        }
                        option("home_wide_span_label", Texts.string(block.wideSpan.titleKey)) {
                            ForEach(HomeWideSpan.allCases) { choice in
                                Button(Texts.string(choice.titleKey)) { block.wideSpan = choice }
                            }
                        }
                        TVPillButton(title: Texts.string("home_freeform_show_header"),
                                     systemImage: block.showsHeader ? "checkmark.circle.fill" : "circle",
                                     isSelected: block.showsHeader) { block.showsHeader.toggle() }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 26).padding(.vertical, 18)
                    .tvPanel(radius: 20)
                }
                .frame(width: 1100).padding(.vertical, 50)
            }
            .foregroundStyle(TVColor.text)
        }
        .onExitCommand { dismiss() }
        .alert(String(localized: "delete"), isPresented: $deleting) {
            Button(String(localized: "delete"), role: .destructive) { save(nil) }
            Button(String(localized: "cancel"), role: .cancel) {}
        } message: { Text(verbatim: block.title) }
    }

    private var limits: ClosedRange<Int> {
        let range = HomeFreeformPolicy.itemLimitRange(for: block.displayStyle)
        if block.source == .dynamicFeed(.recentlyPlayed) || block.source == .dynamicFeed(.recentlyAddedAlbums) {
            return range.lowerBound...min(12, range.upperBound)
        }
        return range
    }

    private func coverTitle(_ size: HomeCoverSize) -> String {
        Texts.string(size == .large ? "home_freeform_cover_large" : "home_freeform_cover_small")
    }

    private func option<Choices: View>(_ key: String, _ value: String,
                                       @ViewBuilder choices: @escaping () -> Choices) -> some View {
        HStack {
            Text(Texts.string(key)).tvFont(.cardTitle)
            Spacer()
            TVHomeMenu(title: value, icon: "slider.horizontal.3", content: choices)
        }
    }

    private func number(_ label: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        HStack {
            Text(verbatim: label).tvFont(.cardTitle)
            Spacer()
            TVHomeMenu(title: "\(value.wrappedValue)", icon: "number") {
                ForEach(Array(range), id: \.self) { count in
                    Button("\(count)") { value.wrappedValue = count }
                }
            }
        }
    }
}
#endif
