import PrimuseKit
import SwiftUI

extension HomeSectionKind {
    /// 能挑「首页放哪些」的区块:电台、有声书(`HomeSpotlightSelection`)和歌单(`HomePlaylistSelection`)。
    var picksHomeContent: Bool { self == .playlists || spotlightSpace != nil }
}

/// 「选择首页显示的内容」那一页。首页编辑里每块操作条上的键、首页说明卡上的「选择歌单」打开的都是它。
struct HomeSectionContentPicker: View {
    let section: HomeSectionKind

    var body: some View {
        #if os(iOS)
        if section == .playlists {
            HomePlaylistSelectionView()
        } else {
            HomeSpotlightManagementView(section: section)
        }
        #else
        HomeSpotlightManagementView(section: section)
        #endif
    }
}

/// 弹出上面那一页的地方:首页背景里的零尺寸叶节点,首页在它就在。不能挂在「我的歌单」那一块上:在挑选页里换回全部歌单时,
/// 要是没有普通歌单可放,或者按歌曲数排、首数还在读,那一块会从首页消失,正开着的页面就跟着被关掉。
struct HomeSectionContentPickerHost: View {
    @Binding var section: HomeSectionKind?

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(item: $section) { section in
                NavigationStack { HomeSectionContentPicker(section: section) }
            }
    }
}

// MARK: - 首页上的样子

/// 「我的歌单」那一块的外壳:标题(可以自己起)、「查看全部」,只放选中的却一张都放不出来时换成说明。
struct HomePlaylistsSectionFrame<ViewAll: View, Content: View>: View {
    let guidance: HomeView.PlaylistSection.Guidance?
    /// 说明卡上的「选择歌单」。
    let choose: () -> Void
    @ViewBuilder let viewAll: ViewAll
    @ViewBuilder let content: Content

    @AppStorage(HomePlaylistSelection.titleStorageKey) private var storedTitle = ""

    var body: some View {
        let ownTitle = HomePlaylistSelection.title(storedTitle)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                (ownTitle.map { Text(verbatim: $0) } ?? Text("home_section_playlists"))
                    .font(.title3.weight(.bold))
                    .lineLimit(ownTitle == nil ? nil : 2)
                Spacer()
                viewAll
                    .layoutPriority(1)
            }
            .padding(.horizontal, 20)

            if let guidance {
                HomePlaylistsGuidanceCard(guidance: guidance, choose: choose)
                    .padding(.horizontal, 20)
            } else {
                content
            }
        }
    }
}

private struct HomePlaylistsGuidanceCard: View {
    let guidance: HomeView.PlaylistSection.Guidance
    let choose: () -> Void

    private var surface: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    var body: some View {
        let nothingChosen = guidance == .nothingChosen
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizedStringKey(nothingChosen ? "home_playlists_none_title" : "home_playlists_unavailable_title"))
                .font(.subheadline.weight(.semibold))
            Text(LocalizedStringKey(nothingChosen ? "home_playlists_none_message" : "home_playlists_unavailable_message"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("home_playlists_choose", systemImage: "music.note.list", action: choose)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .accessibilityIdentifier("home.playlists.choose")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// 歌单的封面。「我喜欢的」是一颗心;智能歌单没有封面,画法同歌单页里的那一块。
struct HomePlaylistEntryArtwork: View {
    let entry: HomePlaylistEntry
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        switch entry {
        case .playlist(let playlist):
            if playlist.id == MusicLibrary.likedSongsPlaylistID {
                FavoriteLikedSongsArtwork(size: size, cornerRadius: cornerRadius)
            } else {
                PlaylistArtworkView(playlist: playlist, size: size, cornerRadius: cornerRadius)
            }
        case .smart(let smart):
            smartTile(isAI: smart.effectiveKind == .ai)
        }
    }

    private func smartTile(isAI: Bool) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(LinearGradient(
                colors: isAI ? [.pink.opacity(0.78), .orange.opacity(0.72)] : [.purple.opacity(0.7), .blue.opacity(0.7)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
            .overlay {
                Image(systemName: isAI ? "sparkles" : "slider.horizontal.3")
                    .font(.system(size: size * 0.36, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
    }
}

extension HomePlaylistEntry {
    /// 「我喜欢的」按这台设备的语言写,其余是歌单自己的名字。
    var displayName: String {
        if case .playlist(let playlist) = self, playlist.id == MusicLibrary.likedSongsPlaylistID {
            return String(localized: "sidebar_liked_songs")
        }
        return name
    }

    @MainActor
    func summary(in library: MusicLibrary) -> String {
        switch self {
        case .playlist(let playlist): LibraryCountText.songs(library.playlistCountForDisplay(playlist.id))
        case .smart(let smart): Self.smartSummary(smart)
        }
    }

    /// 智能歌单同歌单页,只写规则几条、AI 挑了几首:数规则命中多少要匹配整库。
    static func smartSummary(_ smart: SmartPlaylist) -> String {
        smart.effectiveKind == .ai
            ? LibraryCountText.songs(smart.aiConfiguration?.selections.count ?? 0) + " · AI"
            : LibraryCountText.rules(smart.ruleCount)
    }
}

extension HomeView.HomePlaylistTile {
    @MainActor
    init(_ entry: HomePlaylistEntry, library: MusicLibrary) {
        switch entry {
        case .playlist(let playlist):
            self.init(playlist: playlist, songCount: library.playlistCountForDisplay(playlist.id))
        case .smart(let smart):
            let stand = Playlist(id: smart.id, name: smart.name, createdAt: smart.createdAt, updatedAt: smart.updatedAt)
            self.init(playlist: stand, songCount: 0, smart: smart)
        }
    }

    var zoomKind: MediaZoomTransitionID.Kind { smart == nil ? .playlist : .smartPlaylist }

    /// 名字下面那行。
    var countText: String {
        if let smart { return HomePlaylistEntry.smartSummary(smart) }
        return "\(songCount) " + String(localized: "songs_count")
    }
}

// MARK: - 挑选页

#if os(iOS)
/// 首页「我的歌单」放哪些、叫什么标题:全部歌单(跟着歌单页),或者只放选中的、按拖出来的先后。
///
/// 列的就是歌单页主列表上那些,一样按分组分段:服务器上的、文件夹的、智能歌单都在,藏起来的不列。选中之后才藏起来、删掉,
/// 或者所在的源停用了的,不从选择里拿掉,只写明有几个现在不能显示(不说是哪几个:藏起来的歌单不在这里露名字)。
struct HomePlaylistSelectionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library
    @AppStorage(HomePlaylistSelection.storageKey) private var rawValue = ""
    @AppStorage(PlaylistListOrder.storageKey) private var order = PlaylistListOrder.custom
    @State private var searchText = ""
    /// 正在问要不要拿掉的:问的那一刻选中了却列不出来的。
    @State private var forgetting: [String]?

    var body: some View {
        let selection = HomePlaylistSelection.decode(rawValue)
        // 两种范围是同一张列表:换过去、换回来只多出或收起下面几段,正在起的标题和滚到的位置都不动。
        List {
            HomePlaylistTitleSection()
            scopeSection(selection.scope)
            if selection.scope == .chosen {
                if library.isReady {
                    Section { HomePlaylistSearchRow(text: $searchText) }
                    choices(for: selection)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
        }
        // 拖动把手一直在,不必先长按才发现能排。搜索时不列「已在首页」那一段,也就没有可拖的。
        .environment(\.editMode, .constant(.active))
        .navigationTitle("home_playlists_manage")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("done") { dismiss() }
            }
        }
        .alert("home_playlists_forget_title", isPresented: Binding(
            get: { forgetting != nil },
            set: { if !$0 { forgetting = nil } }
        ), presenting: forgetting) { asked in
            Button("cancel", role: .cancel) {}
            Button("home_spotlight_remove", role: .destructive) { forget(asked) }
        } message: { _ in
            Text("home_playlists_forget_message")
        }
    }

    /// 打勾的两行,不用下拉菜单:换范围会增减下面几段,菜单还在收起就动它底下的列表,有闪退的先例
    /// (歌曲行进多选,见 `SongRowView.activateSelectionAfterMenuDismissal`)。
    private func scopeSection(_ current: HomePlaylistSelection.Scope) -> some View {
        Section {
            ForEach(HomePlaylistSelection.Scope.allCases, id: \.self) { scope in
                Button {
                    guard scope != current else { return }
                    searchText = ""
                    update { $0.scope = scope }
                } label: {
                    HStack {
                        Text(LocalizedStringKey(scope.titleKey)).foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        if scope == current {
                            Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(scope == current ? .isSelected : [])
                .accessibilityIdentifier("home.playlists.scope." + scope.rawValue)
            }
        } header: {
            Text("home_playlists_scope")
        } footer: {
            Text(verbatim: footer(for: current))
        }
    }

    private func footer(for scope: HomePlaylistSelection.Scope) -> String {
        switch scope {
        case .all: String(localized: "home_playlists_scope_all_footer")
        case .chosen:
            String(format: String(localized: "home_playlists_scope_chosen_footer_format"), HomeView.playlistPoolLimit)
        }
    }

    // MARK: 选中的与可以选的

    @ViewBuilder
    private func choices(for selection: HomePlaylistSelection) -> some View {
        let hidden = PlaylistHiddenState.shared
        let playlists = order.sorted(hidden.visible(library.playlistsForDisplay)) { library.playlistCountForDisplay($0) }
        let smartPlaylists = hidden.visible(library.smartPlaylists)
        let query = LibraryFindPolicy.query(searchText)
        let page = hidden.visibility.pageSections(
            playlists: playlists.filter { matches(query, .playlist($0)) },
            smartPlaylists: smartPlaylists.filter { matches(query, .smart($0)) },
            grouping: hidden.grouping, hiddenPage: false
        )
        let chosen = Set(selection.references)

        if query == nil {
            onHomeSection(selection, listed: selection.resolve(playlists: playlists, smartPlaylists: smartPlaylists))
        }
        ForEach(page.groups) { group in
            groupSection(
                group.group.name,
                entries: group.playlists.map(HomePlaylistEntry.playlist) + group.smartPlaylists.map(HomePlaylistEntry.smart),
                chosen: chosen
            )
        }
        if !page.playlists.isEmpty {
            Section(LocalizedStringKey(page.groups.isEmpty ? "playlists_section" : "playlist_group_ungrouped")) {
                rows(page.playlists.map(HomePlaylistEntry.playlist), chosen: chosen)
            }
        }
        if !page.smartPlaylists.isEmpty {
            Section("smart_playlists_section") {
                rows(page.smartPlaylists.map(HomePlaylistEntry.smart), chosen: chosen)
            }
        }
        if playlists.isEmpty, smartPlaylists.isEmpty {
            Text("no_playlists").foregroundStyle(.secondary)
        } else if query != nil, page.playlists.isEmpty, page.smartPlaylists.isEmpty, page.groups.allSatisfy({ $0.count == 0 }) {
            Text("no_results").foregroundStyle(.secondary)
        }
    }

    private func matches(_ query: LibraryFindPolicy.Query?, _ entry: HomePlaylistEntry) -> Bool {
        guard let query else { return true }
        return LibraryFindPolicy.matches(query, fields: [entry.displayName])
    }

    private func onHomeSection(_ selection: HomePlaylistSelection, listed: [HomePlaylistEntry]) -> some View {
        let shown = listed.map(\.reference)
        let missing = selection.missing(from: shown)
        return Section {
            if selection.references.isEmpty {
                Text("home_playlists_none_message").foregroundStyle(.secondary)
            }
            ForEach(Array(listed.enumerated()), id: \.element.id) { index, entry in
                if shown.count > 1 {
                    row(entry, isChosen: true)
                        .accessibilityValue(Text(verbatim: "\((index + 1).formatted()) / \(shown.count.formatted())"))
                        .accessibilityAdjustableAction { direction in
                            let next = index + (direction == .increment ? 1 : -1)
                            guard shown.indices.contains(next) else { return }
                            move(shown, from: IndexSet(integer: index), to: next > index ? next + 1 : next)
                        }
                } else {
                    row(entry, isChosen: true)
                }
            }
            .onMove { source, destination in
                move(shown, from: source, to: destination)
            }
            if !missing.isEmpty {
                missingRow(missing)
            }
        } header: {
            HStack {
                Text("home_spotlight_pinned_section")
                Spacer()
                // 只清看得见的这几行。列不出来的另有一行写着,那里单独问过才拿掉。
                if !shown.isEmpty {
                    Button("home_spotlight_clear") {
                        update { $0.remove(shown) }
                    }
                    .font(.caption)
                    .textCase(nil)
                    .accessibilityIdentifier("home.playlists.clear")
                }
            }
        }
    }

    private func move(_ shown: [String], from source: IndexSet, to destination: Int) {
        guard library.isReady, LibraryFindPolicy.query(searchText) == nil,
              !source.isEmpty, source.allSatisfy(shown.indices.contains),
              (0...shown.count).contains(destination) else { return }
        let hidden = PlaylistHiddenState.shared
        let latest = HomePlaylistSelection.decode(rawValue)
        guard latest.scope == .chosen else { return }
        let visible = latest.resolve(
            playlists: hidden.visible(library.playlistsForDisplay), smartPlaylists: hidden.visible(library.smartPlaylists)
        )
        guard visible.map(\.reference) == shown else { return }
        update { $0.move(listed: shown, fromOffsets: source, toOffset: destination) }
    }

    /// 选中了却列不出来的,留着等它们回来。真不要了点下面的键,先问一句:这份选择随 iCloud 同步,
    /// 在这台设备上列不出来的,在别的设备上可能正放在首页。
    private func missingRow(_ missing: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: String(format: String(localized: "home_playlists_unlisted_format"), missing.count))
                Text("home_playlists_unavailable_message")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("home_spotlight_remove", role: .destructive) { forgetting = missing }
                .font(.subheadline)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("home.playlists.forgetUnlisted")
        }
    }

    /// 点过头才拿掉。这一刻再列一遍:问的这会儿音乐源重新启用了、歌单同步过来了的留着;曲库没装好时列不出来不算数。
    private func forget(_ asked: [String]) {
        guard library.isReady else { return }
        let hidden = PlaylistHiddenState.shared
        let listed = HomePlaylistSelection.decode(rawValue).resolve(
            playlists: hidden.visible(library.playlistsForDisplay), smartPlaylists: hidden.visible(library.smartPlaylists)
        )
        update { $0.forget(asked, listed: listed.map(\.reference)) }
    }

    /// 歌单页上的一个分组:一段列出组里的歌单,段头可以整组选上、整组取消。
    @ViewBuilder
    private func groupSection(_ name: String, entries: [HomePlaylistEntry], chosen: Set<String>) -> some View {
        if !entries.isEmpty {
            let references = entries.map(\.reference)
            let allChosen = references.allSatisfy(chosen.contains)
            Section {
                rows(entries, chosen: chosen)
            } header: {
                HStack {
                    Label {
                        Text(verbatim: name)
                    } icon: {
                        Image(systemName: "folder")
                    }
                    Spacer()
                    Button(LocalizedStringKey(allChosen ? "radio_manage_deselect_all" : "batch_select_all")) {
                        update { selection in
                            if allChosen { selection.remove(references) } else { selection.add(references) }
                        }
                    }
                    .font(.caption)
                }
                .textCase(nil)
            }
        }
    }

    private func rows(_ entries: [HomePlaylistEntry], chosen: Set<String>) -> some View {
        ForEach(entries) { entry in
            row(entry, isChosen: chosen.contains(entry.reference))
        }
    }

    private func row(_ entry: HomePlaylistEntry, isChosen: Bool) -> some View {
        HomePlaylistChoiceRow(entry: entry, isChosen: isChosen) {
            update { $0.toggle(entry.reference) }
        }
    }

    private func update(_ change: (inout HomePlaylistSelection) -> Void) {
        var updated = HomePlaylistSelection.decode(rawValue)
        change(&updated)
        let encoded = updated.encoded()
        if encoded != rawValue { rawValue = encoded }
    }
}

/// 搜索框是列表里的一行,不用 `.searchable`:它只在「选中的歌单」时有用,随范围挂上摘下会把整张列表重建一遍。
private struct HomePlaylistSearchRow: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("filter_playlists_placeholder", text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("home.playlists.search")
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("clear"))
            }
        }
        .frame(minHeight: 28)
    }
}

/// 点一整行选上或取消,同「编辑收藏」。首数在这一行里读:后台数完一张只重画这一行。
private struct HomePlaylistChoiceRow: View {
    let entry: HomePlaylistEntry
    let isChosen: Bool
    let toggle: () -> Void
    @Environment(MusicLibrary.self) private var library

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                HomePlaylistEntryArtwork(entry: entry, size: 42, cornerRadius: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: entry.displayName)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(verbatim: entry.summary(in: library))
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
        .accessibilityHint(Text(LocalizedStringKey(isChosen ? "home_spotlight_remove" : "home_spotlight_add")))
    }
}

/// 这一块的标题。打字时先记在这里,收起键盘或离开时才存:写一次设置,首页就要跟着算一遍。
private struct HomePlaylistTitleSection: View {
    @AppStorage(HomePlaylistSelection.titleStorageKey) private var stored = ""
    /// 正在改的;nil 是没在改,写的就是存着的那个。没改过就不存:页面开着时别的设备起的标题同步过来,关掉这一页不会把它冲掉。
    @State private var draft: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        Section {
            TextField("home_section_playlists", text: Binding(
                get: { draft ?? stored },
                set: { text in
                    if text != draft ?? stored { draft = text }
                }
            ))
            .focused($isFocused)
            .submitLabel(.done)
            .onSubmit(save)
            .onDisappear(perform: save)
            .onChange(of: isFocused) { _, focused in
                if !focused { save() }
            }
            .accessibilityIdentifier("home.playlists.title")
        } header: {
            Text("home_playlists_title_header")
        } footer: {
            Text("home_playlists_title_footer")
        }
    }

    private func save() {
        guard let draft else { return }
        let title = HomePlaylistSelection.title(draft) ?? ""
        if stored != title { stored = title }
        self.draft = nil
    }
}
#endif
