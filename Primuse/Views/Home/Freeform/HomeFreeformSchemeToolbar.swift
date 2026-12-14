#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 「设置 › 外观 › 首页」右上角的布局方案切换菜单按钮(纯值与绑定输入,不读取必需的环境对象,满足 toolbar-environment 关卡)。
struct HomeFreeformSchemeMenuButton: View {
    @Binding var workspaceRawValue: String
    var onRequestCreateScheme: (Bool) -> Void
    var onRequestRenameScheme: (HomeFreeformScheme) -> Void
    var onRequestDeleteScheme: (HomeFreeformScheme) -> Void

    private var workspace: HomeFreeformWorkspace {
        HomeFreeformWorkspace.decode(workspaceRawValue)
    }

    private var activeTitle: String {
        if let active = workspace.activeFreeformScheme {
            return active.name
        }
        return HomeFreeformText.string("home_freeform_mode_classic")
    }

    var body: some View {
        let current = workspace
        Menu {
            Section(HomeFreeformText.string("home_freeform_schemes_header")) {
                Button {
                    mutate { $0.selectClassic() }
                } label: {
                    if current.activeMode == .classic {
                        Label(HomeFreeformText.string("home_freeform_mode_classic"), systemImage: "checkmark")
                    } else {
                        Label(HomeFreeformText.string("home_freeform_mode_classic"), systemImage: "house")
                    }
                }
                .accessibilityIdentifier("home.freeform.menu.classic")

                ForEach(current.schemes) { scheme in
                    Button {
                        mutate { $0.selectScheme(id: scheme.id) }
                    } label: {
                        if current.activeMode == .freeform(schemeID: scheme.id) {
                            Label(scheme.name, systemImage: "checkmark")
                        } else {
                            Label(scheme.name, systemImage: "square.grid.2x2")
                        }
                    }
                }
            }

            Section {
                Button {
                    onRequestCreateScheme(true)
                } label: {
                    Label(HomeFreeformText.string("home_freeform_new_starter_scheme"), systemImage: "sparkles.rectangle.stack")
                }
                .accessibilityIdentifier("home.freeform.menu.newStarter")

                Button {
                    onRequestCreateScheme(false)
                } label: {
                    Label(HomeFreeformText.string("home_freeform_new_blank_scheme"), systemImage: "plus.rectangle.on.rectangle")
                }
                .accessibilityIdentifier("home.freeform.menu.newBlank")
            }

            if let active = current.activeFreeformScheme {
                Section(active.name) {
                    Button {
                        onRequestRenameScheme(active)
                    } label: {
                        Label(HomeFreeformText.string("home_freeform_rename_scheme"), systemImage: "pencil")
                    }

                    Button {
                        mutate {
                            _ = $0.duplicateScheme(
                                id: active.id,
                                newName: active.name + " +"
                            )
                        }
                    } label: {
                        Label(HomeFreeformText.string("home_freeform_duplicate_scheme"), systemImage: "plus.square.on.square")
                    }

                    Button(role: .destructive) {
                        onRequestDeleteScheme(active)
                    } label: {
                        Label(HomeFreeformText.string("home_freeform_delete_scheme"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("home.freeform.menu.deleteActive")
                }
            }
        } label: {
            #if os(iOS)
            HStack(spacing: 4) {
                Image(systemName: current.isFreeformActive ? "square.grid.2x2.fill" : "rectangle.3.group")
                    .font(.caption.weight(.semibold))
                Text(activeTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: 88)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.08), in: Capsule())
            #else
            Label(
                activeTitle,
                systemImage: current.isFreeformActive ? "square.grid.2x2.fill" : "rectangle.3.group"
            )
            #endif
        }
        .accessibilityIdentifier("interfaceEditor.home.layoutSwitcher")
    }

    private func mutate(_ transform: (inout HomeFreeformWorkspace) -> Void) {
        var next = HomeFreeformWorkspace.decode(workspaceRawValue)
        transform(&next)
        workspaceRawValue = next.encoded()
    }
}

/// 自由首页方案的新建、重命名、删除弹框状态协调器。
@MainActor
@Observable
final class HomeFreeformSchemeDialogState {
    var showsCreateAlert = false
    var createUsesStarterBlocks = true
    var draftName = ""
    var renamingScheme: HomeFreeformScheme?
    var deletingScheme: HomeFreeformScheme?

    init() {}
}

extension HomeFreeformSchemeDialogState {
    func beginCreate(usesStarter: Bool, existingCount: Int) {
        createUsesStarterBlocks = usesStarter
        let base = HomeFreeformText.string("home_freeform_default_scheme_name")
        draftName = existingCount == 0 ? base : "\(base) \(existingCount + 1)"
        showsCreateAlert = true
    }

    func beginRename(_ scheme: HomeFreeformScheme) {
        renamingScheme = scheme
        draftName = scheme.name
    }

    func beginDelete(_ scheme: HomeFreeformScheme) {
        deletingScheme = scheme
    }
}

struct HomeFreeformSchemeDialogsModifier: ViewModifier {
    @Bindable var dialogs: HomeFreeformSchemeDialogState
    @Binding var workspaceRawValue: String

    func body(content: Content) -> some View {
        content
            .alert(
                HomeFreeformText.string("home_freeform_new_scheme_title"),
                isPresented: $dialogs.showsCreateAlert
            ) {
                TextField(HomeFreeformText.string("home_freeform_scheme_name_placeholder"), text: $dialogs.draftName)
                Button(String(localized: "cancel"), role: .cancel) {}
                Button(HomeFreeformText.string("home_freeform_create_action")) {
                    var ws = HomeFreeformWorkspace.decode(workspaceRawValue)
                    let starter: [HomeFreeformBlock] = dialogs.createUsesStarterBlocks
                        ? HomeFreeformPreset.makeStarterBlocks(
                            localizedPresetTitle: HomeFreeformText.presetTitle,
                            recentlyPlayedTitle: HomeFreeformText.string(HomeFreeformDynamicFeedKind.recentlyPlayed.titleKey),
                            recentAlbumsTitle: HomeFreeformText.string(HomeFreeformDynamicFeedKind.recentlyAddedAlbums.titleKey)
                        )
                        : []
                    let fallback = HomeFreeformText.string("home_freeform_default_scheme_name")
                    let trimmed = dialogs.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                    ws.createScheme(
                        name: trimmed.isEmpty ? fallback : trimmed,
                        blocks: starter,
                        activate: true
                    )
                    workspaceRawValue = ws.encoded()
                }
            }
            .alert(
                HomeFreeformText.string("home_freeform_rename_scheme"),
                isPresented: Binding(
                    get: { dialogs.renamingScheme != nil },
                    set: { if !$0 { dialogs.renamingScheme = nil } }
                )
            ) {
                TextField(HomeFreeformText.string("home_freeform_scheme_name_placeholder"), text: $dialogs.draftName)
                Button(String(localized: "cancel"), role: .cancel) {
                    dialogs.renamingScheme = nil
                }
                Button(String(localized: "save")) {
                    if let target = dialogs.renamingScheme {
                        var ws = HomeFreeformWorkspace.decode(workspaceRawValue)
                        ws.renameScheme(id: target.id, name: dialogs.draftName)
                        workspaceRawValue = ws.encoded()
                    }
                    dialogs.renamingScheme = nil
                }
            }
            .confirmationDialog(
                HomeFreeformText.string("home_freeform_delete_scheme"),
                isPresented: Binding(
                    get: { dialogs.deletingScheme != nil },
                    set: { if !$0 { dialogs.deletingScheme = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(String(localized: "delete"), role: .destructive) {
                    if let target = dialogs.deletingScheme {
                        var ws = HomeFreeformWorkspace.decode(workspaceRawValue)
                        ws.deleteScheme(id: target.id)
                        workspaceRawValue = ws.encoded()
                    }
                    dialogs.deletingScheme = nil
                }
                Button(String(localized: "cancel"), role: .cancel) {
                    dialogs.deletingScheme = nil
                }
            }
    }
}
#endif
