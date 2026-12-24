#if os(tvOS)
import SwiftUI
import PrimuseKit

private typealias Texts = TVDiscoveryText

struct TVHomeMenu<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: () -> Content
    @FocusState private var focused: Bool

    var body: some View {
        Menu(content: content) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                Text(verbatim: title).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 17, weight: .bold))
            }
            .tvFont(.caption, weight: .semibold)
            .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
            .padding(.horizontal, 24).frame(height: 66)
            .background(focused ? TVColor.focusFill : TVColor.surfaceStrong)
            .tvFocusRing(focused, radius: 18, scale: 1.03, lift: 3)
        }
        .menuStyle(.button)
        .buttonStyle(TVBareButtonStyle())
        .focused($focused)
        .focusEffectDisabled()
    }
}

struct TVHomeSchemePicker: View {
    @Binding var rawValue: String
    var onEdit: (() -> Void)?
    @State private var menuChange = DeferredMenuChange()

    var body: some View {
        let workspace = HomeFreeformWorkspace.decode(rawValue)
        let classic = Texts.string("home_freeform_mode_classic")
        let title = workspace.activeFreeformScheme?.name ?? classic
        TVHomeMenu(title: title, icon: "rectangle.3.group") {
            Button {
                change { $0.selectClassic() }
            } label: {
                Label(classic, systemImage: workspace.isFreeformActive ? "house" : "checkmark")
            }
            ForEach(workspace.schemes) { scheme in
                Button {
                    change { $0.selectScheme(id: scheme.id) }
                } label: {
                    Label(scheme.name, systemImage: scheme.id == workspace.activeFreeformScheme?.id
                          ? "checkmark" : "square.grid.2x2")
                }
            }
            if let onEdit {
                Divider()
                Button(action: onEdit) {
                    Label(Texts.string("home_freeform_customize"), systemImage: "slider.horizontal.3")
                }
            }
        }
        .frame(maxWidth: 460, alignment: onEdit == nil ? .leading : .trailing)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityIdentifier("tv.home.layout")
    }

    /// 首页顶上这颗菜单跟着版面一起换掉，等它收起来再换；换的那一刻重读存档，不拿菜单打开时的那一份去盖。
    func change(_ mutation: @escaping @MainActor (inout HomeFreeformWorkspace) -> Void) {
        menuChange.run {
            var next = HomeFreeformWorkspace.decode(rawValue)
            mutation(&next)
            rawValue = next.encoded()
        }
    }
}

struct TVHomeLayoutEditor: View {
    @Environment(TVStore.self) private var store
    @Binding var rawValue: String
    @State private var dimensions: TVHomeDimensions?
    @State private var editing: HomeFreeformBlock?
    @State private var choosingSource = false
    @State private var renaming = false
    @State private var name = ""
    @State private var deleting = false
    @FocusState private var focus: String?

    private var workspace: HomeFreeformWorkspace { .decode(rawValue) }

    var body: some View {
        let workspace = self.workspace
        let scheme = workspace.activeFreeformScheme
        let full = workspace.schemes.count >= HomeFreeformPolicy.maximumSchemeCount
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 22) {
                TVHomeSchemePicker(rawValue: $rawValue)
                TVHomeMenu(title: Texts.string("home_scheme_new_header"), icon: "plus") {
                    Button(Texts.string("home_scheme_new_from_library")) {
                        guard let dimensions else { return }
                        create(blocks: dimensions.starter)
                    }
                    .disabled(dimensions == nil)
                    Button(Texts.string("home_scheme_new_blank")) { create(blocks: []) }
                }
                .disabled(full)
                if let scheme {
                    TVHomeMenu(title: Texts.string("home_freeform_schemes_header"), icon: "ellipsis") {
                        Button(String(localized: "playlist_rename")) {
                            name = scheme.name
                            renaming = true
                        }
                        Button(Texts.string("home_freeform_duplicate_scheme")) {
                            change { _ = $0.duplicateScheme(id: scheme.id, newName: nextName) }
                        }.disabled(full)
                        Button(Texts.string("home_freeform_delete_scheme"), role: .destructive) { deleting = true }
                    }
                }
            }
            .focusSection()
            if let scheme {
                options(scheme)
                blockRows(scheme)
            }
        }
        .task(id: "\(store.libraryBrowseRevision).\(store.readableCatalogReader != nil)") {
            guard let reader = store.readableCatalogReader else { return }
            if let loaded = try? await TVHomeDimensions.read(reader), !Task.isCancelled { dimensions = loaded }
        }
        .alert(Texts.string("home_freeform_delete_scheme"), isPresented: $deleting) {
            Button(String(localized: "delete"), role: .destructive) {
                if let scheme { change { $0.deleteScheme(id: scheme.id) } }
            }
            Button(String(localized: "cancel"), role: .cancel) {}
        } message: { Text(verbatim: scheme?.name ?? "") }
        .tvFullScreenCover(isPresented: $renaming) {
            TVHomeNameEditor(name: $name) {
                if let scheme { change { $0.renameScheme(id: scheme.id, name: name) } }
                renaming = false
            }
        }
        .tvFullScreenCover(isPresented: $choosingSource) {
            TVHomeSourcePicker(dimensions: dimensions) { block in
                update { $0.addBlock(block) }
                choosingSource = false
                focus = block.id
            }
        }
        .tvFullScreenCover(item: $editing) { block in
            TVHomeBlockEditor(block: block) { result in
                update { scheme in
                    if let result { scheme.replaceBlock(result) }
                    else { scheme.removeBlock(id: block.id) }
                }
                editing = nil
                focus = result?.id ?? "home.add"
            }
        }
    }

    private var nextName: String {
        let base = Texts.string("home_freeform_default_scheme_name")
        let names = Set(workspace.schemes.map(\.name))
        if !names.contains(base) { return base }
        var i = 2
        while names.contains("\(base) \(i)") { i += 1 }
        return "\(base) \(i)"
    }

    private func change(_ mutation: (inout HomeFreeformWorkspace) -> Void) {
        var value = workspace
        mutation(&value)
        rawValue = value.encoded()
    }

    private func update(_ mutation: (inout HomeFreeformScheme) -> Void) {
        change { $0.updateActiveScheme(mutation) }
    }

    private func create(blocks: [HomeFreeformBlock]) {
        guard workspace.schemes.count < HomeFreeformPolicy.maximumSchemeCount else { return }
        change { $0.createScheme(name: nextName, blocks: blocks) }
        focus = "home.add"
    }

    private func options(_ scheme: HomeFreeformScheme) -> some View {
        HStack(spacing: 22) {
            TVPillButton(title: Texts.string("home_freeform_add_block"), systemImage: "plus", style: .solid,
                         focusBinding: $focus, focusID: "home.add") { choosingSource = true }
                .disabled(scheme.blocks.count >= HomeFreeformPolicy.maximumBlocksPerScheme)
            TVHomeMenu(title: Texts.string(scheme.wideArrangement.titleKey), icon: "rectangle.split.2x1") {
                ForEach(HomeWideArrangement.allCases) { mode in
                    Button(Texts.string(mode.titleKey)) { update { $0.wideArrangement = mode } }
                }
            }
            .accessibilityLabel(Text(Texts.string("home_wide_arrangement_label")))
            TVPillButton(title: String(localized: "home_section_album_pick"),
                         systemImage: scheme.showsClassicHero ? "checkmark.circle.fill" : "circle",
                         isSelected: scheme.showsClassicHero) {
                update { $0.showsClassicHero.toggle() }
            }
        }
        .focusSection()
    }

    @ViewBuilder
    private func blockRows(_ scheme: HomeFreeformScheme) -> some View {
        let visible = scheme.blocks.filter(\.isVisible)
        let hidden = scheme.blocks.filter { !$0.isVisible }
        if scheme.blocks.isEmpty {
            Text(Texts.string("home_freeform_empty_title")).tvFont(.caption).foregroundStyle(TVColor.textMuted)
        }
        ForEach([true, false], id: \.self) { shown in
            let blocks = shown ? visible : hidden
            if !blocks.isEmpty {
                if !shown {
                    Text(Texts.string("home_arrange_hidden_header")).tvFont(.sectionTitle).foregroundStyle(TVColor.text)
                }
                VStack(spacing: 4) {
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                        HStack(spacing: 12) {
                            TVOrderedSettingRow(
                                icon: block.iconName ?? "music.note", title: block.title,
                                isShown: block.isVisible, canMoveUp: block.isVisible && index > 0,
                                canMoveDown: block.isVisible && index + 1 < visible.count,
                                focusBinding: $focus, toggleFocusID: block.id,
                                upFocusID: block.id + ".up", downFocusID: block.id + ".down",
                                onToggle: {
                                    update { $0.updateBlock(id: block.id) { $0.isVisible.toggle() } }
                                    focus = block.id
                                },
                                onMove: { offset in
                                    update { TVHomeLayout.moveVisible(block.id, by: offset, in: &$0) }
                                    let canRepeat = visible.indices.contains(index + 2 * offset)
                                    focus = block.id + ((canRepeat ? offset : -offset) < 0 ? ".up" : ".down")
                                }
                            )
                            TVPillButton(title: String(localized: "edit"), systemImage: "pencil") { editing = block }
                        }
                    }
                }
                .padding(.trailing, 18)
                .padding(.vertical, 8)
                .tvPanel(radius: 20)
                .focusSection()
            }
        }
    }
}

private struct TVHomeNameEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var name: String
    let save: () -> Void

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 30) {
                Text(Texts.string("home_freeform_scheme_name_placeholder")).tvFont(.sectionTitle)
                TVTextFieldBox { TextField(Texts.string("home_freeform_scheme_name_placeholder"), text: $name) }
                TVPillButton(title: String(localized: "save"), systemImage: "checkmark", style: .solid, action: save)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.frame(width: 840).foregroundStyle(TVColor.text)
        }.onExitCommand { dismiss() }
    }
}
#endif
