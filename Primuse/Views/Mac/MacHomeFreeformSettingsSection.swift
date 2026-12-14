#if os(macOS)
import PrimuseKit
import SwiftUI

/// macOS「设置 › 外观 › 首页」的布局方案切换行与自由区块管理组。
struct MacHomeFreeformModeRow: View {
    @AppStorage(HomeFreeformWorkspace.storageKey) private var workspaceRawValue = ""
    @State private var dialogs = HomeFreeformSchemeDialogState()

    private var workspace: HomeFreeformWorkspace {
        HomeFreeformWorkspace.decode(workspaceRawValue)
    }

    var body: some View {
        MacSTGroup {
            MacSTRow(
                HomeFreeformText.string("home_freeform_layout_scheme_label"),
                divider: false
            ) {
                HomeFreeformSchemeMenuButton(
                    workspaceRawValue: $workspaceRawValue,
                    onRequestCreateScheme: { usesStarter in
                        dialogs.beginCreate(usesStarter: usesStarter, existingCount: workspace.schemes.count)
                    },
                    onRequestRenameScheme: { dialogs.beginRename($0) },
                    onRequestDeleteScheme: { dialogs.beginDelete($0) }
                )
            }
            .settingsAnchor("home.freeformMode")
        }
        .modifier(HomeFreeformSchemeDialogsModifier(dialogs: dialogs, workspaceRawValue: $workspaceRawValue))
    }
}

struct MacHomeFreeformBlocksSettingsGroup: View {
    @AppStorage(HomeFreeformWorkspace.storageKey) private var workspaceRawValue = ""
    @State private var showsAddSheet = false
    @State private var editingBlock: HomeFreeformBlock?
    @State private var rowHeight: CGFloat = 40

    private var workspace: HomeFreeformWorkspace {
        HomeFreeformWorkspace.decode(workspaceRawValue)
    }

    var body: some View {
        if let scheme = workspace.activeFreeformScheme {
            MacSTGroup {
                MacSTRow(
                    scheme.name,
                    divider: false
                ) {
                    MacSTButton(
                        title: HomeFreeformText.string("home_freeform_add_block"),
                        systemImage: "plus"
                    ) {
                        showsAddSheet = true
                    }
                }

                ForEach(Array(scheme.blocks.enumerated()), id: \.element.id) { index, block in
                    MacSTRow(HomeFreeformDataResolver.defaultTitle(for: block)) {
                        HStack(spacing: 8) {
                            let styles = HomeFreeformPolicy.supportedStyles(for: block.source)
                            if !styles.isEmpty {
                                Menu {
                                    ForEach(styles) { style in
                                        Button(HomeFreeformText.string(style.titleKey)) {
                                            mutateScheme {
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

                            Button {
                                editingBlock = block
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                            }
                            .buttonStyle(.borderless)

                            Button(role: .destructive) {
                                mutateScheme { $0.removeBlock(id: block.id) }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)

                            MacSTToggle(isOn: Binding(
                                get: { block.isVisible },
                                set: { visible in
                                    mutateScheme { $0.updateBlock(id: block.id) { $0.isVisible = visible } }
                                }
                            ))
                        }
                    }
                    .padding(.leading, 26)
                    .overlay(alignment: .leading) {
                        MacScraperReorderHandle(
                            index: index,
                            sourceCount: scheme.blocks.count,
                            move: moveBlocks,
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
            .sheet(isPresented: $showsAddSheet) {
                HomeFreeformBlockEditorSheet(initialBlock: nil) { newBlock in
                    mutateScheme { $0.addBlock(newBlock) }
                }
            }
            .sheet(item: $editingBlock) { target in
                HomeFreeformBlockEditorSheet(initialBlock: target) { updated in
                    mutateScheme { $0.replaceBlock(updated) }
                }
            }
        }
    }

    private func mutateScheme(_ transform: (inout HomeFreeformScheme) -> Void) {
        var next = HomeFreeformWorkspace.decode(workspaceRawValue)
        next.updateActiveScheme(transform)
        workspaceRawValue = next.encoded()
    }

    private func moveBlocks(_ source: IndexSet, _ destination: Int) {
        mutateScheme { scheme in
            scheme.blocks.move(fromOffsets: source, toOffset: destination)
        }
    }
}
#endif
