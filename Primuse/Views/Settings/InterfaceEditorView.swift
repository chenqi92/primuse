import SwiftUI
import PrimuseKit

#if os(iOS)
/// 首页编辑：把首页本身嵌进来，每个区块套一条操作条。
///
/// 用的是环境里那份首页模型，不是新建一个 —— 编辑时看到的必须就是用户首页的
/// 真实内容和真实快照，另起一份会显示出不一样的东西。
struct HomeInterfaceEditor: View {
    // 可选取值：环境里没有首页模型时（理论上不会发生，设置页就挂在首页那棵树
    // 下面）宁可给一句提示，也不要因为强制解包直接崩在设置里。
    @Environment(HomeView.Model.self) private var homeModel: HomeView.Model?
    @Environment(MusicLibrary.self) private var library
    @AppStorage(HomeSectionConfiguration.orderKey) private var sectionOrderRawValue = ""
    @AppStorage(HomeSectionLayoutConfiguration.storageKey) private var sectionLayoutRawValue = ""
    @AppStorage(HomeCoverSize.legacyStorageKey) private var legacyCoverSize: HomeCoverSize = .large
    @AppStorage(HomeHeroStyle.storageKey) private var heroStyle: HomeHeroStyle = .carousel
    @AppStorage(HomeFreeformWorkspace.storageKey) private var freeformRawValue = ""
    @State private var showsRestoreConfirm = false
    @State private var schemeDialogs = HomeFreeformSchemeDialogState()
    @State private var showsAddBlockSheet = false
    @State private var editingBlock: HomeFreeformBlock?
    @State private var spokenWordBooks = SpokenWordBooksModel()

    private var freeformWorkspace: HomeFreeformWorkspace {
        HomeFreeformWorkspace.decode(freeformRawValue)
    }

    var body: some View {
        let workspace = freeformWorkspace
        Group {
            if let activeScheme = workspace.activeFreeformScheme {
                freeformEditorBody(scheme: activeScheme)
            } else if let homeModel {
                HomeView(model: homeModel, openLibrarySongs: {}, editorMode: true)
            } else {
                ContentUnavailableView(
                    "interface_editor_home",
                    systemImage: "house",
                    description: Text("interface_editor_unavailable")
                )
            }
        }
        .navigationTitle("interface_editor_home")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                HomeFreeformSchemeMenuButton(
                    workspaceRawValue: $freeformRawValue,
                    onRequestCreateScheme: { usesStarter in
                        schemeDialogs.beginCreate(
                            usesStarter: usesStarter,
                            existingCount: freeformWorkspace.schemes.count
                        )
                    },
                    onRequestRenameScheme: { schemeDialogs.beginRename($0) },
                    onRequestDeleteScheme: { schemeDialogs.beginDelete($0) }
                )

                if workspace.activeFreeformScheme != nil {
                    Button {
                        showsAddBlockSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityIdentifier("interfaceEditor.home.addFreeformBlock")
                } else {
                    Button(role: .destructive) {
                        showsRestoreConfirm = true
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .accessibilityLabel(Text("home_settings_restore_all"))
                    .accessibilityIdentifier("interfaceEditor.home.restore")
                    // 挂在工具栏的按钮上，弹框从按钮长出来。
                    .confirmationDialog(
                        "home_settings_restore_all",
                        isPresented: $showsRestoreConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("home_settings_restore_all", role: .destructive) {
                            sectionOrderRawValue = HomeSectionConfiguration.encode(
                                HomeSectionConfiguration.defaultOrder
                            )
                            sectionLayoutRawValue = ""
                            // 各块的封面大小在上面那份布局里;老版本的全局大小也放回「大」,否则没单独调过的块还跟着它。
                            legacyCoverSize = .large
                            heroStyle = .carousel
                            // 关掉的区块重新显示,收藏里拿掉的「我喜欢」放回来:只恢复顺序和样式的话,
                            // 删过东西的人点了这里什么也看不出变化。
                            HomeView.restoreDefaultSectionVisibility()
                            FavoriteCollectionStore.shared.restoreDefaultEntries(library: library)
                        }
                        Button("cancel", role: .cancel) {}
                    } message: {
                        Text("home_settings_restore_all_message")
                    }
                }
            }
        }
        .modifier(HomeFreeformSchemeDialogsModifier(dialogs: schemeDialogs, workspaceRawValue: $freeformRawValue))
        .sheet(isPresented: $showsAddBlockSheet) {
            HomeFreeformBlockEditorSheet(initialBlock: nil) { newBlock in
                mutateActiveScheme { $0.addBlock(newBlock) }
            }
        }
        .sheet(item: $editingBlock) { block in
            HomeFreeformBlockEditorSheet(initialBlock: block) { updated in
                mutateActiveScheme { $0.replaceBlock(updated) }
            }
        }
    }

    private func freeformEditorBody(scheme: HomeFreeformScheme) -> some View {
        let context = homeModel.map { HomeFreeformSnapshotContext(iosSnapshot: $0.snapshot) }
            ?? HomeFreeformSnapshotContext()
        return ScrollView {
            SpokenWordLibraryContent(showsPlaceholderUntilPrepared: false, model: spokenWordBooks) { books in
                HomeFreeformCanvasView(
                    scheme: scheme,
                    snapshot: context,
                    books: books,
                    editorMode: true,
                    cardSurface: Color(uiColor: .secondarySystemBackground),
                    onOpenSlice: { _ in },
                    onUpdateScheme: { updated in
                        mutateActiveScheme { $0 = updated }
                    },
                    onRequestAddBlock: { showsAddBlockSheet = true },
                    onRequestEditBlock: { editingBlock = $0 }
                )
                .padding(.vertical, 12)
            }
        }
        .spokenWordBooksRefresh(model: spokenWordBooks)
    }

    private func mutateActiveScheme(_ mutation: (inout HomeFreeformScheme) -> Void) {
        var next = HomeFreeformWorkspace.decode(freeformRawValue)
        next.updateActiveScheme(mutation)
        freeformRawValue = next.encoded()
    }
}
#endif

/// 艺人页各区块的先后与显隐(#549)。艺人页「⋯ › 调整区块」和「设置 › 资料库」都打开这一张。
///
/// iPhone / iPad 是常驻编辑态的列表(拖动把手、开关),和播客页「调整区块」同一种做法;Mac 是
/// 「设置 › 外观」里那一组(`MacArtistPageSectionsGroup`)放进一张表里。只列这一端有的块,
/// 别的块的位置与开关原样留着(见 `ArtistPageSectionLayout`)。按值读写 AppStorage,不依赖环境对象。
struct ArtistPageSectionsEditor: View {
    #if os(iOS)
    @AppStorage(ArtistPageSectionLayout.storageKey) private var rawValue = ""
    #endif
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(macOS)
        VStack(alignment: .trailing, spacing: 16) {
            MacArtistPageSectionsGroup()
            Button("done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(20)
        .frame(width: 460)
        #else
        iosBody
        #endif
    }

    #if os(iOS)
    private var layout: ArtistPageSectionLayout { .decode(rawValue) }

    private var iosBody: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(layout.sections(on: .iOS)) { section in
                        Toggle(isOn: Binding(
                            get: { layout.isVisible(section) },
                            set: { visible in update { $0.setVisible(visible, for: section) } }
                        )) {
                            Label(LocalizedStringKey(section.titleKey), systemImage: section.icon)
                        }
                    }
                    .onMove { source, destination in
                        update { $0.move(fromOffsets: source, toOffset: destination, on: .iOS) }
                    }
                } header: {
                    SettingsInfoHeader("artist_sections_settings_label") {
                        Text("artist_sections_footer")
                    }
                }

                Section {
                    Button("library_sections_restore_default_order") { rawValue = "" }
                        .disabled(layout.isDefault)
                }
            }
            // 常驻编辑态, 拖动把手一眼可见, 不必先长按才发现能排。
            .environment(\.editMode, .constant(.active))
            .navigationTitle(Text("artist_sections_settings_label"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
            .pmSheetSymmetricMargins()
            .pmFitsContentInSheet()
        }
    }

    private func update(_ change: (inout ArtistPageSectionLayout) -> Void) {
        var updated = layout
        change(&updated)
        rawValue = updated.encoded
    }
    #endif
}

#if os(macOS)
/// Mac「设置 › 外观」里资料库分类下面那一组,艺人页「更多 › 调整区块」的表里也是它。
/// 和资料库分类同一种做法:拖左侧手柄排序,右侧开关管显不显示。Mac 艺人页没有「最新发行」,不列。
struct MacArtistPageSectionsGroup: View {
    @AppStorage(ArtistPageSectionLayout.storageKey) private var rawValue = ""
    /// 一行的实际高度, 拖动手柄按它换算「挪了几行」。
    @State private var rowHeight: CGFloat = 40

    private var layout: ArtistPageSectionLayout { .decode(rawValue) }

    var body: some View {
        let current = layout
        let rows = current.sections(on: .macOS)
        MacSTGroup {
            MacSTRow(
                String(localized: "artist_sections_settings_label"),
                hint: String(localized: "artist_sections_footer"),
                hintLineLimit: 3,
                divider: false
            ) {
                MacSTButton(title: String(localized: "library_sections_restore_default_order")) {
                    pmWithAnimation(.list) { rawValue = "" }
                }
                .disabled(current.isDefault)
            }
            .settingsAnchor("library.artistSections")

            ForEach(Array(rows.enumerated()), id: \.element) { index, section in
                MacSTRow(NSLocalizedString(section.titleKey, comment: "")) {
                    MacSTToggle(isOn: Binding(
                        get: { layout.isVisible(section) },
                        set: { visible in update { $0.setVisible(visible, for: section) } }
                    ))
                }
                .padding(.leading, 26)
                .overlay(alignment: .leading) {
                    MacScraperReorderHandle(
                        index: index,
                        sourceCount: rows.count,
                        move: moveRows,
                        rowStep: max(rowHeight, 24)
                    )
                    .frame(width: 18, height: 22)
                    .padding(.leading, 12)
                    .help(Lz("Drag to Reorder"))
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if index == 1 { rowHeight = height }
                }
                .accessibilityAction(named: Text("home_edit_move_up")) {
                    moveRow(at: index, by: -1)
                }
                .accessibilityAction(named: Text("home_edit_move_down")) {
                    moveRow(at: index, by: 1)
                }
            }
        }
    }

    private func update(_ change: (inout ArtistPageSectionLayout) -> Void) {
        var updated = layout
        change(&updated)
        let encoded = updated.encoded
        guard encoded != rawValue else { return }
        pmWithAnimation(.list) { rawValue = encoded }
    }

    private func moveRows(_ source: IndexSet, _ destination: Int) {
        update { $0.move(fromOffsets: source, toOffset: destination, on: .macOS) }
    }

    private func moveRow(at index: Int, by offset: Int) {
        let destination = index + offset
        guard layout.sections(on: .macOS).indices.contains(destination) else { return }
        moveRows(IndexSet(integer: index), destination > index ? destination + 1 : destination)
    }
}
#endif
