#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 自由首页区块的创建与编辑面板:支持选择分类模板、曲库流派/语种/情绪/年代/歌单/目录/艺人、自定义多条件规则、组合磁贴或动态组件,并任意指定 8 种展示方案。
struct HomeFreeformBlockEditorSheet: View {
    let initialBlock: HomeFreeformBlock?
    var onSave: (HomeFreeformBlock) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library

    private enum SourceTab: String, CaseIterable, Identifiable {
        case suggestions
        case categories
        case customRules
        case curated
        case feeds

        var id: String { rawValue }
        var titleKey: String { "home_freeform_tab_" + rawValue }
    }

    @State private var sourceTab: SourceTab = .suggestions
    @State private var draftTitle: String = ""
    @State private var draftSubtitle: String = ""
    @State private var draftTintHex: String? = nil
    @State private var displayStyle: HomeFreeformDisplayStyle = .compactCards
    @State private var granularity: HomeFreeformContentGranularity = .songs
    @State private var itemLimit: Int = 6
    @State private var rowCount: Int = 2
    @State private var columnCount: Int = 2
    @State private var coverSize: HomeCoverSize = .large
    @State private var sortOrder: HomeFreeformSortOrder = .recentlyAdded
    @State private var tapBehavior: HomeFreeformTapBehavior = .automatic
    @State private var showsHeader: Bool = true

    @State private var selectedSource: HomeFreeformBlockSource = .dynamicFeed(.recentlyAddedSongs)
    @State private var ruleCombinator: SmartPlaylistCombinator = .or
    @State private var customRules: [SmartPlaylistRule] = [
        SmartPlaylistRule(field: .language, op: .contains, value: "")
    ]
    @State private var curatedEntries: [HomeFreeformCuratedEntry] = []

    // 异步加载的曲库真实分类维度
    @State private var genres: [LibraryGenre] = []
    @State private var dimensions = LibraryFreeformDimensionsSnapshot()
    @State private var suggestions: [HomeFreeformLibrarySuggestion] = []
    // crash-pattern: allow library-array-property bounded top 80 artists for picker selection
    @State private var artists: [Artist] = []
    @State private var ruleMatchCount: Int? = nil

    private static let swatchHexes = [
        "D95D39", "2D7DD2", "3D8B6E", "7B61FF", "C97A3E", "E63956", "0096C7", "5B6C8F"
    ]

    private static let ruleEditableFields: [SmartPlaylistField] = [
        .language, .genre, .artistName, .albumTitle, .title, .directory, .mood, .year, .fileFormat, .isFavorite
    ]

    init(initialBlock: HomeFreeformBlock? = nil, onSave: @escaping (HomeFreeformBlock) -> Void) {
        self.initialBlock = initialBlock
        self.onSave = onSave
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            HStack {
                Button(String(localized: "cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Text(HomeFreeformText.string(initialBlock == nil ? "home_freeform_add_block" : "home_freeform_edit_block"))
                    .font(.headline)
                Spacer()
                Button(String(localized: "save")) { commitSave() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            editorForm
                .formStyle(.grouped)
        }
        .frame(minWidth: 560, minHeight: 600)
        .onAppear { hydrateInitialState() }
        .task { await loadLibraryDimensions() }
        .task(id: "\(sourceTab.rawValue)-\(customRules.hashValue)-\(ruleCombinator.rawValue)") {
            guard sourceTab == .customRules else { return }
            await refreshRuleMatchPreview()
        }
        #else
        NavigationStack {
            editorForm
                .navigationTitle(
                    HomeFreeformText.string(initialBlock == nil ? "home_freeform_add_block" : "home_freeform_edit_block")
                )
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "cancel")) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "save")) {
                            commitSave()
                        }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("home.freeform.editorSheet.save")
                    }
                }
                .onAppear { hydrateInitialState() }
                .task { await loadLibraryDimensions() }
                .task(id: "\(sourceTab.rawValue)-\(customRules.hashValue)-\(ruleCombinator.rawValue)") {
                    guard sourceTab == .customRules else { return }
                    await refreshRuleMatchPreview()
                }
        }
        #endif
    }

    private var editorForm: some View {
        Form {
            stylePickerSection
            sourceTabPickerSection
            sourceDetailSection
            layoutParametersSection
            appearanceSection
        }
    }

    // MARK: - 1. 区域卡片展示方案 (8 种图形直选)

    @ViewBuilder
    private var stylePickerSection: some View {
        let activeSource = effectiveSource
        let supported = HomeFreeformPolicy.supportedStyles(for: activeSource)
        if !supported.isEmpty {
            Section(HomeFreeformText.string("home_freeform_section_style")) {
                // crash-pattern: allow lazy-grid-in-list 最多八种样式、一次就排完,不会来回估高
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4),
                    spacing: 10
                ) {
                    ForEach(supported) { style in
                        let selected = displayStyle == style
                        Button {
                            selectStyle(style)
                        } label: {
                            VStack(spacing: 6) {
                                HomeFreeformStyleSchematic(style: style, isSelected: selected)
                                Text(HomeFreeformText.string(style.titleKey))
                                    .font(.caption2.weight(selected ? .bold : .medium))
                                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 4)
                            .background(
                                selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(
                                        selected ? Color.accentColor : Color.primary.opacity(0.08),
                                        lineWidth: selected ? 1.5 : 0.5
                                    )
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("home.freeform.editorSheet.style.\(style.rawValue)")
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - 2. 数据来源分类切换

    private var sourceTabPickerSection: some View {
        Section {
            Picker(HomeFreeformText.string("home_freeform_section_data"), selection: $sourceTab) {
                ForEach(SourceTab.allCases) { tab in
                    Text(HomeFreeformText.string(tab.titleKey)).tag(tab)
                }
            }
            #if os(iOS)
            .pickerStyle(.menu)
            #endif
            .onChange(of: sourceTab) { _, newTab in
                switch newTab {
                case .customRules:
                    syncCustomRuleSource()
                case .curated:
                    if curatedEntries.isEmpty {
                        curatedEntries = suggestions.prefix(2).map { $0.curatedEntry() }
                    }
                    selectedSource = .curatedGroup(entries: curatedEntries)
                    ensureSupportedStyle(for: selectedSource)
                default:
                    break
                }
            }
        }
    }

    @ViewBuilder
    private var sourceDetailSection: some View {
        switch sourceTab {
        case .suggestions:
            suggestionsSection
        case .categories:
            categoriesSection
        case .customRules:
            customRulesSection
        case .curated:
            curatedGroupSection
        case .feeds:
            feedsAndWidgetsSection
        }
    }

    // MARK: - 2a. 曲库推荐(按曲库里真实有的语种、流派、年代)与常用筛选

    /// 不依赖曲库分类的两条通用筛选;「国语流行」这类写死的分类模板不再列出。
    private static let commonPresets: [HomeFreeformPreset] = [.lossless, .favorites]

    private var suggestionsSection: some View {
        Section {
            if suggestions.isEmpty {
                Text(HomeFreeformText.string("home_freeform_suggestions_empty"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                HomeFreeformSourceTileGrid(tiles: suggestions.enumerated().map { position, suggestion in
                    HomeFreeformSourceTile(id: "suggestion.\(position)", title: suggestion.title, icon: suggestion.icon,
                                           tintHex: suggestion.tintHex, isSelected: isSuggestionSelected(suggestion)) {
                        applySuggestion(suggestion)
                    }
                })
            }
            Text(HomeFreeformText.string("home_freeform_common_filters"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HomeFreeformSourceTileGrid(tiles: Self.commonPresets.map { preset in
                HomeFreeformSourceTile(id: "preset.\(preset.rawValue)", title: HomeFreeformText.presetTitle(preset), icon: preset.icon,
                                       tintHex: preset.tintHex, isSelected: isPresetSelected(preset)) {
                    applyPreset(preset)
                }
            })
        }
    }

    // MARK: - 2b. 曲库真实分类维度

    @ViewBuilder
    private var categoriesSection: some View {
        if !dimensions.languages.isEmpty {
            Section(HomeFreeformText.string("home_freeform_tag_language")) {
                tagBucketWrap(field: .language, buckets: dimensions.languages)
            }
        }

        if !genres.isEmpty {
            Section(String(localized: "tab_genres")) {
                ForEach(genres.prefix(40)) { genre in
                    let selected: Bool = {
                        if case .genre(let id, _, _) = selectedSource { return id == genre.id }
                        return false
                    }()
                    Button {
                        selectedSource = .genre(genreID: genre.id, genreName: genre.name, granularity: granularity)
                        if draftTitle.isEmpty { draftTitle = genre.name }
                        ensureSupportedStyle(for: selectedSource)
                    } label: {
                        HStack {
                            Text(genre.name).foregroundStyle(.primary)
                            Spacer()
                            Text(LibraryCountText.songs(genre.songCount))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if selected {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
        }

        if !dimensions.decades.isEmpty {
            Section(HomeFreeformText.string("home_freeform_tag_decade")) {
                tagBucketWrap(field: .decade, buckets: dimensions.decades)
            }
        }

        if !dimensions.moods.isEmpty {
            Section(HomeFreeformText.string("home_freeform_tag_mood")) {
                tagBucketWrap(field: .mood, buckets: dimensions.moods)
            }
        }

        let activePlaylists = library.playlists.filter { !$0.isDeleted }
        if !activePlaylists.isEmpty {
            Section(String(localized: "tab_playlists")) {
                ForEach(activePlaylists.prefix(40)) { playlist in
                    let selected: Bool = {
                        if case .playlist(let id, _) = selectedSource { return id == playlist.id }
                        return false
                    }()
                    Button {
                        selectedSource = .playlist(playlistID: playlist.id, playlistName: playlist.name)
                        draftTitle = playlist.name
                        ensureSupportedStyle(for: selectedSource)
                    } label: {
                        HStack {
                            Label(playlist.name, systemImage: "music.note.list").foregroundStyle(.primary)
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
        }

        let smartList = library.smartPlaylists.filter { !$0.isDeleted }
        if !smartList.isEmpty {
            Section(HomeFreeformText.string("home_freeform_entry_kind_smartPlaylist")) {
                ForEach(smartList.prefix(30)) { smart in
                    let selected: Bool = {
                        if case .smartPlaylist(let id, _, _) = selectedSource { return id == smart.id }
                        return false
                    }()
                    Button {
                        selectedSource = .smartPlaylist(
                            smartPlaylistID: smart.id, smartPlaylistName: smart.name, granularity: granularity
                        )
                        draftTitle = smart.name
                        ensureSupportedStyle(for: selectedSource)
                    } label: {
                        HStack {
                            Label(smart.name, systemImage: "gearshape.2").foregroundStyle(.primary)
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
        }

        if !artists.isEmpty {
            Section(String(localized: "tab_artists")) {
                ForEach(artists.prefix(40)) { artist in
                    let selected: Bool = {
                        if case .artist(let id, _, _) = selectedSource { return id == artist.id }
                        return false
                    }()
                    Button {
                        selectedSource = .artist(artistID: artist.id, artistName: artist.name, granularity: granularity)
                        draftTitle = artist.name
                        ensureSupportedStyle(for: selectedSource)
                    } label: {
                        HStack {
                            Text(artist.name).foregroundStyle(.primary)
                            Spacer()
                            Text(LibraryCountText.songs(artist.songCount))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if selected {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
        }
    }

    private func tagBucketWrap(field: HomeFreeformTagField, buckets: [LibraryFreeformTagBucket]) -> some View {
        // crash-pattern: allow lazy-grid-in-list 最多二十四格、每格都是一行字一样高,估高和实际一致
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], spacing: 8) {
            ForEach(buckets.prefix(24)) { bucket in
                let isSelected: Bool = {
                    if case .tagValue(let f, let val, _) = selectedSource {
                        return f == field && val == bucket.value
                    }
                    return false
                }()
                let label = field == .decade ? "\(bucket.value)s" : bucket.value
                Button {
                    selectedSource = .tagValue(field: field, value: bucket.value, granularity: granularity)
                    draftTitle = label
                    ensureSupportedStyle(for: selectedSource)
                } label: {
                    HStack(spacing: 4) {
                        Text(label)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text(bucket.songCount.formatted())
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                    }
                    .foregroundStyle(isSelected ? .white : .primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 2c. 自由条件筛选

    private var customRulesSection: some View {
        Section {
            Picker(HomeFreeformText.string("home_freeform_rule_match_mode"), selection: $ruleCombinator) {
                Text(HomeFreeformText.string("home_freeform_rule_any")).tag(SmartPlaylistCombinator.or)
                Text(HomeFreeformText.string("home_freeform_rule_all")).tag(SmartPlaylistCombinator.and)
            }
            .onChange(of: ruleCombinator) { _, _ in syncCustomRuleSource() }

            ForEach($customRules) { $rule in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("", selection: $rule.field) {
                            ForEach(Self.ruleEditableFields, id: \.self) { field in
                                Text(fieldTitle(field)).tag(field)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: rule.field) { _, newField in
                            if newField == .isFavorite {
                                rule.op = .equals
                                rule.value = "true"
                            } else if newField.valueKind == .integer {
                                rule.op = .equals
                            } else {
                                rule.op = .contains
                            }
                            syncCustomRuleSource()
                        }

                        Spacer()

                        if customRules.count > 1 {
                            Button(role: .destructive) {
                                customRules.removeAll { $0.id == rule.id }
                                syncCustomRuleSource()
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if rule.field == .isFavorite {
                        Toggle(String(localized: "playlist_liked_name"), isOn: Binding(
                            snapshot: rule.value == "true",
                            set: {
                                rule.value = $0 ? "true" : "false"
                                syncCustomRuleSource()
                            }
                        ))
                    } else {
                        TextField(HomeFreeformText.string("home_freeform_rule_value_placeholder"), text: $rule.value)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: rule.value) { _, _ in syncCustomRuleSource() }
                    }
                }
                .padding(.vertical, 2)
            }

            Button {
                customRules.append(SmartPlaylistRule(field: .genre, op: .contains, value: ""))
                syncCustomRuleSource()
            } label: {
                Label(HomeFreeformText.string("home_freeform_add_condition"), systemImage: "plus.circle")
            }

            if let ruleMatchCount {
                HStack {
                    Text(HomeFreeformText.string("home_freeform_matched_preview"))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(LibraryCountText.songs(ruleMatchCount))
                        .fontWeight(.semibold)
                        .monospacedDigit()
                }
                .font(.caption)
            }
        }
    }

    // MARK: - 2d. 组合磁贴块

    private var curatedGroupSection: some View {
        Section(HomeFreeformText.string("home_freeform_default_curated_title")) {
            ForEach(curatedEntries) { entry in
                HStack {
                    Image(systemName: entry.symbolName ?? entry.kind.icon)
                        .foregroundStyle(Color(freeformHex: entry.tintHex) ?? .accentColor)
                    Text(entry.title)
                    Spacer()
                    Button(role: .destructive) {
                        curatedEntries.removeAll { $0.id == entry.id }
                        selectedSource = .curatedGroup(entries: curatedEntries)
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
                            selectedSource = .curatedGroup(entries: curatedEntries)
                        }
                    }
                    ForEach(Self.commonPresets) { preset in
                        Button {
                            curatedEntries.append(HomeFreeformCuratedEntry(
                                kind: .presetRule,
                                targetID: preset.rawValue,
                                title: HomeFreeformText.presetTitle(preset),
                                tintHex: preset.tintHex,
                                symbolName: preset.icon,
                                ruleGroup: preset.ruleGroup
                            ))
                            selectedSource = .curatedGroup(entries: curatedEntries)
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
                                selectedSource = .curatedGroup(entries: curatedEntries)
                            }
                        }
                    }
                }
                let activePlaylists = library.playlists.filter { !$0.isDeleted }
                if !activePlaylists.isEmpty {
                    Section(String(localized: "tab_playlists")) {
                        ForEach(activePlaylists.prefix(20)) { pl in
                            Button(pl.name) {
                                curatedEntries.append(HomeFreeformCuratedEntry(
                                    kind: .playlist, targetID: pl.id, title: pl.name, symbolName: "music.note.list"
                                ))
                                selectedSource = .curatedGroup(entries: curatedEntries)
                            }
                        }
                    }
                }
            } label: {
                Label(HomeFreeformText.string("home_freeform_add_curated_entry"), systemImage: "plus.circle")
            }
        }
    }

    // MARK: - 2e. 动态数据源与原生组件

    @ViewBuilder
    private var feedsAndWidgetsSection: some View {
        Section(HomeFreeformText.string("home_freeform_feeds_header")) {
            ForEach(HomeFreeformDynamicFeedKind.allCases) { feed in
                let selected: Bool = {
                    if case .dynamicFeed(let f) = selectedSource { return f == feed }
                    return false
                }()
                Button {
                    selectedSource = .dynamicFeed(feed)
                    draftTitle = ""
                    ensureSupportedStyle(for: selectedSource)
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
            }
        }

        Section(HomeFreeformText.string("home_freeform_widgets_header")) {
            ForEach(HomeFreeformClassicWidgetKind.allCases) { widget in
                let selected: Bool = {
                    if case .classicWidget(let w) = selectedSource { return w == widget }
                    return false
                }()
                Button {
                    selectedSource = .classicWidget(widget)
                    draftTitle = ""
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

    // MARK: - 3. 排版与行为参数

    @ViewBuilder
    private var layoutParametersSection: some View {
        let activeSource = effectiveSource
        let supported = HomeFreeformPolicy.supportedStyles(for: activeSource)
        if !supported.isEmpty {
            Section(HomeFreeformText.string("home_freeform_section_options")) {
                if supportsGranularity(activeSource) {
                    Picker(HomeFreeformText.string("home_freeform_granularity_label"), selection: $granularity) {
                        ForEach(HomeFreeformContentGranularity.allCases) { option in
                            Text(HomeFreeformText.string(option.titleKey)).tag(option)
                        }
                    }
                    .onChange(of: granularity) { _, newValue in
                        selectedSource = applyingGranularity(newValue, to: selectedSource)
                        ensureSupportedStyle(for: selectedSource)
                    }
                }

                let limitRange = HomeFreeformPolicy.itemLimitRange(for: displayStyle)
                Stepper(value: $itemLimit, in: limitRange) {
                    HStack {
                        Text("home_count_label")
                        Spacer()
                        Text(itemLimit.formatted()).monospacedDigit().foregroundStyle(.secondary)
                    }
                }

                if let rRange = HomeFreeformPolicy.rowsRange(for: displayStyle) {
                    Stepper(value: $rowCount, in: rRange) {
                        HStack {
                            Text(HomeFreeformText.string("home_freeform_rows_label"))
                            Spacer()
                            Text(String(format: String(localized: "home_rows_format"), rowCount))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let cRange = HomeFreeformPolicy.columnsRange(for: displayStyle) {
                    Stepper(value: $columnCount, in: cRange) {
                        HStack {
                            SettingsInfoLabel(verbatim: HomeFreeformText.string("home_freeform_columns_phone_label")) {
                                Text(HomeFreeformText.string("home_freeform_columns_phone_note"))
                            }
                            Spacer()
                            Text(String(format: String(localized: "home_columns_format"), columnCount))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if HomeFreeformPolicy.supportsCoverSize(displayStyle) {
                    Picker(String(localized: "home_cover_size_title"), selection: $coverSize) {
                        Text(HomeFreeformText.string("home_freeform_cover_large")).tag(HomeCoverSize.large)
                        Text(HomeFreeformText.string("home_freeform_cover_small")).tag(HomeCoverSize.small)
                    }
                }

                if HomeFreeformPolicy.supportsSortOrder(activeSource) {
                    Picker(HomeFreeformText.string("home_freeform_sort_label"), selection: $sortOrder) {
                        ForEach(HomeFreeformSortOrder.allCases) { order in
                            Text(HomeFreeformText.string(order.titleKey)).tag(order)
                        }
                    }
                }

                Picker(HomeFreeformText.string("home_freeform_tap_label"), selection: $tapBehavior) {
                    ForEach(HomeFreeformTapBehavior.allCases) { behavior in
                        Text(HomeFreeformText.string(behavior.titleKey)).tag(behavior)
                    }
                }

                Toggle(HomeFreeformText.string("home_freeform_show_header"), isOn: $showsHeader)
            }
        }
    }

    // MARK: - 4. 标题与色调

    private var appearanceSection: some View {
        Section(HomeFreeformText.string("home_freeform_section_title_tint")) {
            TextField(HomeFreeformText.string("home_freeform_custom_title_placeholder"), text: $draftTitle)
            TextField(HomeFreeformText.string("home_freeform_custom_subtitle_placeholder"), text: $draftSubtitle)

            HStack(spacing: 10) {
                Button {
                    draftTintHex = nil
                } label: {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.35), lineWidth: draftTintHex == nil ? 2.5 : 1)
                        .background(Circle().fill(Color.accentColor.opacity(0.25)))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)

                ForEach(Self.swatchHexes, id: \.self) { hex in
                    let color = Color(freeformHex: hex) ?? .accentColor
                    Button {
                        draftTintHex = hex
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 26, height: 26)
                            .overlay {
                                if draftTintHex?.uppercased() == hex {
                                    Image(systemName: "checkmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Helpers

    private var effectiveSource: HomeFreeformBlockSource {
        switch sourceTab {
        case .customRules:
            let validRules = customRules.filter { !$0.isEffectivelyEmpty }
            return .customRule(
                group: SmartPlaylistRuleGroup(rules: validRules, combinator: ruleCombinator),
                granularity: granularity,
                presetID: nil
            )
        case .curated:
            return .curatedGroup(entries: curatedEntries)
        default:
            return applyingGranularity(granularity, to: selectedSource)
        }
    }

    private func selectStyle(_ style: HomeFreeformDisplayStyle) {
        displayStyle = style
        rowCount = HomeFreeformPolicy.defaultRows(for: style)
        columnCount = HomeFreeformPolicy.defaultColumns(for: style)
        itemLimit = HomeFreeformPolicy.defaultItemLimit(for: style)
    }

    private func ensureSupportedStyle(for source: HomeFreeformBlockSource) {
        let resolved = HomeFreeformPolicy.resolvedStyle(displayStyle, for: source)
        if resolved != displayStyle {
            selectStyle(resolved)
        } else {
            itemLimit = HomeFreeformPolicy.clampedItemLimit(itemLimit, style: resolved)
            rowCount = HomeFreeformPolicy.clampedRowCount(rowCount, style: resolved)
            columnCount = HomeFreeformPolicy.clampedColumnCount(columnCount, style: resolved)
        }
    }

    private func isSuggestionSelected(_ suggestion: HomeFreeformLibrarySuggestion) -> Bool {
        switch selectedSource {
        case .tagValue(let field, let value, _):
            return value == suggestion.value && (field == .language ? suggestion.kind == .language : field == .decade && suggestion.kind == .decade)
        case .genre(let id, _, _):
            return suggestion.kind == .genre && id == suggestion.targetID
        default:
            return false
        }
    }

    private func applySuggestion(_ suggestion: HomeFreeformLibrarySuggestion) {
        selectedSource = suggestion.source(granularity: granularity)
        draftTitle = suggestion.title
        draftTintHex = suggestion.tintHex
        ensureSupportedStyle(for: selectedSource)
    }

    private func isPresetSelected(_ preset: HomeFreeformPreset) -> Bool {
        if case .customRule(_, _, let presetID) = selectedSource {
            return presetID == preset.rawValue
        }
        return false
    }

    private func applyPreset(_ preset: HomeFreeformPreset) {
        let sample = preset.makeBlock(localizedTitle: HomeFreeformText.presetTitle)
        selectedSource = sample.source
        draftTitle = sample.title
        draftTintHex = sample.tintHex
        granularity = preset.recommendedGranularity
        displayStyle = sample.displayStyle
        itemLimit = sample.itemLimit
        rowCount = sample.rowCount
        columnCount = sample.columnCount
        tapBehavior = sample.tapBehavior
    }

    private func syncCustomRuleSource() {
        let valid = customRules.filter { !$0.isEffectivelyEmpty }
        selectedSource = .customRule(
            group: SmartPlaylistRuleGroup(rules: valid, combinator: ruleCombinator),
            granularity: granularity,
            presetID: nil
        )
        ensureSupportedStyle(for: selectedSource)
    }

    private func supportsGranularity(_ source: HomeFreeformBlockSource) -> Bool {
        switch source {
        case .customRule, .genre, .tagValue, .smartPlaylist, .folder, .artist: true
        default: false
        }
    }

    private func applyingGranularity(
        _ newGranularity: HomeFreeformContentGranularity,
        to source: HomeFreeformBlockSource
    ) -> HomeFreeformBlockSource {
        switch source {
        case .customRule(let group, _, let presetID):
            .customRule(group: group, granularity: newGranularity, presetID: presetID)
        case .genre(let id, let name, _):
            .genre(genreID: id, genreName: name, granularity: newGranularity)
        case .tagValue(let field, let value, _):
            .tagValue(field: field, value: value, granularity: newGranularity)
        case .smartPlaylist(let id, let name, _):
            .smartPlaylist(smartPlaylistID: id, smartPlaylistName: name, granularity: newGranularity)
        case .folder(let id, let title, _):
            .folder(encodedFolderID: id, folderTitle: title, granularity: newGranularity)
        case .artist(let id, let name, _):
            .artist(artistID: id, artistName: name, granularity: newGranularity)
        default:
            source
        }
    }

    private func fieldTitle(_ field: SmartPlaylistField) -> String {
        switch field {
        case .language: HomeFreeformText.string("home_freeform_tag_language")
        case .genre: String(localized: "tab_genres")
        case .artistName: String(localized: "artist_label")
        case .albumTitle: String(localized: "album_label")
        case .title: String(localized: "tab_songs")
        case .directory: HomeDiscoveryText.string("folders")
        case .mood: HomeFreeformText.string("home_freeform_tag_mood")
        case .year: HomeFreeformText.string("home_freeform_tag_decade")
        case .fileFormat: HomeFreeformText.string("home_freeform_field_format")
        case .isFavorite: String(localized: "playlist_liked_name")
        default: field.rawValue
        }
    }

    private func hydrateInitialState() {
        guard let block = initialBlock else { return }
        draftTitle = block.title
        draftSubtitle = block.subtitle
        draftTintHex = block.tintHex
        displayStyle = block.displayStyle
        itemLimit = block.itemLimit
        rowCount = block.rowCount
        columnCount = block.columnCount
        coverSize = block.coverSize
        sortOrder = block.sortOrder
        tapBehavior = block.tapBehavior
        showsHeader = block.showsHeader
        selectedSource = block.source

        switch block.source {
        case .customRule(let group, let g, let presetID):
            granularity = g
            // 常用筛选回到推荐页选中它;旧版写死的分类模板按规则打开,能看到也能改它匹配的条件。
            if let presetID, Self.commonPresets.contains(where: { $0.rawValue == presetID }) {
                sourceTab = .suggestions
            } else {
                sourceTab = .customRules
                ruleCombinator = group.combinator
                customRules = group.rules.isEmpty
                    ? [SmartPlaylistRule(field: .language, op: .contains, value: "")]
                    : group.rules
            }
        case .genre(_, _, let g), .tagValue(_, _, let g), .smartPlaylist(_, _, let g),
             .folder(_, _, let g), .artist(_, _, let g):
            granularity = g
            sourceTab = .categories
        case .playlist:
            sourceTab = .categories
        case .curatedGroup(let entries):
            curatedEntries = entries
            sourceTab = .curated
        case .dynamicFeed, .classicWidget:
            sourceTab = .feeds
        }
    }

    private func loadLibraryDimensions() async {
        if let loadedGenres = try? await library.loadCatalogGenres() {
            genres = loadedGenres
        }
        if let reader = PlaybackCatalogAccess.reader(for: library) {
            if let snap = try? await reader.read({ try $0.freeformDimensionsSnapshot(limitPerDimension: 36) }) {
                dimensions = snap
            }
            suggestions = HomeFreeformLibrarySuggestionPolicy.suggestions(
                languages: dimensions.languages, genres: genres, decades: dimensions.decades, limit: 16
            )
            // 新建区块还没挑来源时先选上曲库里最大的那一类。
            if initialBlock == nil, sourceTab == .suggestions, case .dynamicFeed(.recentlyAddedSongs) = selectedSource,
               let first = suggestions.first {
                applySuggestion(first)
            }
            if let loadedArtists = try? await reader.read({ catalog -> [Artist] in
                let keys = try catalog.artistKeysByStandardName(limit: 60).keys
                return try catalog.artists(keys: keys, visibleCounts: true)
            }) {
                artists = loadedArtists
            }
        }
    }

    private func refreshRuleMatchPreview() async {
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        let valid = customRules.filter { !$0.isEffectivelyEmpty }
        guard !valid.isEmpty else {
            ruleMatchCount = 0
            return
        }
        let group = SmartPlaylistRuleGroup(rules: valid, combinator: ruleCombinator)
        let match = await HomeFreeformDataResolver.evaluateRuleMatch(
            id: "preview.freeform.rule", title: "Preview", group: group, sortOrder: .recentlyAdded, limit: 1, library: library
        )
        guard !Task.isCancelled else { return }
        ruleMatchCount = match.totalCount
    }

    private func commitSave() {
        onSave(editedBlock)
        dismiss()
    }

    /// 存下来的那一块。面板里没有的几项(编号、图标、显示还是隐藏、宽屏占整行还是半栏)照打开时的那一块留着。
    var editedBlock: HomeFreeformBlock {
        HomeFreeformBlock(
            id: initialBlock?.id ?? UUID().uuidString,
            title: draftTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            subtitle: draftSubtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            iconName: initialBlock?.iconName,
            tintHex: draftTintHex,
            isVisible: initialBlock?.isVisible ?? true,
            showsHeader: showsHeader,
            displayStyle: displayStyle,
            itemLimit: itemLimit,
            rowCount: rowCount,
            columnCount: columnCount,
            coverSize: coverSize,
            sortOrder: sortOrder,
            tapBehavior: tapBehavior,
            wideSpan: initialBlock?.wideSpan ?? .automatic,
            source: effectiveSource
        )
    }
}
#endif
