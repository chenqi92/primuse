import SwiftUI
import PrimuseKit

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
}

extension SourceContentTypeModel {
    /// 打开编辑页时按已存的整源标签填好整源一行。
    func prepare(sourceType: MusicSourceType, editingSource: MusicSource) {
        self.sourceType = sourceType
        showsWholeRow = SpokenWordFolderTag.supportsWholeSourceContentChoice(for: sourceType)
        storedWholeKind = SpokenWordStore.shared.wholeSourceKind(sourceID: editingSource.id)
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

    /// 编辑已有源时问服务器有哪些库,再按已存的标签和排除项填好每一行的选择。
    func loadLibrariesIfNeeded(for source: MusicSource, sourceType: MusicSourceType, sourceManager: SourceManager) async {
        guard sourceType.organizesCatalogByServerLibrary, librariesLoad == .idle else { return }
        // 和 `prepare` 谁先跑都行:两边都把源类型填上,读完再按并不并库定一次整源一行。
        self.sourceType = sourceType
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

    /// 保存时落整源与分库的内容类型标签。改了以后 `SpokenWordStore` 在后台重新归类,不重扫来源。
    func apply(sourceID: String) {
        let store = SpokenWordStore.shared
        if showsWholeRow, wholeChoice != initialWholeChoice {
            let stored = SourceContentTypePolicy.storedWholeKind(for: wholeChoice, sourceType: sourceType)
            plog("🎧 Source content type: source \(sourceID.prefix(8))… → \(stored?.rawValue ?? "automatic")"
                + (mergesSingleLibrary ? " (single library follows it)" : ""))
            store.setWholeSourceKind(stored, sourceID: sourceID)
            if mergesSingleLibrary, let library = libraries.first {
                // ABS 的整源默认有声书仍会推断单集，只有明确的库选择能覆盖它。
                if library.kind == .podcasts, wholeChoice == .spokenWord {
                    store.setLibraryKind(.spokenWord, sourceID: sourceID, libraryID: library.id, marksPodcastDecision: true)
                } else {
                    store.setLibraryFollowsSource(sourceID: sourceID, libraryID: library.id)
                }
            }
        }
        guard librariesLoad == .loaded, !mergesSingleLibrary else { return }
        for library in libraries {
            let choice = libraryChoices[library.id] ?? .followSource
            guard choice != .excluded else { continue }
            if choice == .followSource {
                if store.libraryKind(sourceID: sourceID, libraryID: library.id) != nil
                    || initialLibraryChoices[library.id] != .followSource {
                    store.setLibraryFollowsSource(sourceID: sourceID, libraryID: library.id)
                }
                continue
            }
            let existing = store.libraryKind(sourceID: sourceID, libraryID: library.id)
            let stored = choice.storedLibraryKind
            let marksPodcastDecision = library.kind == .podcasts && choice == .spokenWord
            if stored != existing || marksPodcastDecision {
                store.setLibraryKind(stored, sourceID: sourceID, libraryID: library.id, marksPodcastDecision: marksPodcastDecision)
            }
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

/// 整源一行的菜单。
struct SourceWholeContentPicker: View {
    @Bindable var model: SourceContentTypeModel

    var body: some View {
        Picker("carplay_content_type", selection: $model.wholeChoice) {
            if model.offersAutomatic {
                Text("source_content_type_automatic").tag(ListeningContentKind?.none)
            }
            Text("listening_space_music").tag(ListeningContentKind?.some(.music))
            Text("listening_space_spoken_word").tag(ListeningContentKind?.some(.spokenWord))
            Text("listening_space_podcast").tag(ListeningContentKind?.some(.podcast))
            if SpokenWordStore.shared.separatesAmbient || model.wholeChoice == .ambient {
                Text("listening_space_ambient").tag(ListeningContentKind?.some(.ambient))
            }
            // 在选目录页把整个源标成「其他」以后,这里也显示它、改得掉。
            if model.wholeChoice == .folderOnly {
                Text("directory_tag_folder_only").tag(ListeningContentKind?.some(.folderOnly))
            }
        }
        .pickerStyle(.menu)
    }
}

/// 一个库那一行的菜单。
struct ServerLibraryChoicePicker: View {
    let model: SourceContentTypeModel
    let library: ServerLibraryDescriptor

    var body: some View {
        let current = model.libraryChoices[library.id]
        let declared = model.sourceType.declaredListeningContentKind
        Picker("", selection: model.libraryChoiceBinding(library.id)) {
            Text("source_content_type_follow_source").tag(ServerLibraryChoice.followSource)
            if declared == nil || current == .music {
                Text("library_kind_music").tag(ServerLibraryChoice.music)
            }
            Text("library_kind_spoken_word").tag(ServerLibraryChoice.spokenWord)
            Text("listening_space_podcast").tag(ServerLibraryChoice.podcast)
            if (declared == nil && SpokenWordStore.shared.separatesAmbient) || current == .ambient {
                Text("listening_space_ambient").tag(ServerLibraryChoice.ambient)
            }
            Text("library_kind_excluded").tag(ServerLibraryChoice.excluded)
        }
        .labelsHidden()
        .pickerStyle(.menu)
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
                SourceWholeContentPicker(model: model)
                    .labelsHidden()
                    .fixedSize()
            }
        }
        if model.showsLibraryRows {
            libraryRows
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
