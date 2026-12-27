import SwiftUI
import PrimuseKit

struct SourceOverrideResetPrompt: Identifiable, Equatable {
    enum Scope: Equatable {
        case wholeSource
        case library(String)
    }

    let scope: Scope
    let count: Int

    var id: String {
        switch scope {
        case .wholeSource: "whole"
        case .library(let id): "lib:\(id)"
        }
    }
}

/// 编辑音乐源时「内容类型」这一块的状态:整源一行(自动识别 / 音乐 / 有声书 / 播客 / 环境音),
/// 按库组织的服务器在有多个库时再按库各一行(跟随来源 / 音乐 / 有声书 / 播客 / 环境音 / 不同步)。
/// 选择都存在 `SpokenWordStore` 的整源、分库保留键里,经 iCloud 同步到其他设备(含电视)。
@MainActor
@Observable
final class SourceContentTypeModel {
    var sourceType: MusicSourceType = .local
    /// 能设整源内容类型(Apple Music 不能)。
    var showsWholeRow = false
    /// 打开时整源保留键里存的标签。
    var storedWholeKind: ListeningContentKind?
    /// 整源一行的选择,nil = 自动识别。
    var wholeChoice: ListeningContentKind?
    var initialWholeChoice: ListeningContentKind?
    var libraries: [ServerLibraryDescriptor] = []
    var libraryChoices: [String: ServerLibraryChoice] = [:]
    /// 打开时各库的选择,保存时比较哪些改过。
    var initialLibraryChoices: [String: ServerLibraryChoice] = [:]
    var librariesLoad: ServerLibrariesLoadState = .idle
    /// 只有一个库:不单独列库行,那个库的标签算进整源一行。读到库列表时定下。
    var mergesSingleLibrary = false
    var editingSourceID: String?
    var overrideLocations: [LibrarySongOverrideLocation] = []
    var perSongOverrides: [String: ListeningContentKind] = [:]
    var resetAllOverridesOnSave = false
    var pendingLibraryResetScopes: Set<String> = []
    var activeResetPrompt: SourceOverrideResetPrompt?
}

extension SourceContentTypeModel {
    /// 打开编辑页时按已存的整源标签填好整源一行。
    func prepare(sourceType: MusicSourceType, editingSource: MusicSource, store: SpokenWordStore = .shared) {
        self.sourceType = sourceType
        editingSourceID = editingSource.id
        showsWholeRow = SpokenWordFolderTag.supportsWholeSourceContentChoice(for: sourceType)
        storedWholeKind = store.wholeSourceKind(sourceID: editingSource.id)
        resetAllOverridesOnSave = false
        pendingLibraryResetScopes.removeAll()
        activeResetPrompt = nil
        settleInitialWholeChoice()
    }

    var offersAutomatic: Bool { SourceContentTypePolicy.offersAutomatic(for: sourceType) }

    /// 库行(或读库时的说明)要不要显示:只有一个库、并进整源一行时不显示。
    var showsLibraryRows: Bool {
        sourceType.organizesCatalogByServerLibrary && !(librariesLoad == .loaded && mergesSingleLibrary)
    }

    private var mergedLibraryKind: ListeningContentKind? {
        guard mergesSingleLibrary, let library = libraries.first else { return nil }
        return libraryChoices[library.id]?.storedLibraryKind
    }

    /// 打开时的样子定下来(读到只有一个库时会再定一次);用户已经改过的选择不动。
    private func settleInitialWholeChoice() {
        let initial = SourceContentTypePolicy.initialWholeChoice(
            sourceType: sourceType, storedWholeKind: storedWholeKind, mergedLibraryKind: mergedLibraryKind
        )
        if wholeChoice == initialWholeChoice { wholeChoice = initial }
        initialWholeChoice = initial
    }

    func libraryChoiceBinding(_ libraryID: String) -> Binding<ServerLibraryChoice> {
        Binding(
            snapshot: self.libraryChoices[libraryID] ?? .followSource,
            set: { self.libraryChoices[libraryID] = $0 }
        )
    }

    /// 保存时写回源上的「不同步」库;没读到库列表就沿用源上原有的。
    func excludedLibraryIDs(fallback: [String]) -> [String] {
        guard librariesLoad == .loaded else { return fallback }
        return libraryChoices.filter { $0.value == .excluded }.keys.sorted()
    }

    // MARK: - 单曲单独归类检测与重置

    var overrideReloadToken: String {
        "\(editingSourceID ?? ""):\(SpokenWordStore.shared.nonProgressRevision)"
    }

    func reloadOverrides(in library: MusicLibrary?, store: SpokenWordStore = .shared) async {
        guard let sourceID = editingSourceID, let library else {
            overrideLocations = []
            perSongOverrides = [:]
            return
        }
        let snapshot = store.perSongOverridesSnapshot
        guard !snapshot.isEmpty else {
            overrideLocations = []
            perSongOverrides = [:]
            return
        }
        let locations = await store.loadSourceOverrideLocations(sourceID: sourceID, in: library)
        guard editingSourceID == sourceID else { return }
        perSongOverrides = snapshot
        overrideLocations = locations
    }

    var allConflictingOverrideIDs: [String] {
        guard !overrideLocations.isEmpty, !perSongOverrides.isEmpty else { return [] }
        return SourceContentTypePolicy.conflictingOverrideSongIDs(
            in: overrideLocations,
            perSongOverrides: perSongOverrides,
            sourceType: sourceType,
            wholeChoice: wholeChoice,
            mergesSingleLibrary: mergesSingleLibrary,
            libraryChoices: libraryChoices
        )
    }

    func conflictingOverrideIDs(forLibraryID libraryID: String) -> [String] {
        guard !overrideLocations.isEmpty, !perSongOverrides.isEmpty else { return [] }
        let choice = libraryChoices[libraryID] ?? .followSource
        return SourceContentTypePolicy.conflictingOverrideSongIDs(
            forLibraryID: libraryID,
            choice: choice,
            in: overrideLocations,
            perSongOverrides: perSongOverrides,
            sourceType: sourceType,
            wholeChoice: wholeChoice
        )
    }

    var scheduledOverrideResetIDs: [String] {
        let all = allConflictingOverrideIDs
        guard !all.isEmpty else { return [] }
        if resetAllOverridesOnSave { return all }
        guard !pendingLibraryResetScopes.isEmpty else { return [] }
        var scheduled = Set<String>()
        for libraryID in pendingLibraryResetScopes {
            scheduled.formUnion(conflictingOverrideIDs(forLibraryID: libraryID))
        }
        return all.filter { scheduled.contains($0) }
    }

    var isAllConflictingScheduledForReset: Bool {
        let all = allConflictingOverrideIDs
        return !all.isEmpty && scheduledOverrideResetIDs.count == all.count
    }

    /// 在整源菜单选择(或再次点选当前已选中的)类型:若有尚未安排还原的冲突单曲,询问是否一并还原。
    func selectWholeChoice(_ choice: ListeningContentKind?) {
        wholeChoice = choice
        let remaining = allConflictingOverrideIDs.count - scheduledOverrideResetIDs.count
        if remaining > 0 {
            activeResetPrompt = SourceOverrideResetPrompt(scope: .wholeSource, count: remaining)
        }
    }

    /// 在分库菜单选择(或再次点选当前已选中的)类型:若该分库内有尚未安排还原的冲突单曲,询问是否一并还原。
    func selectLibraryChoice(_ choice: ServerLibraryChoice, for libraryID: String) {
        libraryChoices[libraryID] = choice
        if choice == .excluded {
            pendingLibraryResetScopes.remove(libraryID)
            return
        }
        guard !resetAllOverridesOnSave, !pendingLibraryResetScopes.contains(libraryID) else { return }
        let conflicts = conflictingOverrideIDs(forLibraryID: libraryID)
        if !conflicts.isEmpty {
            activeResetPrompt = SourceOverrideResetPrompt(scope: .library(libraryID), count: conflicts.count)
        }
    }

    func confirmActiveResetPrompt() {
        guard let prompt = activeResetPrompt else { return }
        switch prompt.scope {
        case .wholeSource:
            resetAllOverridesOnSave = true
        case .library(let id):
            pendingLibraryResetScopes.insert(id)
        }
        activeResetPrompt = nil
    }

    func dismissActiveResetPrompt() {
        activeResetPrompt = nil
    }

    func toggleResetAllOverridesOnSave() {
        if isAllConflictingScheduledForReset {
            resetAllOverridesOnSave = false
            pendingLibraryResetScopes.removeAll()
        } else {
            resetAllOverridesOnSave = true
        }
    }

    // MARK: - 菜单选项与显示文案

    var wholeOptions: [ListeningContentKind?] {
        var options: [ListeningContentKind?] = []
        if offersAutomatic { options.append(nil) }
        options.append(.music)
        options.append(.spokenWord)
        options.append(.podcast)
        if SpokenWordStore.shared.separatesAmbient || wholeChoice == .ambient {
            options.append(.ambient)
        }
        if wholeChoice == .folderOnly {
            options.append(.folderOnly)
        }
        return options
    }

    static func wholeChoiceTitleKey(_ choice: ListeningContentKind?) -> LocalizedStringKey {
        guard let choice else { return "source_content_type_automatic" }
        switch choice {
        case .music, .excluded: return "listening_space_music"
        case .spokenWord: return "listening_space_spoken_word"
        case .podcast: return "listening_space_podcast"
        case .ambient: return "listening_space_ambient"
        case .folderOnly: return "directory_tag_folder_only"
        }
    }

    func libraryOptions(for library: ServerLibraryDescriptor) -> [ServerLibraryChoice] {
        let current = libraryChoices[library.id]
        let declared = sourceType.declaredListeningContentKind
        var options: [ServerLibraryChoice] = [.followSource]
        if declared == nil || current == .music {
            options.append(.music)
        }
        options.append(.spokenWord)
        options.append(.podcast)
        if (declared == nil && SpokenWordStore.shared.separatesAmbient) || current == .ambient {
            options.append(.ambient)
        }
        options.append(.excluded)
        return options
    }

    static func libraryChoiceTitleKey(_ choice: ServerLibraryChoice) -> LocalizedStringKey {
        switch choice {
        case .followSource: return "source_content_type_follow_source"
        case .music: return "library_kind_music"
        case .spokenWord: return "library_kind_spoken_word"
        case .podcast: return "listening_space_podcast"
        case .ambient: return "listening_space_ambient"
        case .excluded: return "library_kind_excluded"
        }
    }

    // MARK: - 资料库加载与保存应用

    /// 编辑已有源时问服务器有哪些库,再按已存的标签和排除项填好每一行的选择。
    func loadLibrariesIfNeeded(for source: MusicSource, sourceType: MusicSourceType, sourceManager: SourceManager) async {
        guard sourceType.organizesCatalogByServerLibrary, librariesLoad == .idle else { return }
        self.sourceType = sourceType
        editingSourceID = source.id
        showsWholeRow = SpokenWordFolderTag.supportsWholeSourceContentChoice(for: sourceType)
        librariesLoad = .loading
        do {
            let libraries = try await sourceManager.fetchServerLibraries(for: source)
            let store = SpokenWordStore.shared
            let excluded = Set(source.excludedServerLibraryIDs)
            var choices: [String: ServerLibraryChoice] = [:]
            for library in libraries {
                choices[library.id] = ServerLibraryChoice.initialChoice(
                    for: library,
                    sourceType: sourceType,
                    isExcluded: excluded.contains(library.id),
                    storedKind: store.libraryKind(sourceID: source.id, libraryID: library.id),
                    hasExplicitDecision: store.hasSpokenWordLibraryDecision(sourceID: source.id, libraryID: library.id),
                    hasExplicitPodcastDecision: store.hasExplicitPodcastLibraryDecision(sourceID: source.id, libraryID: library.id)
                )
            }
            self.libraries = libraries
            libraryChoices = choices
            initialLibraryChoices = choices
            mergesSingleLibrary = showsWholeRow && !SourceContentTypePolicy.listsLibraryRows(
                libraryCount: libraries.count, hasExcludedLibrary: choices.values.contains(.excluded)
            )
            librariesLoad = .loaded
            settleInitialWholeChoice()
        } catch {
            plog("⚠️ Server libraries could not be listed source=\(source.id.prefix(8))… \(error.localizedDescription)")
            librariesLoad = .failed
        }
    }

    /// 保存时落整源与分库的内容类型标签,并一并清除用户确认还原的单曲单独归类。
    func apply(sourceID: String, store: SpokenWordStore = .shared, library: MusicLibrary? = AppServices.shared.musicLibrary) {
        let resetsToApply = scheduledOverrideResetIDs
        if showsWholeRow, wholeChoice != initialWholeChoice {
            let stored = SourceContentTypePolicy.storedWholeKind(for: wholeChoice, sourceType: sourceType)
            plog("🎧 Source content type: source \(sourceID.prefix(8))… → \(stored?.rawValue ?? "automatic")"
                + (mergesSingleLibrary ? " (single library follows it)" : ""))
            store.setWholeSourceKind(stored, sourceID: sourceID)
            if mergesSingleLibrary, let firstLibrary = libraries.first {
                // ABS 的整源默认有声书仍会推断单集，只有明确的库选择能覆盖它。
                if firstLibrary.kind == .podcasts, wholeChoice == .spokenWord {
                    store.setLibraryKind(.spokenWord, sourceID: sourceID, libraryID: firstLibrary.id, marksPodcastDecision: true)
                } else {
                    store.setLibraryFollowsSource(sourceID: sourceID, libraryID: firstLibrary.id)
                }
            }
        }
        if librariesLoad == .loaded, !mergesSingleLibrary {
            for serverLibrary in libraries {
                let choice = libraryChoices[serverLibrary.id] ?? .followSource
                guard choice != .excluded else { continue }
                if choice == .followSource {
                    if store.libraryKind(sourceID: sourceID, libraryID: serverLibrary.id) != nil
                        || initialLibraryChoices[serverLibrary.id] != .followSource {
                        store.setLibraryFollowsSource(sourceID: sourceID, libraryID: serverLibrary.id)
                    }
                    continue
                }
                let existing = store.libraryKind(sourceID: sourceID, libraryID: serverLibrary.id)
                let stored = choice.storedLibraryKind
                let marksPodcastDecision = serverLibrary.kind == .podcasts && choice == .spokenWord
                if stored != existing || marksPodcastDecision {
                    store.setLibraryKind(stored, sourceID: sourceID, libraryID: serverLibrary.id, marksPodcastDecision: marksPodcastDecision)
                }
            }
        }
        if !resetsToApply.isEmpty {
            plog("🎧 Source content type: reset \(resetsToApply.count) per-song override(s) on source \(sourceID.prefix(8))…")
            store.clearSongOverrides(resetsToApply, in: library)
            resetAllOverridesOnSave = false
            pendingLibraryResetScopes.removeAll()
        }
    }

    /// Navidrome 的歌属于哪个库是扫描时按专辑对上的,之前扫进来的歌还没有;改了哪个库
    /// 的归属就重走一遍,不然选了没反应。改了「不同步」的会因源内容变化自己重扫。
    /// 整源一行不靠库,改了不重扫。
    func rescanIfLibraryStampsAreNeeded(_ source: MusicSource) {
        guard sourceType == .navidrome, librariesLoad == .loaded, !mergesSingleLibrary else { return }
        let changed = libraries.map(\.id).filter {
            (libraryChoices[$0] ?? .followSource) != (initialLibraryChoices[$0] ?? .followSource)
        }
        guard !changed.isEmpty,
              !changed.contains(where: {
                  libraryChoices[$0] == .excluded || initialLibraryChoices[$0] == .excluded
              }) else { return }
        Task { @MainActor in
            let services = AppServices.shared
            services.scanService.scanSource(
                source,
                sourceManager: services.sourceManager,
                library: services.musicLibrary,
                sourceStore: services.sourcesStore,
                scraperService: services.scraperService
            )
        }
    }

    static func libraryKindCaption(_ kind: ServerLibraryContentKind) -> LocalizedStringKey {
        switch kind {
        case .music: return "library_kind_caption_music"
        case .mixed: return "library_kind_caption_mixed"
        case .audiobooks: return "library_kind_caption_audiobooks"
        case .podcasts: return "library_kind_caption_podcasts"
        case .other: return "library_kind_caption_other"
        }
    }
}

/// 整源一行的菜单。用 `Menu` 而不是 `Picker`:点已选中的那一项也能触发冲突单曲归类的还原确认。
struct SourceWholeContentPicker: View {
    @Bindable var model: SourceContentTypeModel
    var showsRowLabel = true

    var body: some View {
        Group {
            if showsRowLabel {
                LabeledContent("carplay_content_type") {
                    menu
                }
            } else {
                menu
            }
        }
        .task(id: model.overrideReloadToken) {
            await model.reloadOverrides(in: AppServices.shared.musicLibrary)
        }
        .modifier(SourceOverrideResetDialogModifier(model: model))
    }

    private var menu: some View {
        Menu {
            ForEach(Array(model.wholeOptions.enumerated()), id: \.offset) { _, option in
                Button {
                    model.selectWholeChoice(option)
                } label: {
                    let title = SourceContentTypeModel.wholeChoiceTitleKey(option)
                    if model.wholeChoice == option {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(SourceContentTypeModel.wholeChoiceTitleKey(model.wholeChoice))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.tint)
        }
        .menuIndicator(.hidden)
    }
}

/// 一个库那一行的菜单。点已选中的类型同样会检测该库内是否有冲突的单曲归类。
struct ServerLibraryChoicePicker: View {
    let model: SourceContentTypeModel
    let library: ServerLibraryDescriptor

    var body: some View {
        let current = model.libraryChoices[library.id] ?? .followSource
        Menu {
            ForEach(model.libraryOptions(for: library), id: \.rawValue) { choice in
                Button {
                    model.selectLibraryChoice(choice, for: library.id)
                } label: {
                    let title = SourceContentTypeModel.libraryChoiceTitleKey(choice)
                    if current == choice {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(SourceContentTypeModel.libraryChoiceTitleKey(current))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.tint)
        }
        .menuIndicator(.hidden)
    }
}

/// 当源下存在与当前所选类型不一致的单曲手动归类时,直接给出的待保存还原行。
struct SourceOverrideResetRow: View {
    let model: SourceContentTypeModel

    var body: some View {
        let total = model.allConflictingOverrideIDs.count
        if total > 0 {
            let scheduled = model.scheduledOverrideResetIDs.count
            let isScheduled = scheduled > 0
            let labelText = isScheduled
                ? String(format: String(localized: "content_type_reset_overrides_pending_format"), Int64(scheduled))
                : String(format: String(localized: "content_type_reset_overrides_format"), Int64(total))
            Button {
                model.toggleResetAllOverridesOnSave()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isScheduled ? "checkmark.circle.fill" : "arrow.counterclockwise")
                    Text(verbatim: labelText)
                    Spacer(minLength: 8)
                }
            }
            .accessibilityIdentifier("sourceContentType.resetOverrides")
        }
    }
}

private struct SourceOverrideResetDialogModifier: ViewModifier {
    @Bindable var model: SourceContentTypeModel

    func body(content: Content) -> some View {
        let isPresented = Binding<Bool>(
            get: { model.activeResetPrompt != nil },
            set: { if !$0 { model.dismissActiveResetPrompt() } }
        )
        let count = model.activeResetPrompt?.count ?? 0
        content.confirmationDialog("", isPresented: isPresented, titleVisibility: .hidden) {
            Button(String(format: String(localized: "content_type_apply_to_overrides_format"), Int64(count))) {
                model.confirmActiveResetPrompt()
            }
            Button("content_type_keep_overrides", role: .cancel) {
                model.dismissActiveResetPrompt()
            }
        }
    }
}

/// 说明:自动识别怎么判断、选定以后整个来源都按此归类、单独标过的仍优先、会同步。
struct SourceContentTypeFooter: View {
    let model: SourceContentTypeModel
    var font: Font = .footnote
    var color: Color = .secondary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.showsWholeRow {
                if model.offersAutomatic {
                    Text("source_content_type_footer_automatic")
                }
                Text("source_content_type_footer_forced")
            }
            if model.showsLibraryRows {
                Text("server_libraries_footer")
            }
        }
        .font(font)
        .foregroundStyle(color)
    }
}

/// 表单(iPhone / iPad 的 Form)里的这一块。
struct SourceContentTypeSection: View {
    let model: SourceContentTypeModel

    var body: some View {
        Section {
            if model.showsWholeRow {
                SourceWholeContentPicker(model: model)
            }
            if model.showsLibraryRows {
                libraryRows
            }
            SourceOverrideResetRow(model: model)
        } header: {
            if model.showsLibraryRows {
                Text("server_libraries_section")
            }
        } footer: {
            SourceContentTypeFooter(model: model)
        }
    }

    @ViewBuilder
    private var libraryRows: some View {
        switch model.librariesLoad {
        case .idle, .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("server_libraries_loading")
                    .foregroundStyle(.secondary)
            }
        case .failed:
            Text("server_libraries_unavailable")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .loaded:
            if model.libraries.isEmpty {
                Text("server_libraries_empty")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.libraries) { library in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: library.name)
                            Text(SourceContentTypeModel.libraryKindCaption(library.kind))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        ServerLibraryChoicePicker(model: model, library: library)
                            .fixedSize()
                    }
                }
            }
        }
    }
}

#if os(macOS)
/// Mac 编辑页卡片里的这一块,行的样子照 `AddSourceView.macCustomRow` / `macInfoRow`。
struct MacSourceContentTypeRows: View {
    let model: SourceContentTypeModel

    var body: some View {
        if model.showsWholeRow {
            row {
                Text("carplay_content_type")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PMColor.text)
                Spacer(minLength: 20)
                SourceWholeContentPicker(model: model, showsRowLabel: false)
                    .fixedSize()
            }
        }
        if model.showsLibraryRows {
            libraryRows
        }
        if !model.allConflictingOverrideIDs.isEmpty {
            row {
                SourceOverrideResetRow(model: model)
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PMColor.brand)
            }
        }
        SourceContentTypeFooter(model: model, font: .system(size: 11.5), color: PMColor.textFaint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .overlay(alignment: .top) { divider }
    }

    @ViewBuilder
    private var libraryRows: some View {
        switch model.librariesLoad {
        case .idle, .loading:
            info("server_libraries_loading")
        case .failed:
            info("server_libraries_unavailable")
        case .loaded:
            if model.libraries.isEmpty {
                info("server_libraries_empty")
            } else {
                ForEach(model.libraries) { library in
                    row {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: library.name)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(PMColor.text)
                            Text(SourceContentTypeModel.libraryKindCaption(library.kind))
                                .font(.system(size: 11))
                                .foregroundStyle(PMColor.textFaint)
                        }
                        Spacer(minLength: 20)
                        ServerLibraryChoicePicker(model: model, library: library)
                            .fixedSize()
                    }
                }
            }
        }
    }

    private var divider: some View {
        Rectangle().fill(PMColor.divider).frame(height: 0.5)
    }

    private func row<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 14) { content() }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
            .overlay(alignment: .top) { divider }
    }

    private func info(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11.5))
            .foregroundStyle(PMColor.textFaint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .overlay(alignment: .top) { divider }
    }
}
#endif
