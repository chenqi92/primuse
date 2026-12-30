import SwiftUI
import PrimuseKit

#if os(iOS)
/// 首页编辑：把首页本身嵌进来，每个区块套一条操作条。
///
/// 用的是环境里那份首页模型，不是新建一个 —— 编辑时看到的必须就是用户首页的
/// 真实内容和真实快照，另起一份会显示出不一样的东西。
///
/// 顶部三项操作：方案切换（默认首页与各套自由排版按名字切换）、调整顺序、自定义（当前方案的设置与新建方案）。
/// 长按编辑页里的任意区块也会打开调整顺序面板，并定位到那一块。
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
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.pmIsPhoneIdiom) private var isPhoneIdiom
    @Environment(\.pmWindowCanvasSize) private var windowCanvasSize
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    /// 自由排版编辑页滚动区的尺寸,和首页量的是同一块地方。
    @State private var editorCanvasSize: CGSize = .zero
    @State private var showsCustomizeSheet = false
    @State private var arrangeRequest: HomeArrangeSheetRequest?
    @State private var blockRequest: HomeBlockSheetRequest?
    @State private var spokenWordBooks = SpokenWordBooksModel()

    private var freeformWorkspace: HomeFreeformWorkspace {
        HomeFreeformWorkspace.decode(freeformRawValue)
    }

    var body: some View {
        let workspace = freeformWorkspace
        // 展开时系统会给尾侧工具再留出一列，挤窄预览，编辑器算出的列数和默认条目数也会跟着变。
        let inlineTools = verticalBarEdge != nil && canvasTraits.isUnfoldedPhone
        // 顶栏和几张面板挂在这一层外面，换方案时只换里面的页面。不用 Group：它的修饰符是分给里面每一种页面的，
        // 换一次页面，顶栏上那颗菜单、正开着的面板都可能跟着重建。
        ZStack {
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
        .environment(\.homeArrangeRequest, { id in
            arrangeRequest = HomeArrangeSheetRequest(focusedID: id)
        })
        .navigationTitle("interface_editor_home")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !inlineTools {
                ToolbarItemGroup(placement: .topBarTrailing) { editorActions }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if inlineTools {
                HStack(spacing: 4) {
                    Spacer()
                    editorActions
                }
                .buttonStyle(.borderless)
                .controlSize(.large)
                .padding(.horizontal, 20)
                .frame(minHeight: 44)
                .background(.bar)
            }
        }
        .sheet(isPresented: $showsCustomizeSheet) {
            HomeLayoutSchemeSettingsSheet(onRestoreClassicDefaults: restoreClassicDefaults)
        }
        .sheet(item: $arrangeRequest) { request in
            if workspace.isFreeformActive {
                HomeFreeformArrangeSheet(focusedID: request.focusedID)
            } else {
                HomeClassicArrangeSheet(focusedID: request.focusedID)
            }
        }
        .sheet(item: $blockRequest) { request in
            HomeFreeformBlockEditorSheet(initialBlock: request.block) { saved in
                mutateScheme(request.schemeID) { $0.replaceBlock(saved) }
            }
        }
    }

    @ViewBuilder
    private var editorActions: some View {
        HomeFreeformSchemeMenuButton(workspaceRawValue: $freeformRawValue)

        Button {
            arrangeRequest = HomeArrangeSheetRequest(focusedID: nil)
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(Text(HomeFreeformText.string("home_arrange_title")))
        .accessibilityIdentifier("interfaceEditor.home.arrange")

        Button {
            showsCustomizeSheet = true
        } label: {
            Image(systemName: "slider.horizontal.3")
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(Text(HomeFreeformText.string("home_freeform_customize")))
        .accessibilityIdentifier("interfaceEditor.home.customize")
    }

    /// 自由排版的预览按首页同一套判断取尺寸档位、排法与网格列数,才和真首页一个样。
    private var canvasTraits: HomeCanvasTraits {
        let canvas = windowCanvasSize ?? editorCanvasSize
        return HomeCanvasTraits(
            isPhone: isPhoneIdiom,
            isRegularWidth: sizeClass == .regular,
            isCompactHeight: heightClass.isCompact,
            width: Double(canvas.width),
            height: Double(canvas.height)
        )
    }

    private func freeformEditorBody(scheme: HomeFreeformScheme) -> some View {
        let canvas = canvasTraits
        let context = homeModel.map { HomeFreeformSnapshotContext(iosSnapshot: $0.snapshot) }
            ?? HomeFreeformSnapshotContext()
        return ScrollView {
            SpokenWordLibraryContent(showsPlaceholderUntilPrepared: false, model: spokenWordBooks) { books in
                HomeFreeformCanvasView(
                    scheme: scheme,
                    snapshot: context,
                    books: books,
                    editorMode: true,
                    usesWideMetrics: canvas.usesLargeCoverMetrics,
                    isCompactHeight: canvas.isCompactHeight,
                    allowsWideArrangement: canvas.isWide,
                    gridCanvas: canvas.grid,
                    cardSurface: Color(uiColor: .secondarySystemBackground),
                    onOpenSlice: { _ in },
                    onUpdateScheme: { mutation in
                        mutateScheme(scheme.id, mutation)
                    },
                    onRequestAddBlock: { blockRequest = HomeBlockSheetRequest(schemeID: scheme.id, block: nil) },
                    onRequestEditBlock: { blockRequest = HomeBlockSheetRequest(schemeID: scheme.id, block: $0) }
                )
                .padding(.vertical, 12)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { editorCanvasSize = $0 }
        .spokenWordBooksRefresh(model: spokenWordBooks)
    }

    /// 默认首页的「恢复默认」：顺序、各块样式、封面大小、主视觉样式、显隐开关和收藏里的「我喜欢」都放回来。
    private func restoreClassicDefaults() {
        sectionOrderRawValue = HomeSectionConfiguration.encode(HomeSectionConfiguration.defaultOrder)
        sectionLayoutRawValue = ""
        // 各块的封面大小在上面那份布局里;老版本的全局大小也放回「大」,否则没单独调过的块还跟着它。
        legacyCoverSize = .large
        heroStyle = .carousel
        // 关掉的区块重新显示,收藏里拿掉的「我喜欢」放回来:只恢复顺序和样式的话,
        // 删过东西的人点了这里什么也看不出变化。
        HomeView.restoreDefaultSectionVisibility()
        FavoriteCollectionStore.shared.restoreDefaultEntries(library: library)
    }

    /// 按编号找到那一套方案再改，不认「现在用着的那一套」（见 `HomeFreeformWorkspace.editing`）。
    private func mutateScheme(_ id: String, _ mutation: (inout HomeFreeformScheme) -> Void) {
        guard let next = HomeFreeformWorkspace.editing(freeformRawValue, schemeID: id, mutation) else { return }
        freeformRawValue = next
    }
}

/// 打开一次「调整顺序」面板;`focusedID` 是长按的那一块,从按钮打开时为 nil。
struct HomeArrangeSheetRequest: Identifiable {
    let id = UUID()
    let focusedID: String?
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
