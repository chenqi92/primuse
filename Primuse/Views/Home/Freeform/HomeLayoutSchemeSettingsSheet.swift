#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 「设置 › 外观 › 首页」右上角「自定义」面板。
///
/// 上半是正在用的那一套:自由排版方案可以改名、开关顶部元素、选宽屏排布、复制或删除;默认首页能选宽屏排布、恢复默认。
/// 下半是全部方案和新建方案。新建的示例方案按曲库里真实有的语种、流派、年代生成,不再塞写死的「国语流行」「粤语歌曲」。
struct HomeLayoutSchemeSettingsSheet: View {
    /// 默认首页的「恢复默认」。Mac 的默认首页另有自己的恢复入口,传 nil 时不显示。
    var onRestoreClassicDefaults: (() -> Void)?

    @AppStorage(HomeFreeformWorkspace.storageKey) private var workspaceRawValue = ""
    @AppStorage(HomeWideArrangement.storageKey) private var classicWideArrangement: HomeWideArrangement = .automatic
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library
    #if os(iOS)
    @Environment(\.appNavigationMode) private var navigationMode
    #endif

    private var canEditSpaceBar: Bool {
        #if os(iOS)
        navigationMode != .homeOnly
        #else
        true
        #endif
    }

    @State private var draftName = ""
    @State private var draftSchemeID: String?
    @State private var pendingDelete: HomeFreeformScheme?
    @State private var showsRestoreConfirm = false
    @State private var isGeneratingStarter = false

    private var workspace: HomeFreeformWorkspace {
        HomeFreeformWorkspace.decode(workspaceRawValue)
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            HStack {
                Text(HomeFreeformText.string("home_freeform_customize"))
                    .font(.headline)
                Spacer()
                Button(String(localized: "done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("home.scheme.done")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            form.formStyle(.grouped)
        }
        .frame(minWidth: 480, minHeight: 560)
        #else
        NavigationStack {
            form
                .navigationTitle(HomeFreeformText.string("home_freeform_customize"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "done")) { dismiss() }
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("home.scheme.done")
                    }
                }
        }
        .presentationDetents([.medium, .large])
        #endif
    }

    private var form: some View {
        let current = workspace
        return Form {
            if let scheme = current.activeFreeformScheme {
                freeformSchemeSection(scheme)
            } else {
                classicSection
            }
            Section(String(localized: "home_artist_style_title")) {
                HomeArtistStylePicker(cardsOnly: current.activeFreeformScheme != nil)
                    .padding(.vertical, 4)
            }
            allSchemesSection(current)
            newSchemeSection
        }
        .onAppear { syncDraftName(with: current.activeFreeformScheme) }
        .onChange(of: current.activeFreeformScheme?.id) { _, _ in
            syncDraftName(with: workspace.activeFreeformScheme)
        }
        .onDisappear { commitDraftName() }
        .confirmationDialog(
            HomeFreeformText.string("home_freeform_delete_scheme"),
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { scheme in
            Button(String(localized: "delete"), role: .destructive) {
                mutate { $0.deleteScheme(id: scheme.id) }
                pendingDelete = nil
            }
            .accessibilityIdentifier("home.scheme.confirmDelete")
            Button(String(localized: "cancel"), role: .cancel) { pendingDelete = nil }
        } message: { scheme in
            Text(scheme.name)
        }
    }

    // MARK: - 当前方案

    private func freeformSchemeSection(_ scheme: HomeFreeformScheme) -> some View {
        Section {
            TextField(HomeFreeformText.string("home_freeform_scheme_name_placeholder"), text: $draftName)
                .onSubmit { commitDraftName() }
                .submitLabel(.done)
                .accessibilityIdentifier("home.scheme.name")

            if canEditSpaceBar {
                Toggle(HomeFreeformText.string("home_freeform_show_space_bar"), isOn: Binding(
                    snapshot: scheme.showsSpaceFilterBar,
                    set: { value in mutate { $0.updateScheme(id: scheme.id) { $0.showsSpaceFilterBar = value } } }
                ))
            }
            Toggle(HomeFreeformText.string("home_freeform_show_classic_hero"), isOn: Binding(
                snapshot: scheme.showsClassicHero,
                set: { value in mutate { $0.updateScheme(id: scheme.id) { $0.showsClassicHero = value } } }
            ))
            Toggle(HomeFreeformText.string("home_freeform_show_header_play_buttons"), isOn: Binding(
                snapshot: scheme.showsHeaderPlayButtons,
                set: { value in mutate { $0.updateScheme(id: scheme.id) { $0.setAllHeaderPlayButtons(value) } } }
            ))
            .accessibilityIdentifier("home.scheme.showHeaderPlayButtons")

            wideArrangementPicker(selection: Binding(
                snapshot: scheme.wideArrangement,
                set: { value in mutate { $0.updateScheme(id: scheme.id) { $0.wideArrangement = value } } }
            ))

            Button {
                commitDraftName()
                mutate { ws in
                    let name = ws.nextSchemeName()
                    _ = ws.duplicateScheme(id: scheme.id, newName: name, activate: true)
                }
            } label: {
                Label(HomeFreeformText.string("home_freeform_duplicate_scheme"), systemImage: "plus.square.on.square")
            }
            .disabled(workspace.schemes.count >= HomeFreeformPolicy.maximumSchemeCount)

            Button(role: .destructive) {
                pendingDelete = scheme
            } label: {
                Label(HomeFreeformText.string("home_freeform_delete_scheme"), systemImage: "trash")
            }
            .accessibilityIdentifier("home.scheme.deleteActive")
        } header: {
            Text(HomeFreeformText.string("home_scheme_current_header"))
        } footer: {
            Text(HomeFreeformText.string("home_wide_arrangement_footer"))
        }
    }

    private var classicSection: some View {
        Section {
            LabeledContent(HomeFreeformText.string("home_scheme_current_header")) {
                Text(HomeFreeformText.string("home_freeform_mode_classic"))
            }
            // Mac 的默认首页是另一套版面(`MacHomeView`),这项只管 iPad 与 iPhone Duo。
            #if os(iOS)
            wideArrangementPicker(selection: $classicWideArrangement)
            #endif
            if let onRestoreClassicDefaults {
                Button(role: .destructive) {
                    showsRestoreConfirm = true
                } label: {
                    Label("home_settings_restore_all", systemImage: "arrow.counterclockwise")
                }
                .accessibilityIdentifier("interfaceEditor.home.restore")
                .confirmationDialog(
                    "home_settings_restore_all",
                    isPresented: $showsRestoreConfirm,
                    titleVisibility: .visible
                ) {
                    Button("home_settings_restore_all", role: .destructive) {
                        onRestoreClassicDefaults()
                        classicWideArrangement = .automatic
                        UserDefaults.standard.removeObject(forKey: HomeWideSpanOverrides.storageKey)
                    }
                    Button("cancel", role: .cancel) {}
                } message: {
                    Text("home_settings_restore_all_message")
                }
            }
        } footer: {
            #if os(iOS)
            Text(HomeFreeformText.string("home_wide_arrangement_footer"))
            #endif
        }
    }

    private func wideArrangementPicker(selection: Binding<HomeWideArrangement>) -> some View {
        Picker(selection: selection) {
            ForEach(HomeWideArrangement.allCases) { arrangement in
                Label(HomeFreeformText.string(arrangement.titleKey), systemImage: arrangement.icon)
                    .tag(arrangement)
            }
        } label: {
            Text(HomeFreeformText.string("home_wide_arrangement_label"))
        }
        .accessibilityIdentifier("home.scheme.wideArrangement")
    }

    // MARK: - 全部方案与新建

    private func allSchemesSection(_ current: HomeFreeformWorkspace) -> some View {
        Section(HomeFreeformText.string("home_scheme_all_header")) {
            schemeRow(
                title: HomeFreeformText.string("home_freeform_mode_classic"),
                icon: "house",
                isActive: current.activeMode == .classic
            ) {
                commitDraftName()
                mutate { $0.selectClassic() }
            }
            ForEach(current.schemes) { scheme in
                schemeRow(
                    title: scheme.name,
                    icon: "square.grid.2x2",
                    isActive: current.activeMode == .freeform(schemeID: scheme.id)
                ) {
                    commitDraftName()
                    mutate { $0.selectScheme(id: scheme.id) }
                }
            }
        }
    }

    private func schemeRow(title: String, icon: String, isActive: Bool, select: @escaping () -> Void) -> some View {
        Button(action: select) {
            HStack {
                Label(title, systemImage: icon)
                    .foregroundStyle(.primary)
                Spacer()
                if isActive {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .fontWeight(.semibold)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var newSchemeSection: some View {
        let isFull = workspace.schemes.count >= HomeFreeformPolicy.maximumSchemeCount
        return Section {
            Button {
                Task { await createStarterScheme() }
            } label: {
                HStack {
                    Label(HomeFreeformText.string("home_scheme_new_from_library"), systemImage: "sparkles.rectangle.stack")
                    Spacer()
                    if isGeneratingStarter {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(isGeneratingStarter || isFull)
            .accessibilityIdentifier("home.scheme.newStarter")

            Button {
                createScheme(blocks: [])
            } label: {
                Label(HomeFreeformText.string("home_scheme_new_blank"), systemImage: "plus.rectangle.on.rectangle")
            }
            .disabled(isGeneratingStarter || isFull)
            .accessibilityIdentifier("home.scheme.newBlank")
        } header: {
            Text(HomeFreeformText.string("home_scheme_new_header"))
        } footer: {
            Text(HomeFreeformText.string("home_scheme_new_footer"))
        }
    }

    private func createStarterScheme() async {
        isGeneratingStarter = true
        defer { isGeneratingStarter = false }
        let suggestions = await HomeFreeformLibrarySuggestionLoader.load(library: library)
        let blocks = HomeFreeformLibrarySuggestionPolicy.makeStarterBlocks(
            suggestions: suggestions,
            categoriesTitle: HomeFreeformText.string("home_freeform_library_categories_title"),
            recentlyPlayedTitle: HomeFreeformText.string(HomeFreeformDynamicFeedKind.recentlyPlayed.titleKey),
            recentAlbumsTitle: HomeFreeformText.string(HomeFreeformDynamicFeedKind.recentlyAddedAlbums.titleKey)
        )
        createScheme(blocks: blocks)
    }

    private func createScheme(blocks: [HomeFreeformBlock]) {
        commitDraftName()
        mutate { ws in
            ws.createScheme(name: ws.nextSchemeName(), blocks: blocks, activate: true)
        }
    }

    // MARK: - 存档

    private func syncDraftName(with scheme: HomeFreeformScheme?) {
        draftSchemeID = scheme?.id
        draftName = scheme?.name ?? ""
    }

    /// 名字在离开输入框、换方案或关面板时才写回去:边打边写的话,删光重打的那一下会被「名字不能为空」弹回原名。
    private func commitDraftName() {
        guard let id = draftSchemeID else { return }
        mutate { $0.renameScheme(id: id, name: draftName) }
    }

    private func mutate(_ transform: (inout HomeFreeformWorkspace) -> Void) {
        var next = HomeFreeformWorkspace.decode(workspaceRawValue)
        transform(&next)
        let encoded = next.encoded()
        guard encoded != workspaceRawValue else { return }
        workspaceRawValue = encoded
    }
}

/// 读曲库里真实有的语种、流派、年代,交给 `HomeFreeformLibrarySuggestionPolicy` 排出建议。
/// 语种与年代走目录的后台读连接(有上限的扫描,不驻留整库),流派是现成的流派列表。
@MainActor
enum HomeFreeformLibrarySuggestionLoader {
    static func load(library: MusicLibrary, limit: Int = 12) async -> [HomeFreeformLibrarySuggestion] {
        let genres = (try? await library.loadCatalogGenres()) ?? []
        var dimensions = LibraryFreeformDimensionsSnapshot()
        if let reader = PlaybackCatalogAccess.reader(for: library),
           let snapshot = try? await reader.read({ try $0.freeformDimensionsSnapshot(limitPerDimension: 24) }) {
            dimensions = snapshot
        }
        return HomeFreeformLibrarySuggestionPolicy.suggestions(
            languages: dimensions.languages,
            genres: genres,
            decades: dimensions.decades,
            limit: limit
        )
    }
}
#endif
