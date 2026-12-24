#if os(iOS)
import PrimuseKit
import SwiftUI

struct CarPlaySettingsView: View {
    @Environment(\.settingsFocusedAnchor) private var focusedAnchor
    @State private var model: CarPlayEditorModel
    @State private var catalog = CarPlayEditorCatalog.shared
    @State private var folders = CarPlayFolderLibrary.shared
    @State private var showingLibrary: Bool
    @State private var addingModule = false
    @State private var addingContent = false
    @State private var addingTabContent = false
    @State private var fullScreen = false
    @State private var playbackOptions = false
    @State private var editingSpace: ListeningSpace = .music
    @State private var savingPreset = false
    @State private var presetName = ""
    @State private var owner = UUID()
    @State private var previewItem: CarPlayHomeItem?
    /// 浮动预览放在哪儿、多大(记在本机,下次进来还在原处)。
    @AppStorage(CarPlayPreviewWindow.positionKey) private var previewPosition = ""
    @AppStorage(CarPlayPreviewWindow.widthKey) private var previewWidth = 0.0

    init(settings: CarPlaySettingsStore = .shared, model: CarPlayEditorModel? = nil, showsLibrary: Bool = false) {
        _model = State(initialValue: model ?? CarPlayEditorModel(settings: settings))
        _showingLibrary = State(initialValue: showsLibrary)
    }

    private enum Panel { case menu, modules, inspector }

    private var panel: Panel {
        if model.inspectorVisible, model.selected != nil { return .inspector }
        return model.homeEditorVisible ? .modules : .menu
    }

    private var inspectedBlock: CarPlayLayoutBlock? {
        panel == .inspector ? model.selected : nil
    }

    private var nowPlaying: CarPlayHomeItem? {
        let player = AppServices.shared.playerService
        guard player.currentSong != nil || player.currentRadioStation != nil else { return nil }
        return CarPlayHomeItem(id: "nowPlaying", title: String(localized: "carplay_now_playing"),
            subtitle: player.spokenWordNames?.itemTitle ?? player.currentSong?.title ?? player.currentRadioStation?.name, symbol: "play.circle.fill",
            artwork: player.currentSong.map(CarPlayContentArtwork.song), target: .nowPlaying)
    }

    private var blocks: [CarPlayHomeBlock] {
        catalog.snapshot.blocks(for: model.configuration, folders: folders.index, nowPlaying: nowPlaying)
    }

    private var navigationTitleText: Text {
        if showingLibrary { return Text("carplay_styles_title") }
        switch panel {
        case .menu: return Text("carplay_editor_title")
        case .modules: return Text("carplay_home_modules")
        case .inspector:
            guard let block = inspectedBlock else { return Text("carplay_home_modules") }
            return block.title.isEmpty ? Text(LocalizedStringKey(block.kind.titleKey)) : Text(verbatim: block.title)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if showingLibrary {
                    CarPlayPresetLibrary(model: model) { showingLibrary = false }
                } else {
                    // 预览和「播放页样式与按钮」一样浮在页面上:拖住下面那一排挪到哪儿停在哪儿,双指捏合调大小。
                    // 列表让开预览占的那一块(宽画布让一侧竖条,窄的让上下一截),行尾的值和开关不被预览盖住。
                    let window = FloatingPreviewWindowMetrics.frame(
                        position: previewPosition,
                        storedWidth: previewWidth,
                        shape: CarPlayPreviewWindow.shape,
                        in: geometry.size
                    )
                    editorPanel
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(FloatingPreviewWindowMetrics.reservedInsets(for: window, in: geometry.size))
                        .overlay {
                            FloatingPreviewWindow(
                                area: geometry.size,
                                shape: CarPlayPreviewWindow.shape,
                                position: $previewPosition,
                                storedWidth: $previewWidth,
                                // 画布里能滚、能拖模块和标签,挪窗口只认下面那一排。
                                movesByStripOnly: true,
                                accessibilityTitle: "carplay_preview"
                            ) {
                                canvas
                            } strip: {
                                CarPlayPreviewStrip()
                            }
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CarPlayEditorTheme.background)
        }
        .foregroundStyle(CarPlayEditorTheme.text)
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(showingLibrary || panel != .menu)
        .toolbar(.visible, for: .navigationBar)
        .toolbar { editorToolbar }
        .toolbar(.hidden, for: .tabBar)
        .preference(key: CarPlayEditorActivePreferenceKey.self, value: true)
        .sheet(isPresented: $addingModule) {
            CarPlayModulePicker(model: model) { addingModule = false }
                .presentationDetents([.large])
        }
        .sheet(isPresented: $addingContent) {
            CarPlayContentPicker(catalog: catalog, initialKind: focusedAnchor == "carplay.folders" ? .folder : .playlist) { item in
                if model.selectedID == nil { model.add(.custom) }
                guard let id = model.selectedID else { return false }
                return model.addContent(item, to: id, resolved: blocks.first(where: { $0.id == id })?.items ?? [])
            }.presentationDetents([.large])
        }
        .sheet(isPresented: $addingTabContent) {
            CarPlayContentPicker(catalog: catalog, allowedKinds: [.playlist, .folder, .album]) { item in
                let added = model.addTab(.collection, content: item)
                if added { addingTabContent = false }
                return added
            }.presentationDetents([.large])
        }
        .fullScreenCover(isPresented: $fullScreen) { expandedPreview }
        .sheet(isPresented: $playbackOptions) { playbackSettings }
        .onChange(of: playbackOptions) { _, shown in
            // 打开时先给正在放的那一种:听着书改音乐那一排,车上看不出变化。
            if shown {
                let current = AppServices.shared.playerService.currentListeningSpace ?? .music
                editingSpace = current == .ambient ? .music : current
            }
            else { model.flush() }
        }
        .alert("carplay_save_preset", isPresented: $savingPreset) {
            TextField("carplay_preset_name", text: $presetName)
            Button("cancel", role: .cancel) {}
            Button("save") {
                model.flush()
                let saved = CarPlaySavedLayout(name: presetName, configuration: model.configuration)
                if !saved.name.isEmpty { model.settings.savedLayouts.append(saved) }
            }.disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onAppear {
            catalog.acquire(owner)
            updateFolderAccess()
        }
        .onDisappear { model.continuousChange(false); model.flush(); catalog.release(owner); folders.release(owner) }
        .onChange(of: model.configuration.folderIDs) { updateFolderAccess() }
        .onChange(of: model.configuration.blocks) { updateFolderAccess() }
        .onChange(of: model.configuration.tabs) { updateFolderAccess() }
        .task(id: focusedAnchor) {
            if ["carplay.onConnect", "carplay.afterPlay", "carplay.minimal", "carplay.buttons", "carplay.audioInfo"]
                .contains(focusedAnchor ?? "") {
                playbackOptions = true
            } else if focusedAnchor == "carplay.folders" || focusedAnchor == "carplay.playlists" {
                addingContent = true
            } else if focusedAnchor == "carplay.preset" {
                showingLibrary = true
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var editorToolbar: some ToolbarContent {
        if showingLibrary || panel != .menu {
            ToolbarItem(placement: .topBarLeading) {
                Button("back", systemImage: "chevron.backward", action: goBack)
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("carplay.back")
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if showingLibrary {
                EmptyView()
            } else if panel == .inspector {
                Button("done") { model.inspectorVisible = false; model.continuousChange(false) }
            } else {
                Button("carplay_undo", systemImage: "arrow.uturn.backward", action: model.undo)
                    .labelStyle(.iconOnly)
                    .disabled(!model.history.canUndo)
                    .accessibilityIdentifier("carplay.undoButton")
                Button("carplay_redo", systemImage: "arrow.uturn.forward", action: model.redo)
                    .labelStyle(.iconOnly)
                    .disabled(!model.history.canRedo)
                    .accessibilityIdentifier("carplay.redoButton")
                Menu {
                    if panel == .modules {
                        Button("carplay_main_menu", systemImage: "rectangle.3.group", action: model.showMainMenu)
                    }
                    Button("carplay_now_playing", systemImage: "play.circle") { playbackOptions = true }
                        .accessibilityIdentifier("carplay.playbackSettings")
                    Section("carplay_layout_title") {
                        ForEach(CarPlayVisualStyle.allCases) { style in
                            Button { model.apply(style) } label: {
                                if model.configuration.visualStyle == style {
                                    Label(LocalizedStringKey(style.titleKey), systemImage: "checkmark")
                                } else {
                                    Text(LocalizedStringKey(style.titleKey))
                                }
                            }
                            .accessibilityIdentifier("carplay.style." + style.rawValue)
                        }
                        Button("carplay_styles_title", systemImage: "square.grid.2x2") { showingLibrary = true }
                            .accessibilityIdentifier("carplay.styles")
                    }
                    Section {
                        Button("carplay_save_preset_short", systemImage: "square.and.arrow.down") { presetName = ""; savingPreset = true }
                        Button("keyboard_shortcuts_restore_defaults", systemImage: "arrow.counterclockwise", action: model.restoreDefaults)
                            .accessibilityIdentifier("carplay.restoreDefaults")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(Text("more"))
                .accessibilityIdentifier("carplay.actions")
            }
        }
    }

    private func goBack() {
        if showingLibrary {
            showingLibrary = false
        } else if model.inspectorVisible {
            model.inspectorVisible = false
            model.continuousChange(false)
        } else {
            model.showMainMenu()
        }
    }

    // MARK: - Preview

    private var canvas: some View {
        CarPlaySettingsPreview(model: model, catalog: catalog, folders: folders, nowPlaying: nowPlaying,
                               previewItem: $previewItem, fullScreen: $fullScreen, addingModule: $addingModule)
    }

    // MARK: - Panels

    @ViewBuilder private var editorPanel: some View {
        switch panel {
        case .menu:
            CarPlayMainMenuEditor(model: model,
                addCollection: { addingTabContent = true },
                openPlayback: { playbackOptions = true },
                savePreset: { presetName = ""; savingPreset = true },
                openLibrary: { showingLibrary = true })
        case .modules:
            CarPlayModuleList(model: model) { addingModule = true }
        case .inspector:
            if let block = inspectedBlock {
                CarPlayModuleInspector(model: model, block: block,
                    items: blocks.first(where: { $0.id == block.id })?.items ?? [],
                    add: { addingContent = true }, preview: { fullScreen = true })
            }
        }
    }

    // MARK: - Now Playing options

    private var playbackPreview: CarPlayHomeItem? {
        if let previewItem, case .listeningSpace(let space) = previewItem.target, space == editingSpace { return previewItem }
        if editingSpace == .music, let previewItem, case .song = previewItem.target { return previewItem }
        if let entry = CarPlayListeningShortcuts.entry(editingSpace) { return entry.item }
        return CarPlayHomeItem(id: editingSpace.rawValue, title: editingSpace.title, symbol: editingSpace.systemImage,
                               target: .listeningSpace(editingSpace))
    }

    private var playbackSettings: some View {
        NavigationStack {
            VStack(spacing: 0) {
                CarPlayEditorCanvas(blocks: [], configuration: model.configuration, selectedID: nil,
                    editing: false, playerPage: true, wide: false, previewItem: playbackPreview,
                    select: { _ in }, activate: { _ in }, drop: { _, _, _ in false }, addContent: { _ in },
                    playbackSpace: editingSpace)
                    .frame(maxWidth: 600)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                List {
                    CarPlayNowPlayingButtonsEditor(model: model, space: $editingSpace)
                    Section {
                        Picker("carplay_top_action", selection: configurationBinding(\.topRightAction)) {
                            ForEach(CarPlayTopRightAction.allCases) { action in
                                Text(LocalizedStringKey(action.titleKey)).tag(action)
                            }
                        }
                        .accessibilityIdentifier("carplay.topAction")
                        .settingsAnchor("carplay.audioInfo")
                        if model.configuration.topRightAction == .audioInfo {
                            Picker("carplay_top_audioInfo_style", selection: configurationBinding(\.topRightAudioInfoStyle)) {
                                ForEach(CarPlayTopRightAudioInfoStyle.allCases) { style in
                                    Text(LocalizedStringKey(style.titleKey)).tag(style)
                                }
                            }
                            .accessibilityIdentifier("carplay.topAudioInfoStyle")
                        }
                    } header: {
                        if model.configuration.topRightAction == .audioInfo {
                            SettingsInfoHeader("carplay_top_action") {
                                Text(verbatim: CarPlayTopRightAudioInfoStyle.allCases.map { style in
                                    CarPlayAudioInfoExampleText.labeled(NSLocalizedString(style.titleKey, comment: ""), style.example)
                                }.joined(separator: "\n"))
                            }
                        } else {
                            Text("carplay_top_action")
                        }
                    }
                    Section {
                        Picker("carplay_lyrics_position", selection: configurationBinding(\.lyricsPosition)) {
                            ForEach(CarPlayLyricsPosition.allCases) { position in
                                Text(LocalizedStringKey(position.titleKey)).tag(position)
                            }
                        }
                        .accessibilityIdentifier("carplay.lyricsPosition")
                        Picker("carplay_player_style", selection: configurationBinding(\.minimalNowPlaying)) {
                            Text("carplay_player_standard").tag(false)
                            Text("carplay_preset_focus").tag(true)
                        }
                        .settingsAnchor("carplay.minimal")
                        Picker("carplay_connection_page", selection: configurationBinding(\.opensNowPlayingOnConnect)) {
                            Text("carplay_home_title").tag(false)
                            Text("carplay_now_playing").tag(true)
                        }
                        .settingsAnchor("carplay.onConnect")
                        Picker("carplay_after_selection", selection: configurationBinding(\.opensNowPlayingAfterSelection)) {
                            Text("carplay_stay_here").tag(false)
                            Text("carplay_now_playing").tag(true)
                        }
                        .settingsAnchor("carplay.afterPlay")
                    } header: {
                        SettingsInfoHeader("carplay_player_style") {
                            Text("carplay_lyrics_source_note")
                        }
                    }
                }
                .environment(\.editMode, .constant(.active))
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .contentMargins(.top, 8)
                .accessibilityIdentifier("carplay.playbackOptions")
            }
            .background(CarPlayEditorTheme.background)
            .navigationTitle("carplay_now_playing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { playbackOptions = false }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func configurationBinding<Value>(_ keyPath: WritableKeyPath<CarPlayLayoutConfiguration, Value>) -> Binding<Value> {
        Binding(get: { model.configuration[keyPath: keyPath] }, set: { value in model.change { $0[keyPath: keyPath] = value } })
    }

    // MARK: - Full-screen preview

    private var expandedPreview: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                CarPlayEditorTheme.canvas.ignoresSafeArea()
                let configuration = model.configuration
                let expanded = catalog.snapshot.blocks(for: configuration, folders: folders.index, nowPlaying: nowPlaying,
                                                       shortcuts: CarPlayListeningShortcuts.items(configuration))
                CarPlayEditorCanvas(blocks: expanded, configuration: configuration, selectedID: nil,
                    editing: false, playerPage: false, wide: geometry.size.width > 700,
                    previewItem: previewItem ?? nowPlaying, select: { _ in }, activate: { previewItem = $0 },
                    drop: { _, _, _ in false }, addContent: { _ in }, catalog: catalog.snapshot,
                    selectedTabID: model.selectedTabID, selectTab: model.selectTab)
                    .frame(maxWidth: min(geometry.size.width, geometry.size.height * 16 / 9))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 12) {
                    CarPlaySegment(values: CarPlayVisualStyle.allCases.map { ($0, $0.titleKey) },
                        selection: Binding(get: { model.configuration.visualStyle }, set: { model.apply($0) }))
                    Spacer()
                    Button { fullScreen = false } label: { Text("done").font(.system(size: 13, weight: .semibold)) }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule)
                        .accessibilityIdentifier("carplay.closePreview")
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(16)
            }
        }.foregroundStyle(CarPlayEditorTheme.text)
    }

    private func updateFolderAccess() {
        let needed = model.configuration.tabs.contains { $0.kind == .folders || $0.content?.kind == .folder } || !model.configuration.folderIDs.isEmpty || model.configuration.blocks.contains { $0.kind == .folders || $0.items.contains { $0.kind == .folder } }
        if needed { folders.acquire(owner) } else { folders.release(owner) }
    }
}

private struct CarPlaySettingsPreview: View {
    let model: CarPlayEditorModel
    let catalog: CarPlayEditorCatalog
    let folders: CarPlayFolderLibrary
    let nowPlaying: CarPlayHomeItem?
    @Binding var previewItem: CarPlayHomeItem?
    @Binding var fullScreen: Bool
    @Binding var addingModule: Bool

    var body: some View {
        let configuration = model.previewConfiguration
        let blocks = catalog.snapshot.blocks(for: configuration, folders: folders.index, nowPlaying: nowPlaying,
                                             shortcuts: CarPlayListeningShortcuts.items(configuration))
        CarPlayEditorCanvas(blocks: blocks, configuration: configuration, selectedID: model.selectedID,
            editing: model.homeEditorVisible, playerPage: false, wide: false, previewItem: previewItem ?? nowPlaying,
            select: model.select, activate: { previewItem = $0 },
            drop: { values, id, _ in model.drop(values, before: id) },
            addContent: { _ in addingModule = true }, catalog: catalog.snapshot,
            selectedTabID: model.selectedTabID, selectTab: model.selectTab,
            moveTab: { values, id in model.dropTab(values, before: id) }, editingMenu: true)
            .overlay(alignment: .topTrailing) {
                Button { fullScreen = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .semibold)).frame(width: 32, height: 32)
                        .background(.regularMaterial, in: Circle())
                        .overlay { Circle().strokeBorder(CarPlayEditorTheme.border, lineWidth: 1) }
                }
                .buttonStyle(.plain).offset(x: 8, y: -14)
                .accessibilityLabel("carplay_expand_preview").accessibilityIdentifier("carplay.expand")
            }
            .settingsAnchor("carplay.sections")
    }

}

struct CarPlayNowPlayingButtonsEditor: View {
    let model: CarPlayEditorModel
    @Binding var space: ListeningSpace

    private var actions: [CarPlayNowPlayingAction] {
        model.configuration.editableNowPlayingButtons(for: space)
    }

    private var transport: Binding<CarPlayTransportButtons> {
        let path: WritableKeyPath<CarPlayLayoutConfiguration, CarPlayTransportButtons> =
            space == .podcast ? \.podcastTransport : (space == .spokenWord ? \.audiobookTransport : \.musicTransport)
        return Binding(get: { model.configuration[keyPath: path] },
                       set: { value in model.change { $0[keyPath: path] = value } })
    }

    var body: some View {
        let focused = model.configuration.minimalNowPlaying
        Section {
            Picker("player_controls_title", selection: $space) {
                ForEach(CarPlayLayoutConfiguration.shortcutSpaces, id: \.self) { kind in
                    Text(kind.titleKey).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("carplay.transport.content")
            .settingsAnchor("carplay.buttons")
            if space != .radio {
                transportPicker(transport.backward, forward: false)
                transportPicker(transport.forward, forward: true)
            }
            if actions.contains(.addToPlaylist) {
                let playlists = CarPlayPlaylistTarget.choices(in: AppServices.shared.musicLibrary)
                let selection = model.configuration.quickPlaylistID
                Picker("add_to_playlist", selection: Binding(
                    get: { selection },
                    set: { id in model.change { $0.quickPlaylistID = id } }
                )) {
                    if let selection, !playlists.contains(where: { $0.id == selection }) {
                        Text("carplay_unavailable_playlist").tag(Optional(selection))
                    }
                    Text("smart_value_playlist").tag(String?.none)
                    ForEach(playlists) { playlist in Text(playlist.name).tag(Optional(playlist.id)) }
                }
                .accessibilityIdentifier("carplay.playlistTarget")
            }
        }
        Section {
            if focused {
                // 专注播放时车上不摆这一排:照样能改,说清楚为什么看不到,并给一键换回标准。
                Button { model.change { $0.minimalNowPlaying = false } } label: {
                    Label("carplay_buttons_use_standard", systemImage: "rectangle.bottomthird.inset.filled")
                }
                .accessibilityIdentifier("carplay.buttonsUseStandard")
            }
            ForEach(actions) { action in
                // 点一颗就能换成别的:五颗摆满时不必先删一颗再加。
                Menu {
                    ForEach(model.configuration.nowPlayingButtonReplacements(for: action, in: space)) { choice in
                        Button { replace(action, with: choice) } label: {
                            Label(CarPlayAudioInfoExampleText.title(choice), systemImage: choice == action ? "checkmark" : (choice == .like ? LikeSymbolStyle.current.outline : choice.symbol))
                        }
                    }
                    Divider()
                    Button("delete", systemImage: "minus.circle", role: .destructive) {
                        update(actions.filter { $0 != action })
                    }
                } label: {
                    HStack(spacing: 12) {
                        // 菜单的标签整个染成主题色;字用固定的黑白(`Color.primary`,不是跟着染色走的 `.primary`),
                        // 看起来和别的设置行一样,图标照旧是主题色。
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(LocalizedStringKey(action.titleKey)).foregroundStyle(Color.primary)
                                if let example = action.audioInfoExample {
                                    // 音频信息类的键车上写什么:举个例子,和「规格摘要」「音质标识」这些名字对得上。
                                    Text(verbatim: example)
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                            }
                        } icon: {
                            Image(systemName: action == .like ? LikeSymbolStyle.current.outline : action.symbol)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .tertiaryLabel))
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("carplay.button.\(action.rawValue)")
            }
            .onDelete { offsets in
                var updated = actions
                updated.remove(atOffsets: offsets)
                update(updated)
            }
            .onMove { offsets, destination in
                var updated = actions
                updated.move(fromOffsets: offsets, toOffset: destination)
                update(updated)
            }
            if actions.count < CarPlayLayoutConfiguration.maximumNowPlayingButtonCount,
               !model.configuration.addableNowPlayingButtons(for: space).isEmpty {
                Menu {
                    ForEach(model.configuration.addableNowPlayingButtons(for: space)) { action in
                        Button { update(actions + [action]) } label: {
                            Label(CarPlayAudioInfoExampleText.title(action), systemImage: action == .like ? LikeSymbolStyle.current.outline : action.symbol)
                        }
                    }
                } label: {
                    Label("add", systemImage: "plus")
                }
                .accessibilityIdentifier("carplay.addButton")
            }
        } header: {
            SettingsInfoHeader("player_controls_bar_title") {
                Text("carplay_buttons_footer")
            }
        } footer: {
            if focused {
                Text("carplay_buttons_focus_footer")
            }
        }
    }

    private func transportPicker(_ selection: Binding<NowPlayingSkipControlsPolicy.Action?>, forward: Bool) -> some View {
        typealias Action = NowPlayingSkipControlsPolicy.Action
        let navigation: [Action] = space == .spokenWord ? [.chapter, .track] : [.track]
        let choices = navigation + SpokenWordSkipPolicy.allowedIntervals.map(Action.skip)
        let title: LocalizedStringKey = forward ? "player_controls_slot_trailing_edge" : "player_controls_slot_leading_edge"
        return Picker(title, selection: selection) {
            Label("carplay_lyrics_followPhone", systemImage: "iphone").tag(Action?.none)
            ForEach(choices, id: \.self) { action in
                Label(action.carPlayTitle(forward: forward, space: space),
                      systemImage: action.carPlaySymbol(forward: forward))
                    .tag(Optional(action))
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier(forward ? "carplay.transport.forward" : "carplay.transport.backward")
    }

    private func update(_ actions: [CarPlayNowPlayingAction]) {
        model.change { $0.setNowPlayingButtons(actions, for: space) }
    }

    private func replace(_ action: CarPlayNowPlayingAction, with replacement: CarPlayNowPlayingAction) {
        model.change { $0.replaceNowPlayingButton(action, with: replacement, in: space) }
    }
}

extension NowPlayingSkipControlsPolicy.Action {
    func carPlayTitle(forward: Bool, space: ListeningSpace) -> String {
        switch self {
        case .track where space == .radio:
            return String(localized: forward ? "radio_next_station" : "radio_previous_station")
        case .track where space == .spokenWord || space == .podcast:
            return String(localized: forward ? "spoken_word_next_item" : "spoken_word_previous_item")
        case .track:
            return String(localized: forward ? "next_song" : "previous_song")
        case .chapter:
            return String(localized: forward ? "spoken_word_next_chapter" : "spoken_word_previous_chapter")
        case .skip(let seconds):
            let label = String(localized: forward ? "spoken_word_skip_forward" : "spoken_word_skip_backward")
            return label + " " + String(format: String(localized: "seconds_value_format"), seconds)
        }
    }

    func carPlaySymbol(forward: Bool) -> String {
        switch self {
        case .track: forward ? "forward.fill" : "backward.fill"
        case .chapter: forward ? "forward.end.fill" : "backward.end.fill"
        case .skip(let seconds): SpokenWordSkipPolicy.symbolName(forward: forward, interval: seconds)
        }
    }
}

/// 音频信息类选项后面带上车上的写法,例如「音质标识：Hi-Res」。
enum CarPlayAudioInfoExampleText {
    static func labeled(_ name: String, _ example: String) -> String {
        String(format: String(localized: "carplay_option_example"), name, example)
    }

    static func title(_ action: CarPlayNowPlayingAction) -> String {
        let name = NSLocalizedString(action.titleKey, comment: "")
        return action.audioInfoExample.map { labeled(name, $0) } ?? name
    }
}
#endif

#if os(iOS)
/// CarPlay 布局页浮动预览的形状与记位置的键:车机屏 16:9,没调过时约屏宽七成。
enum CarPlayPreviewWindow {
    static let positionKey = "primuse.settings.carPlayPreviewPosition"
    static let widthKey = "primuse.settings.carPlayPreviewWidth"

    static var shape: FloatingPreviewShape {
        FloatingPreviewShape(
            aspect: 16 / 9,
            // 画布自己按 14 的圆角裁,垫底的阴影跟着它。
            cornerRadius: { _ in 14 },
            defaultWidth: { min($0.width * 0.7, 320) },
            maximumWidth: { _ in 720 }
        )
    }
}

/// 浮动预览下面那一排:按住它挪窗口(画布里自己能滚、能拖,不拿来挪窗口)。
private struct CarPlayPreviewStrip: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .bold))
            Text("carplay_preview")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Capsule())
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.quaternary, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("carplay_preview_move_hint"))
    }
}
#endif

#if os(iOS) && DEBUG
struct CarPlayEditorTestHost: View {
    /// 整个进程只准备一次。外层每次重算（切到后台也会）都会再走一遍 `init()`，在那里清空会把刚存下的
    /// 预设和菜单名一起删掉，重新打开就只剩默认布局。
    private static let prepared = prepare()
    @State private var settings: CarPlaySettingsStore
    @State private var model: CarPlayEditorModel
    init() {
        _settings = State(initialValue: Self.prepared.settings)
        _model = State(initialValue: Self.prepared.model)
    }
    private static func prepare() -> (settings: CarPlaySettingsStore, model: CarPlayEditorModel) {
        let defaults = UserDefaults(suiteName: "CarPlayEditorUITests")!
        if ProcessInfo.processInfo.environment["PRIMUSE_CARPLAY_RESET"] == "1" {
            defaults.removePersistentDomain(forName: "CarPlayEditorUITests")
            CarPlayLayoutConfiguration().save(to: defaults)
        }
        let settings = CarPlaySettingsStore(defaults: defaults)
        let model = CarPlayEditorModel(settings: settings)
        if ProcessInfo.processInfo.environment["PRIMUSE_CARPLAY_SOURCE_REORDER"] == "1" {
            if ProcessInfo.processInfo.environment["PRIMUSE_CARPLAY_RESET"] == "1" {
                var block = CarPlayLayoutBlock(id: "reorder", kind: .custom, style: .list)
                block.itemLimit = 3
                block.items = (1...4).map { index in
                    CarPlayLayoutItem(id: "source.\(index)", kind: .song,
                        targetID: "unavailable.\(index)", title: "Source \(index)")
                }
                model.change { $0.blocks = [block] }
                model.flush()
            }
            model.select("reorder")
        }
        return (settings, model)
    }
    var body: some View {
        NavigationStack { CarPlaySettingsView(settings: settings, model: model) }
    }
}
#endif
