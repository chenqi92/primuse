#if os(macOS)
import PrimuseKit
import SwiftUI

/// macOS「设置 › 外观 › 首页」的布局方案切换行与自由区块管理组。
///
/// 切换菜单只列「默认首页」和各套方案的名字;新建、改名、复制、删除方案和每套方案自己的设置在「自定义」面板里。
struct MacHomeFreeformModeRow: View {
    @AppStorage(HomeFreeformWorkspace.storageKey) private var workspaceRawValue = ""
    @State private var showsCustomizeSheet = false

    var body: some View {
        MacSTGroup {
            MacSTRow(
                HomeFreeformText.string("home_freeform_layout_scheme_label"),
                divider: false
            ) {
                HStack(spacing: 8) {
                    HomeFreeformSchemeMenuButton(workspaceRawValue: $workspaceRawValue)
                    MacSTButton(
                        title: HomeFreeformText.string("home_freeform_customize"),
                        systemImage: "slider.horizontal.3"
                    ) {
                        showsCustomizeSheet = true
                    }
                    .accessibilityIdentifier("interfaceEditor.home.customize")
                }
            }
            .settingsAnchor("home.freeformMode")
        }
        .sheet(isPresented: $showsCustomizeSheet) {
            // Mac 的默认首页在设置别处恢复默认,这里不再放一份。
            HomeLayoutSchemeSettingsSheet(onRestoreClassicDefaults: nil)
        }
    }
}

struct MacHomeFreeformBlocksSettingsGroup: View {
    @AppStorage(HomeFreeformWorkspace.storageKey) private var workspaceRawValue = ""
    @State private var blockRequest: HomeBlockSheetRequest?
    @State private var rowHeight: CGFloat = 40

    private var workspace: HomeFreeformWorkspace {
        HomeFreeformWorkspace.decode(workspaceRawValue)
    }

    var body: some View {
        if let scheme = workspace.activeFreeformScheme {
            MacSTGroup {
                MacSTRow(
                    scheme.name,
                    hint: scheme.blocks.contains { $0.displayStyle == .editorial } ? HomeFreeformText.string("home_editorial_hint") : nil,
                    divider: false
                ) {
                    MacSTButton(
                        title: HomeFreeformText.string("home_freeform_add_block"),
                        systemImage: "plus"
                    ) {
                        blockRequest = HomeBlockSheetRequest(schemeID: scheme.id, block: nil)
                    }
                }

                ForEach(Array(scheme.blocks.enumerated()), id: \.element.id) { index, block in
                    MacSTRow(HomeFreeformDataResolver.defaultTitle(for: block)) {
                        HStack(spacing: 8) {
                            let styles = HomeFreeformPolicy.supportedStyles(for: block.source, showsPlaylistSongs: block.showsPlaylistSongs)
                            if !styles.isEmpty {
                                Menu {
                                    ForEach(styles) { style in
                                        Button(HomeFreeformText.string(style.titleKey)) {
                                            mutateScheme(scheme.id) {
                                                $0.updateBlock(id: block.id) { b in
                                                    b.displayStyle = style
                                                    b.rowCount = HomeFreeformPolicy.defaultRows(for: style)
                                                    b.columnCount = HomeFreeformPolicy.defaultColumns(for: style)
                                                    b.itemLimit = HomeFreeformPolicy.clampedItemLimit(b.itemLimit, style: style)
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    Label(
                                        HomeFreeformText.string(block.displayStyle.titleKey),
                                        systemImage: block.displayStyle.icon
                                    )
                                    .font(.caption)
                                }
                                .frame(width: 112)
                            }

                            // 窗口够宽时这一块占整行还是半栏;跟随方案时按方案的宽屏排布。
                            Menu {
                                Picker(HomeFreeformText.string("home_wide_span_label"), selection: Binding(
                                    get: { block.wideSpan },
                                    set: { span in mutateScheme(scheme.id) { $0.updateBlock(id: block.id) { $0.wideSpan = span } } }
                                )) {
                                    ForEach(HomeWideSpan.allCases) { span in
                                        Text(HomeFreeformText.string(span.titleKey)).tag(span)
                                    }
                                }
                                .pickerStyle(.inline)
                            } label: {
                                Image(systemName: block.wideSpan.icon)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help(HomeFreeformText.string("home_wide_span_label"))

                            Button {
                                blockRequest = HomeBlockSheetRequest(schemeID: scheme.id, block: block)
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                            }
                            .buttonStyle(.borderless)

                            Button(role: .destructive) {
                                mutateScheme(scheme.id) { $0.removeBlock(id: block.id) }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)

                            MacSTToggle(isOn: Binding(
                                get: { block.isVisible },
                                set: { visible in
                                    mutateScheme(scheme.id) { $0.updateBlock(id: block.id) { $0.isVisible = visible } }
                                }
                            ))
                        }
                    }
                    .padding(.leading, 26)
                    .overlay(alignment: .leading) {
                        MacScraperReorderHandle(
                            index: index,
                            sourceCount: scheme.blocks.count,
                            move: { moveBlocks(in: scheme.id, $0, $1) },
                            rowStep: max(rowHeight, 24)
                        )
                        .frame(width: 18, height: 22)
                        .padding(.leading, 12)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if index == 0 { rowHeight = height }
                    }
                }
            }
            .sheet(item: $blockRequest) { request in
                HomeFreeformBlockEditorSheet(initialBlock: request.block) { saved in
                    mutateScheme(request.schemeID) { $0.replaceBlock(saved) }
                }
            }
        }
    }

    /// 行上的按钮改画着这一行的那一套,面板存下来的改打开时那一套,都不认「现在用着的那一套」
    /// (见 `HomeFreeformWorkspace.editing`)。
    private func mutateScheme(_ id: String, _ transform: (inout HomeFreeformScheme) -> Void) {
        guard let next = HomeFreeformWorkspace.editing(workspaceRawValue, schemeID: id, transform) else { return }
        workspaceRawValue = next
    }

    /// 拖到一半换了方案,手柄还是抓着原来那一行:排的仍是它那一套。那一套的区块可能已经被别的设备删掉几块,
    /// 下标照画面上的来就会越界;对不上的下标跳过。
    private func moveBlocks(in schemeID: String, _ source: IndexSet, _ destination: Int) {
        mutateScheme(schemeID) { scheme in
            scheme.blocks = HomeArrangeOrderPolicy.moving(scheme.blocks, fromOffsets: source, toOffset: destination)
        }
    }
}
#endif
