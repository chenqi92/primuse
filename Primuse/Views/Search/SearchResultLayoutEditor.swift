import SwiftUI
import PrimuseKit

extension SearchResultSection {
    /// 这一块对应的本机命中类别。专辑、艺术家、智能补充和 Apple Music 不按命中类别分。
    var libraryMatchKind: LibrarySearchMatchKind? {
        switch self {
        case .metadata: .metadata
        case .path: .path
        case .lyrics: .lyrics
        case .fuzzy: .fuzzy
        case .albums, .artists, .intelligent, .appleMusic, .serverSearch, .playlists, .folders, .radio, .spokenWord, .ambient: nil
        }
    }

    var title: LocalizedStringKey { LocalizedStringKey(titleKey) }
}

/// 搜索页当前生效的布局: 用户排的顺序, 以及哪些块关掉了。
struct SearchResultLayout: Equatable {
    let order: [SearchResultSection]
    let hidden: Set<SearchResultSection>

    init(orderRawValue: String, hiddenRawValue: String) {
        order = SearchResultSectionLayout.decodeOrder(orderRawValue)
        hidden = SearchResultSectionLayout.decodeHidden(hiddenRawValue)
    }

    /// Apple Music 的开关在别处(曲库搜索设置), 这里只管本机的几块。
    func shows(_ section: SearchResultSection) -> Bool {
        !hidden.contains(section)
    }

    /// 要去索引里查的命中类别。关掉的类别不查, 也不占歌。
    var matchKinds: Set<LibrarySearchMatchKind> {
        Set(order.filter(shows).compactMap(\.libraryMatchKind))
    }
}

enum SearchResultAvailabilityPolicy {
    static func isAvailable(_ section: SearchResultSection, hiddenLibrarySectionsRawValue: String) -> Bool {
        let hidden = LibraryDisplayConfiguration.decodeHiddenSections(hiddenLibrarySectionsRawValue)
        switch section {
        case .radio: return !hidden.contains(.radio)
        case .spokenWord: return !hidden.contains(.spokenWord)
        default: return true
        }
    }
}

/// 搜索页右上角「调整搜索结果」的入口。
///
/// 只是个按钮, 不读任何按类型注入的环境对象 —— 它挂在导航栏里, 那里另起一套视图图。
struct SearchResultLayoutButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("search_layout_title", systemImage: "slider.horizontal.3")
        }
        .labelStyle(.iconOnly)
        .help(Text("search_layout_title"))
        .accessibilityIdentifier("search.layout.button")
    }
}

#if os(iOS)
/// 「调整搜索结果」是否开着。搜索页只往里写, 不读, 开合不会让搜索页重算。
@MainActor @Observable
final class SearchResultLayoutPresenter {
    var isPresented = false
}

extension EnvironmentValues {
    /// 根视图替搜索页弹出「调整搜索结果」。为空时(搜索页自己就在补充标签页的 sheet 里)由搜索页弹。
    @Entry var searchResultLayoutPresenter: SearchResultLayoutPresenter? = nil
}

/// 挂在根视图标签栏与侧栏两种布局的外面: iPad 窗口变宽变窄时搜索页会换成另一个实例,
/// 面板由这里弹就不跟着关掉。状态归这个窗口自己, 离开搜索页时收起。
struct SearchResultLayoutEditorHost: ViewModifier {
    let selection: AppTabSelection
    let storedTab: Int
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MusicIntelligenceService.self) private var intelligence
    @AppStorage(LibraryDisplayConfiguration.hiddenSectionsKey) private var hiddenLibrarySectionsRawValue = ""
    @State private var presenter = SearchResultLayoutPresenter()

    func body(content: Content) -> some View {
        let isSearchSelected = selection.value(stored: storedTab) == AppNavigationTab.search.rawValue
        content
            .environment(\.searchResultLayoutPresenter, presenter)
            .sheet(isPresented: $presenter.isPresented) {
                SearchResultLayoutEditor(library: library, sourcesStore: sourcesStore, intelligence: intelligence,
                                         hiddenLibrarySectionsRawValue: hiddenLibrarySectionsRawValue)
            }
            .onChange(of: isSearchSelected) { _, isSelected in
                if !isSelected { presenter.isPresented = false }
            }
    }
}
#endif

extension SearchResultLayoutEditor {
    /// 按曲库、音乐源与智能搜索的现状决定列哪几行。
    init(
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        intelligence: MusicIntelligenceService,
        hiddenLibrarySectionsRawValue: String
    ) {
        self.init(
            showsIntelligentRow: intelligence.isSemanticSearchConfigured,
            showsAppleMusicRow: AppleMusicCatalogSearchAvailabilityPolicy.isEnabled(
                catalogSearchEnabled: true,
                sourceInstalled: library.appleMusicSourceInstalled,
                disabledSourceIDs: library.disabledSourceIDs
            ),
            showsServerSearchRow: ServerSearchAvailabilityPolicy.hasSearchableSource(
                in: sourcesStore.sources,
                disabledSourceIDs: library.disabledSourceIDs
            ),
            showsRadioRow: SearchResultAvailabilityPolicy.isAvailable(
                .radio, hiddenLibrarySectionsRawValue: hiddenLibrarySectionsRawValue
            ),
            showsSpokenWordRow: SearchResultAvailabilityPolicy.isAvailable(
                .spokenWord, hiddenLibrarySectionsRawValue: hiddenLibrarySectionsRawValue
            ),
            showsAmbientRow: library.hasAmbientContent
        )
    }
}

/// 搜索结果各块的先后与显隐。iOS 从搜索页右上角以 sheet 打开,
/// Mac 从筛选按钮那一行的末尾以 popover 打开。
///
/// 需要的状态都按值传进来、自己只读 AppStorage: 它挂在工具栏按钮旁边,
/// 不能依赖按类型注入的环境对象。
struct SearchResultLayoutEditor: View {
    /// 没配 AI 语义搜索时不列这一行: 开着它搜索页也不会多出任何东西。
    let showsIntelligentRow: Bool
    /// 没添加或停用了 Apple Music 源时同理。
    let showsAppleMusicRow: Bool
    /// 没添加或停用了可实时搜索的媒体服务器源时不列这一行。
    var showsServerSearchRow = false
    var showsRadioRow = true
    var showsSpokenWordRow = true
    /// 没有环境音(或关了单独归类)时不列这一行。
    var showsAmbientRow = false

    @AppStorage(SearchReopenBehavior.storageKey) private var behavior: SearchReopenBehavior = .resume
    @AppStorage(SearchResultSectionLayout.orderKey) private var orderRawValue = ""
    @AppStorage(SearchResultSectionLayout.hiddenKey) private var hiddenRawValue = ""
    @AppStorage(AppleMusicFeatureSettings.catalogSearchEnabledKey)
    private var appleMusicCatalogSearchEnabled = true
    @AppStorage(ServerSearchFeatureSettings.enabledKey)
    private var serverSearchEnabled = false
    @AppStorage(ServerSearchFeatureSettings.sourceOverridesKey)
    private var serverSearchSourceOverrides = ""
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SearchResultDisplayMode.storageKey) private var displayMode: SearchResultDisplayMode = .continuous
    #endif

    private var order: [SearchResultSection] {
        SearchResultSectionLayout.decodeOrder(orderRawValue)
    }

    private var hidden: Set<SearchResultSection> {
        SearchResultSectionLayout.decodeHidden(hiddenRawValue)
    }

    private var displayed: [SearchResultSection] {
        order.filter { section in
            switch section {
            case .intelligent: showsIntelligentRow
            case .appleMusic: showsAppleMusicRow
            case .serverSearch: showsServerSearchRow
            case .radio: showsRadioRow
            case .spokenWord: showsSpokenWordRow
            case .ambient: showsAmbientRow
            default: true
            }
        }
    }

    private var isDefault: Bool {
        guard behavior == .resume else { return false }
        let sectionsAreDefault = order == SearchResultSectionLayout.defaultOrder && hidden.isEmpty
        #if os(iOS)
        return sectionsAreDefault && displayMode == .continuous
        #else
        return sectionsAreDefault
        #endif
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    private var behaviorPicker: some View {
        Picker("search_behavior", selection: $behavior) {
            Text("search_behavior_clear").tag(SearchReopenBehavior.clear)
            Text("search_behavior_resume").tag(SearchReopenBehavior.resume)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("search.layout.behavior")
    }

    #if os(iOS)
    private var iosBody: some View {
        NavigationStack {
            List {
                Section("songs_display_mode") {
                    Picker("songs_display_mode", selection: $displayMode) {
                        ForEach(SearchResultDisplayMode.allCases, id: \.self) { mode in
                            Text(LocalizedStringKey(mode.titleKey)).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .accessibilityIdentifier("search.layout.displayMode")
                }

                Section("search_behavior") {
                    behaviorPicker
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }

                Section {
                    ForEach(displayed) { section in
                        Toggle(isOn: visibilityBinding(for: section)) {
                            Label(section.title, systemImage: section.icon)
                        }
                        .disabled(!canToggle(section))
                        .accessibilityIdentifier("search.layout.section.\(section.rawValue)")
                    }
                    .onMove(perform: move)
                } header: {
                    Text("search_layout_order_visibility")
                } footer: {
                    Text("search_layout_footer")
                }

                Section {
                    Button("search_layout_restore_default", action: restoreDefaults)
                        .disabled(isDefault)
                }
            }
            // 常驻编辑态, 拖动把手一眼可见, 不必先长按才发现能排。
            .environment(\.editMode, .constant(.active))
            .navigationTitle(Text("search_layout_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
            // 矮屏（iPhone SE、iPhone Duo 外屏）上半屏只放得下五六行，页脚与「恢复默认」落在折下，
            // 这时改停在装得下整张表的高度；普通 iPhone 仍是半屏。
            .pmSheetSymmetricMargins()
            .pmFitsContentInSheet()
        }
    }
    #endif

    #if os(macOS)
    private var macBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("search_layout_title")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PMColor.text)

            VStack(alignment: .leading, spacing: 6) {
                Text("search_behavior")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PMColor.textFaint)
                behaviorPicker
            }

            Divider()

            Text("search_layout_order_visibility")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(PMColor.textFaint)
            VStack(spacing: 2) {
                ForEach(Array(displayed.enumerated()), id: \.element) { index, section in
                    HStack(spacing: 8) {
                        Toggle(isOn: visibilityBinding(for: section)) {
                            Label(section.title, systemImage: section.icon)
                                .labelStyle(.titleAndIcon)
                        }
                        .toggleStyle(.checkbox)
                        .disabled(!canToggle(section))

                        Spacer(minLength: 12)

                        Button {
                            move(from: IndexSet(integer: index), to: index - 1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(index == 0)
                        .accessibilityLabel(Text("search_layout_move_up"))

                        Button {
                            move(from: IndexSet(integer: index), to: index + 2)
                        } label: {
                            Image(systemName: "chevron.down")
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(index == displayed.count - 1)
                        .accessibilityLabel(Text("search_layout_move_down"))
                    }
                    .padding(.vertical, 3)
                }
            }

            Text("search_layout_footer")
                .font(.caption)
                .foregroundStyle(PMColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Spacer(minLength: 0)
                Button("search_layout_restore_default", action: restoreDefaults)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isDefault)
            }
        }
        .font(.system(size: 11.5))
        .padding(16)
        .frame(width: 320)
        .background(PMColor.bg)
    }
    #endif

    private func isShown(_ section: SearchResultSection) -> Bool {
        switch section {
        case .appleMusic: appleMusicCatalogSearchEnabled
        case .serverSearch:
            serverSearchEnabled || ServerSearchFeatureSettings.hasAnyExplicitlyEnabledSource(in: serverSearchSourceOverrides)
        default: !hidden.contains(section)
        }
    }

    private func canToggle(_ section: SearchResultSection) -> Bool {
        !isShown(section) || !section.isLocal
            || displayed.contains { $0 != section && $0.isLocal && isShown($0) }
    }

    private func visibilityBinding(for section: SearchResultSection) -> Binding<Bool> {
        Binding(
            snapshot: isShown(section),
            set: { isShown in
                if section == .appleMusic {
                    appleMusicCatalogSearchEnabled = isShown
                    return
                }
                if section == .serverSearch {
                    serverSearchEnabled = isShown
                    if isShown {
                        serverSearchSourceOverrides = ServerSearchFeatureSettings.clearedExplicitlyDisabledSources(
                            in: serverSearchSourceOverrides
                        )
                    } else {
                        serverSearchSourceOverrides = ServerSearchFeatureSettings.clearedExplicitlyEnabledSources(
                            in: serverSearchSourceOverrides
                        )
                    }
                    return
                }
                var updated = hidden
                if isShown {
                    updated.remove(section)
                } else {
                    guard SearchResultSectionLayout.canHide(section, hidden: updated) else { return }
                    updated.insert(section)
                }
                hiddenRawValue = SearchResultSectionLayout.encodeHidden(updated)
            }
        )
    }

    private func move(from source: IndexSet, to destination: Int) {
        orderRawValue = SearchResultSectionLayout.encodeOrder(
            SearchResultSectionLayout.reordering(
                order,
                displayed: displayed,
                fromOffsets: source,
                toOffset: destination
            )
        )
    }

    private func restoreDefaults() {
        behavior = .resume
        orderRawValue = ""
        hiddenRawValue = ""
        #if os(iOS)
        displayMode = .continuous
        #endif
    }
}
