import SwiftUI
import PrimuseKit

/// 简介的几样操作:让 AI 生成、写回音乐源、删除、读回音乐源已有的。
@MainActor
struct LibraryInsightActions {
    /// 只用名字认出是哪张专辑/哪位艺人;曲目、风格等在要问 AI 时才由 `details` 收集。
    let subject: LibraryInsightSubject
    let details: () -> LibraryInsightSubject
    /// 这张专辑 / 这位艺人在曲库里的歌:写回音乐源、从音乐源读简介时用。
    let songs: () -> [Song]
    let library: MusicLibrary
    let intelligence: MusicIntelligenceService
    let sourceManager: SourceManager
    let sourcesStore: SourcesStore

    var store = LibraryInsightStore.shared

    var canAskAI: Bool {
        intelligence.isLibraryInsightAvailable
            || intelligence.libraryInsightNeedsRemoteConsent
            || intelligence.shouldExposeRemoteConfiguration
    }

    func generate() {
        let full = details()
        Task {
            await store.generate(full, library: library, intelligence: intelligence)
            if store.failure(for: subject) == nil { writeBack() }
        }
    }

    func fetchLastFm() {
        Task {
            if await store.fetchLastFm(subject, library: library) { writeBack() }
        }
    }

    /// 维基百科的文字要带着来源,不写回音乐源。
    func fetchWikipedia() {
        Task { await store.fetchWikipedia(subject, library: library) }
    }

    func fetchAppleMusic() {
        Task {
            await store.fetchAppleMusic(subject, library: library)
        }
    }

    func grantConsentAndGenerate() {
        do {
            try intelligence.grantRemoteConsent()
            generate()
        } catch {
            store.clearFailure(for: subject)
        }
    }

    func remove() {
        store.remove(subject, library: library)
        writeBack()
    }

    /// 存下来的简介按各音乐源能写的方式写出去,结果在简介展开后的来源下面显示。
    func writeBack() {
        let subject = subject
        let songs = songs()
        Task {
            let record = library.storedLibraryInsightRecord(id: store.recordID(for: subject))
            let report = await LibraryInsightWriteback.write(
                record,
                subject: subject,
                songs: songs,
                library: library,
                sourceManager: sourceManager,
                sourcesStore: sourcesStore
            )
            store.setWritebackNote(written: report.written, failed: report.failed, for: subject)
        }
    }

    /// 曲库里还没有记录(也没有墓碑)时,读回 album.nfo 或媒体服务器上已有的简介。
    func importIfAvailable() async {
        guard store.record(for: subject, in: library) == nil else { return }
        await LibraryInsightWriteback.importIfAvailable(
            subject: subject,
            songs: songs(),
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore
        )
    }
}

/// 详情页头图里的简介,照影片介绍页的摆法:风格一行、几行摘录、来源一行,点「更多」就地展开全文。
/// 白字压在详情页的深色头图上(iPhone、iPad、Mac 都是)。还没有简介时只占一颗
/// 「添加简介」小胶囊;生成中、失败、AI 不认识时就地显示 —— 页尾不再另放一张卡片,
/// 让 AI 写完不用滚回顶上找。
struct LibraryInsightSynopsis: View {
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore

    let subject: LibraryInsightSubject
    let details: () -> LibraryInsightSubject
    let songs: () -> [Song]
    /// 矮头图(手机横屏):头图是一条矮的信息带,简介收成一行,首屏才露得出歌。
    /// 位置不随横竖屏换 —— 这里挂着菜单和弹页,换宿主会把它们一起拆掉。
    var compact = false

    @State private var isEditing = false
    @State private var builtInConsent: BuiltInAIConsentRequest?
    @State private var confirmsRegenerate = false
    @State private var confirmsLastFm = false
    @State private var confirmsWikipedia = false
    @State private var confirmsAppleMusic = false
    /// 导出好的 album.nfo / artist.nfo(iPhone、iPad 弹分享面板)。
    @State private var exportedNFO: ExportedFileItem?
    /// 来自 Apple Music、维基百科的简介不导出成文件,点了说明原因。
    @State private var explainsExportUnavailable = false
    @State private var exportFailure: String?
    @State private var isExpanded = false
    @State private var collapsedTextHeight: CGFloat = 0
    @State private var expandedTextHeight: CGFloat = 0

    var store = LibraryInsightStore.shared

    private var actions: LibraryInsightActions {
        LibraryInsightActions(
            subject: subject,
            details: details,
            songs: songs,
            library: library,
            intelligence: intelligence,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            store: store
        )
    }

    #if os(macOS)
    private let summaryFont = Font.system(size: 13)
    private let metaFont = Font.system(size: 11)
    private let tagFont = Font.system(size: 11.5, weight: .semibold)
    private let chipFont = Font.system(size: 12, weight: .semibold)
    #else
    private let summaryFont = Font.subheadline
    private let metaFont = Font.caption2
    private let tagFont = Font.caption.weight(.semibold)
    private let chipFont = Font.footnote.weight(.semibold)
    #endif

    #if DEBUG
    /// 截图钩子:`PRIMUSE_DEBUG_INSIGHT_EDIT=1` 让首个出现的简介打开编辑页,`=expanded` 就地展开,只开一次
    /// (配合 `PRIMUSE_OPEN_PAGE=artist:<名字>` 看染色详情页里弹出的页面)。
    @MainActor private static var didOpenDebugEditor = false

    private func openDebugEditorIfRequested() async {
        let mode = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_INSIGHT_EDIT"]
        guard !Self.didOpenDebugEditor, mode == "1" || mode == "expanded" else { return }
        Self.didOpenDebugEditor = true
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { return }
        plog("🧪 Debug: open insight \(mode == "expanded" ? "expanded" : "editor")")
        if mode == "expanded" {
            isExpanded = true
        } else {
            isEditing = true
        }
    }
    #endif

    var body: some View {
        if LibraryInsightStore.isIntroducible(subject) {
            let record = store.record(for: subject, in: library)
            Group {
                if let record, record.hasContent {
                    excerpt(record)
                } else {
                    status(record)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 头图恒为深底白字,转圈、菜单这些系统控件也按深色画。
            .environment(\.colorScheme, .dark)
            .pmAnimation(.control, value: store.isGenerating(subject))
            // 弹出的编辑页、确认框挂在透明宿主上:头图在染色详情页里是深色外观,
            // 弹出页要在宿主外层换回 App 本来的外观,否则浅色模式下会白底白字。
            .background {
                Color.clear
                    .sheet(isPresented: $isEditing) {
                        LibraryInsightEditorSheet(subject: subject, details: details, record: record, store: store) {
                            actions.writeBack()
                        }
                    }
                    .confirmationDialog(
                        Text("library_insight_regenerate_confirm_title"),
                        isPresented: $confirmsRegenerate,
                        titleVisibility: .visible
                    ) {
                        Button("library_insight_regenerate_confirm_action", role: .destructive) { generate() }
                        Button("cancel", role: .cancel) {}
                    } message: {
                        Text("library_insight_regenerate_confirm_message")
                    }
                    .confirmationDialog(
                        Text("library_insight_lastfm_replace_title"),
                        isPresented: $confirmsLastFm,
                        titleVisibility: .visible
                    ) {
                        Button("library_insight_lastfm_fetch", role: .destructive) { actions.fetchLastFm() }
                        Button("cancel", role: .cancel) {}
                    } message: {
                        Text("library_insight_lastfm_replace_message")
                    }
                    .confirmationDialog(
                        Text("library_insight_lastfm_replace_title"),
                        isPresented: $confirmsWikipedia,
                        titleVisibility: .visible
                    ) {
                        Button("library_insight_wikipedia_fetch", role: .destructive) { actions.fetchWikipedia() }
                        Button("cancel", role: .cancel) {}
                    } message: {
                        Text("library_insight_wikipedia_replace_message")
                    }
                    .builtInAIConsentSheet($builtInConsent)
                    .confirmationDialog(
                        Text("library_insight_apple_music_replace_title"),
                        isPresented: $confirmsAppleMusic,
                        titleVisibility: .visible
                    ) {
                        Button("library_insight_apple_music_fetch", role: .destructive) { actions.fetchAppleMusic() }
                        Button("cancel", role: .cancel) {}
                    } message: {
                        Text("library_insight_apple_music_replace_message")
                    }
                    .alert(
                        Text("library_insight_export_unavailable_title"),
                        isPresented: $explainsExportUnavailable
                    ) {
                        Button("ok", role: .cancel) {}
                    } message: {
                        Text("library_insight_export_unavailable_message")
                    }
                    .alert(
                        String(localized: "songs_export_failed"),
                        isPresented: Binding(
                            get: { exportFailure != nil },
                            set: { if !$0 { exportFailure = nil } }
                        )
                    ) {
                        Button("ok", role: .cancel) {}
                    } message: {
                        Text(verbatim: exportFailure ?? "")
                    }
                    #if os(iOS)
                    .exportedFileShareSheet($exportedNFO)
                    #endif
                    .libraryDetailPresentationReset()
            }
            #if DEBUG
            .task { await openDebugEditorIfRequested() }
            #endif
            .task(id: LibraryInsightWriteback.importTaskKey(for: subject, store: store, songs: songs())) {
                await actions.importIfAvailable()
            }
            // 同一个头部换成别的专辑 / 艺人时回到收起的样子。
            .onChange(of: store.recordID(for: subject)) { isExpanded = false }
        }
    }

    /// 要交给内置 AI 而还没同意时先弹同意页,同意后再生成。
    private func generate() {
        guard intelligence.needsBuiltInConsent(for: .libraryInsight) else {
            actions.generate()
            return
        }
        builtInConsent = BuiltInAIConsentRequest { [actions] in actions.generate() }
    }

    // MARK: 有简介

    /// 收起时风格一行、摘录三行,排出来被截了才有「更多」;点了就地展开全文,「收起」回到原来几行。
    private func excerpt(_ record: LibraryInsightRecord) -> some View {
        excerptBody(record)
            .background(alignment: .topLeading) {
                if !compact { textMeasurements(record) }
            }
            .contextMenu { menuItems(record) }
    }

    @ViewBuilder
    private func excerptBody(_ record: LibraryInsightRecord) -> some View {
        if isExpanded {
            expandedExcerpt(record)
        } else if compact {
            // 一行里放不下来源,「更多」总在。
            Button { setExpanded(true) } label: { compactExcerpt(record) }
                .buttonStyle(.plain)
        } else if canExpand {
            Button { setExpanded(true) } label: { fullExcerpt(record) }
                .buttonStyle(.plain)
        } else {
            fullExcerpt(record)
        }
    }

    /// 摘录被截了,或者有写回结果要看(收起时没地方放)。
    private var canExpand: Bool {
        expandedTextHeight > collapsedTextHeight + 1 || store.writebackNote(for: subject) != nil
    }

    private func setExpanded(_ expanded: Bool) {
        pmWithAnimation(.panel) { isExpanded = expanded }
    }

    private func fullExcerpt(_ record: LibraryInsightRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            excerptText(record, expanded: false)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                sourceLine(record)
                Spacer(minLength: 8)
                if canExpand {
                    Text("more")
                        .font(tagFont)
                        .foregroundStyle(.white)
                }
            }
        }
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
    }

    /// 展开:风格、简介不限行数,来源下面跟写回结果;编辑这几样也摆出来,不必知道要长按。
    private func expandedExcerpt(_ record: LibraryInsightRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            excerptText(record, expanded: true)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    sourceLine(record)
                    if let note = store.writebackNote(for: subject) {
                        Text(verbatim: note)
                            .font(metaFont)
                            .foregroundStyle(.white.opacity(0.55))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Menu {
                    menuItems(record)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(tagFont)
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("more"))
                Button { setExpanded(false) } label: {
                    Text("library_insight_show_less")
                        .font(tagFont)
                        .foregroundStyle(.white)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .multilineTextAlignment(.leading)
    }

    /// 风格一行、摘录三行;展开时都不限行数。
    private func excerptText(_ record: LibraryInsightRecord, expanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !record.tags.isEmpty {
                Text(verbatim: record.tags.joined(separator: " \u{00B7} "))
                    .font(tagFont)
                    .foregroundStyle(.white.opacity(0.74))
                    .lineLimit(expanded ? nil : 1)
            }
            if !record.summary.isEmpty {
                Text(verbatim: record.summary)
                    .font(summaryFont)
                    .lineSpacing(2)
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(expanded ? nil : 3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 同宽排两份看不见的:收起时的行数和不限行数,一样高就是没被截。展开收起都不影响它们。
    private func textMeasurements(_ record: LibraryInsightRecord) -> some View {
        ZStack(alignment: .topLeading) {
            excerptText(record, expanded: false)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { collapsedTextHeight = $0 }
            excerptText(record, expanded: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { expandedTextHeight = $0 }
        }
        .hidden()
        .accessibilityHidden(true)
    }

    /// 一行:AI 写的带个星标(来源那行收掉了,标记不能跟着丢),摘录,「更多」。
    private func compactExcerpt(_ record: LibraryInsightRecord) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !record.isUserEdited, record.importedFrom == nil, record.aiProviderName != nil {
                Image(systemName: "sparkles")
                    .font(metaFont)
                    .foregroundStyle(.white.opacity(0.7))
                    .accessibilityLabel(Text(verbatim: LibraryInsightStore.footer(for: record)))
            }
            Text(verbatim: record.summary.isEmpty
                ? record.tags.joined(separator: " \u{00B7} ")
                : record.summary.replacingOccurrences(of: "\n", with: " "))
                .font(summaryFont)
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(1)
            Spacer(minLength: 8)
            if store.isGenerating(subject) {
                ProgressView().controlSize(.mini)
            }
            Text("more")
                .font(tagFont)
                .foregroundStyle(.white)
        }
        .contentShape(Rectangle())
    }

    /// 摘录下面那一行:平时是来源(AI 生成 · 服务 · 可能有误 / 已编辑 / 来自 album.nfo),
    /// 重新生成中、刚失败时换成状态。
    @ViewBuilder
    private func sourceLine(_ record: LibraryInsightRecord) -> some View {
        if store.isGenerating(subject) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(verbatim: store.progressMessage(for: subject))
            }
            .font(metaFont)
            .foregroundStyle(.white.opacity(0.72))
        } else if let message = store.importFailure(for: subject) {
            Text(verbatim: message)
                .font(metaFont)
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
        } else if let failure = store.failure(for: subject) {
            Text(verbatim: LibraryInsightStore.message(for: failure))
                .font(metaFont)
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
        } else {
            Group {
                if let url = record.importedURL, isExpanded || !canExpand {
                    Link(destination: url) { Text(verbatim: LibraryInsightStore.footer(for: record)) }
                } else {
                    Text(verbatim: LibraryInsightStore.footer(for: record))
                }
            }
                .font(metaFont)
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func menuItems(_ record: LibraryInsightRecord) -> some View {
        Button {
            isEditing = true
        } label: {
            Label("library_insight_edit", systemImage: "pencil")
        }
        .disabled(store.isGenerating(subject))
        Button {
            confirmsLastFm = true
        } label: {
            Label("library_insight_lastfm_fetch", systemImage: "arrow.down.circle")
        }
        .disabled(store.isGenerating(subject))
        Button {
            confirmsWikipedia = true
        } label: {
            Label("library_insight_wikipedia_fetch", systemImage: "book.closed")
        }
        .disabled(store.isGenerating(subject))
        if LibraryInsightStore.isIntroducible(.artist(name: subject.artistName, genres: [], albums: [], tracks: [])) {
            Button {
                confirmsAppleMusic = true
            } label: {
                Label("library_insight_apple_music_fetch", systemImage: "applelogo")
            }
            .disabled(store.isGenerating(subject))
        }
        if actions.canAskAI {
            Button {
                if record.isWorthKeeping {
                    confirmsRegenerate = true
                } else {
                    generate()
                }
            } label: {
                Label("library_insight_regenerate", systemImage: "sparkles")
            }
            .disabled(store.isGenerating(subject) || store.retryDate(for: subject) != nil)
        }
        Button {
            exportNFO(record)
        } label: {
            Label(
                String(format: String(localized: "library_insight_export_nfo_format"),
                       LibraryInsightNFO.fileName(for: record.kind)),
                systemImage: "square.and.arrow.up"
            )
        }
        .disabled(store.isGenerating(subject))
        Divider()
        Button(role: .destructive) {
            isExpanded = false
            actions.remove()
        } label: {
            Label("library_insight_remove", systemImage: "trash")
        }
    }

    /// 把这段简介导出成 album.nfo / artist.nfo,和写回音乐源时写的是同一种文件。
    /// Apple Music 的不导出;维基百科的(CC BY-SA)在正文后面附上出处与许可。
    private func exportNFO(_ record: LibraryInsightRecord) {
        guard !record.isFromAppleMusic else {
            explainsExportUnavailable = true
            return
        }
        var summary = record.summary
        if let source = record.wikipediaSourceURL {
            summary += "\n\n" + String(
                format: String(localized: "library_insight_export_wikipedia_attribution_format"),
                source.absoluteString
            )
        }
        guard let document = LibraryInsightNFO.updatedDocument(
            existing: nil,
            kind: record.kind,
            title: record.albumTitle,
            artist: record.artistName,
            summary: summary,
            tags: record.tags
        ) else { return }
        do {
            let url = try LibraryInsightNFOExport.write(document, kind: record.kind)
            #if os(macOS)
            _ = try ExportedFileDelivery.save(url, contentTypes: [.primuseExportNFO])
            #else
            exportedNFO = ExportedFileItem(url: url)
            #endif
        } catch {
            exportFailure = error.localizedDescription
        }
    }

    // MARK: 还没有简介

    @ViewBuilder
    private func status(_ record: LibraryInsightRecord?) -> some View {
        if store.isGenerating(subject) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(verbatim: store.progressMessage(for: subject))
                    .font(chipFont)
                    .foregroundStyle(.white.opacity(0.78))
            }
        } else if let message = store.importFailure(for: subject) {
            noteAndActions(Text(verbatim: message)) {
                if actions.canAskAI {
                    chip("library_insight_generate", systemImage: "sparkles") { generate() }
                        .disabled(store.retryDate(for: subject) != nil)
                }
                chip("library_insight_lastfm_fetch", systemImage: "arrow.down.circle") { actions.fetchLastFm() }
                chip("library_insight_wikipedia_fetch", systemImage: "book.closed") { actions.fetchWikipedia() }
                if LibraryInsightStore.isIntroducible(.artist(name: subject.artistName, genres: [], albums: [], tracks: [])) {
                    chip("library_insight_apple_music_fetch", systemImage: "applelogo") { actions.fetchAppleMusic() }
                }
                chip("library_insight_write_own", systemImage: "pencil") {
                    store.clearFailure(for: subject)
                    isEditing = true
                }
            }
        } else if let failure = store.failure(for: subject) {
            noteAndActions(Text(verbatim: LibraryInsightStore.message(for: failure))) {
                failureAction(failure)
                chip("library_insight_write_own", systemImage: "pencil") {
                    store.clearFailure(for: subject)
                    isEditing = true
                }
            }
        } else if let record, record.aiKnown == false {
            noteAndActions(Text(subject.kind == .album
                ? LocalizedStringKey("library_insight_unknown_album")
                : LocalizedStringKey("library_insight_unknown_artist"))) {
                // 换了服务或改了提示词之后,原来说不认识的可能认识了。
                if actions.canAskAI {
                    chip("library_insight_regenerate", systemImage: "sparkles") { generate() }
                        .disabled(store.retryDate(for: subject) != nil)
                }
                chip("library_insight_write_own", systemImage: "pencil") { isEditing = true }
            }
        } else {
            Menu {
                if actions.canAskAI {
                    Button {
                        generate()
                    } label: {
                        Label("library_insight_generate", systemImage: "sparkles")
                    }
                }
                Button {
                    actions.fetchLastFm()
                } label: {
                    Label("library_insight_lastfm_fetch", systemImage: "arrow.down.circle")
                }
                Button {
                    actions.fetchWikipedia()
                } label: {
                    Label("library_insight_wikipedia_fetch", systemImage: "book.closed")
                }
                if LibraryInsightStore.isIntroducible(.artist(name: subject.artistName, genres: [], albums: [], tracks: [])) {
                    Button {
                        actions.fetchAppleMusic()
                    } label: {
                        Label("library_insight_apple_music_fetch", systemImage: "applelogo")
                    }
                }
                Button {
                    isEditing = true
                } label: {
                    Label("library_insight_write_own", systemImage: "pencil")
                }
            } label: {
                chipLabel("library_insight_add", systemImage: "text.badge.plus")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    @ViewBuilder
    private func failureAction(_ failure: AILibraryContentFailure) -> some View {
        switch failure {
        case .needsConsent:
            chip("library_insight_allow_and_generate", systemImage: "sparkles") {
                if intelligence.needsBuiltInConsent(for: .libraryInsight) {
                    generate()
                } else {
                    actions.grantConsentAndGenerate()
                }
            }
        case .notConfigured, .builtInNotOffered:
            if intelligence.shouldExposeRemoteConfiguration {
                LibraryInsightSettingsLink()
                    .buttonStyle(.plain)
                    .font(chipFont)
                    .foregroundStyle(.white)
                    .modifier(LibraryInsightChipBackground(compact: compact))
            }
        case .failed, .noTasteProfile:
            chip("library_insight_retry", systemImage: "arrow.clockwise") { actions.generate() }
                .disabled(store.retryDate(for: subject) != nil)
        }
    }

    /// 说明在上、按钮在下;矮头图里并成一行,说明只留一行。
    @ViewBuilder
    private func noteAndActions<Actions: View>(
        _ text: Text,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        let note = text
            .font(chipFont.weight(.regular))
            .foregroundStyle(.white.opacity(0.78))
        if compact {
            HStack(spacing: 8) {
                note.lineLimit(1)
                Spacer(minLength: 4)
                actions()
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                note.fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions() }
                    VStack(alignment: .leading, spacing: 8) { actions() }
                }
            }
        }
    }

    private func chip(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            chipLabel(title, systemImage: systemImage)
        }
        .buttonStyle(.plain)
    }

    private func chipLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(chipFont)
            .foregroundStyle(.white)
            .modifier(LibraryInsightChipBackground(compact: compact))
            .contentShape(Capsule())
    }
}

/// 头图上的小胶囊:半透明白底,跟播放键旁边的次要按钮同一种质感。
private struct LibraryInsightChipBackground: ViewModifier {
    var compact = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 4 : 7)
            .background(.white.opacity(0.16), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.5) }
    }
}

/// 标签胶囊一行,放不下可以横向滑。
struct LibraryInsightTagRow: View {
    let tags: [String]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(tags, id: \.self) { tag in
                    Text(verbatim: tag)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
            }
        }
    }
}

/// 去智能设置:Mac 开设置窗口,iPhone / iPad 推入设置页。
struct LibraryInsightSettingsLink: View {
    var title: LocalizedStringKey = "ai_song_discovery_open_settings"
    var systemImage: String?

    var body: some View {
        #if os(macOS)
        Button {
            SettingsWindowController.shared.show(tab: .intelligence)
        } label: {
            label
        }
        .controlSize(.small)
        #else
        NavigationLink {
            AISettingsView()
                .minimalNavigationDetail()
        } label: {
            label
                .font(.subheadline.weight(.semibold))
        }
        #endif
    }

    @ViewBuilder
    private var label: some View {
        if let systemImage {
            Label(title, systemImage: systemImage)
        } else {
            Text(title)
        }
    }
}

/// 编辑简介和风格标签。「用 AI 填写」只换掉草稿,点保存才算数。
struct LibraryInsightEditorSheet: View {
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(MusicLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss

    let subject: LibraryInsightSubject
    let details: () -> LibraryInsightSubject
    let onSaved: () -> Void

    @State private var summary: String
    @State private var tagText: String
    @State private var aiDraft: LibraryInsightDraft?
    @State private var importedDraft: LibraryInsightImportedDraft?
    @State private var aiMessage: String?
    @State private var isFilling = false
    @State private var builtInConsent: BuiltInAIConsentRequest?

    private let store: LibraryInsightStore

    init(
        subject: LibraryInsightSubject,
        details: @escaping () -> LibraryInsightSubject,
        record: LibraryInsightRecord?,
        store: LibraryInsightStore = .shared,
        onSaved: @escaping () -> Void
    ) {
        self.subject = subject
        self.details = details
        self.store = store
        self.onSaved = onSaved
        _summary = State(initialValue: record?.summary ?? "")
        _tagText = State(initialValue: LibraryInsightEditing.tagText(record?.tags ?? []))
    }

    private var canAskAI: Bool {
        intelligence.isLibraryInsightAvailable || intelligence.libraryInsightNeedsRemoteConsent
    }

    var body: some View {
        #if os(macOS)
        // 和其他 Mac 弹框同一种标题行、底栏和按钮; 「保存」铺品牌色, 不是系统蓝。
        form
            .builtInAIConsentSheet($builtInConsent)
            .macFormSheet(
                title: Text(verbatim: title),
                subtitle: Text(verbatim: subjectLine),
                systemImage: subject.kind == .album ? "square.stack" : "music.mic"
            ) {
                Button("cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.macSheet)
                    .keyboardShortcut(.cancelAction)
                Button("save", action: save)
                    .buttonStyle(.macSheetPrimary)
                    .disabled(isFilling || store.isGenerating(subject))
                    .keyboardShortcut(.defaultAction)
            }
            .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 620)
        #else
        NavigationStack {
            form
                .builtInAIConsentSheet($builtInConsent)
                .navigationTitle(Text(verbatim: title))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("save", action: save)
                            .disabled(isFilling || store.isGenerating(subject))
                    }
                }
        }
        #endif
    }

    private var title: String {
        subject.kind == .album
            ? String(localized: "library_insight_editor_title_album")
            : String(localized: "library_insight_editor_title_artist")
    }

    private var subjectLine: String {
        subject.kind == .album
            ? [subject.albumTitle, subject.artistName].filter { !$0.isEmpty }.joined(separator: " · ")
            : subject.artistName
    }

    private var form: some View {
        Form {
            #if !os(macOS)
            Section {
                Text(verbatim: subjectLine)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            #endif

            Section {
                Button(action: fillFromLastFm) {
                    Label("library_insight_lastfm_fetch", systemImage: "arrow.down.circle")
                }
                .disabled(isFilling || store.isGenerating(subject))
                Button(action: fillFromWikipedia) {
                    Label("library_insight_wikipedia_fetch", systemImage: "book.closed")
                }
                .disabled(isFilling || store.isGenerating(subject))
                if LibraryInsightStore.isIntroducible(.artist(name: subject.artistName, genres: [], albums: [], tracks: [])) {
                    Button(action: fillFromAppleMusic) {
                        Label("library_insight_apple_music_fetch", systemImage: "applelogo")
                    }
                    .disabled(isFilling || store.isGenerating(subject))
                }
                if canAskAI {
                    Button(action: fillWithAI) {
                        HStack(spacing: 8) {
                            if isFilling && !store.isFetchingImport(subject) {
                                ProgressView().controlSize(.small)
                                Text("library_insight_ai_filling")
                            } else {
                                Label("library_insight_ai_fill", systemImage: "sparkles")
                            }
                        }
                    }
                    .disabled(isFilling || store.isGenerating(subject) || store.retryDate(for: subject) != nil)
                } else if intelligence.shouldExposeRemoteConfiguration {
                    LibraryInsightSettingsLink(title: "library_insight_ai_fill", systemImage: "sparkles")
                        .disabled(isFilling || store.isGenerating(subject))
                }
                if store.isFetchingImport(subject) {
                    ProgressView(store.progressMessage(for: subject))
                }
                if let aiMessage {
                    Text(verbatim: aiMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                if canAskAI { Text("library_insight_ai_fill_hint") }
            }

            Section {
                TextEditor(text: $summary)
                    .frame(minHeight: 160)
                    .disabled(isFilling)
            } header: {
                Text("library_insight_editor_summary")
            }

            Section {
                #if os(macOS)
                // Mac 表单里输入框的标题会变成左边的标签; 只留提示字。
                TextField("", text: $tagText, prompt: Text("library_insight_editor_tags_placeholder"), axis: .vertical)
                    .labelsHidden()
                    .macSheetField()
                    .disabled(isFilling)
                #else
                TextField("library_insight_editor_tags_placeholder", text: $tagText, axis: .vertical)
                    .disabled(isFilling)
                #endif
                let tags = LibraryInsightEditing.tags(fromText: tagText)
                if !tags.isEmpty {
                    LibraryInsightTagRow(tags: tags)
                }
            } header: {
                Text("library_insight_editor_tags")
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private func fillWithAI() {
        // 要交给内置 AI 而还没同意:先弹同意页,同意后再填。
        if intelligence.needsBuiltInConsent(for: .libraryInsight) {
            builtInConsent = BuiltInAIConsentRequest { fillWithAI() }
            return
        }
        aiMessage = nil
        isFilling = true
        let full = details()
        Task {
            if intelligence.libraryInsightNeedsRemoteConsent {
                try? intelligence.grantRemoteConsent()
            }
            let draft = await store.aiDraft(for: full, intelligence: intelligence)
            isFilling = false
            guard let draft else {
                aiMessage = store.failure(for: subject).map { LibraryInsightStore.message(for: $0) }
                store.clearFailure(for: subject)
                return
            }
            guard draft.answer.known else {
                aiMessage = subject.kind == .album
                    ? String(localized: "library_insight_unknown_album")
                    : String(localized: "library_insight_unknown_artist")
                return
            }
            aiDraft = draft
            importedDraft = nil
            summary = draft.answer.summary
            tagText = LibraryInsightEditing.tagText(draft.answer.tags)
        }
    }

    private func fillFromWikipedia() {
        aiMessage = nil
        isFilling = true
        Task {
            defer { isFilling = false }
            guard let draft = await store.wikipediaDraft(for: subject) else {
                aiMessage = store.importFailure(for: subject)
                store.clearFailure(for: subject)
                return
            }
            importedDraft = draft
            aiDraft = nil
            summary = draft.summary
            tagText = LibraryInsightEditing.tagText(draft.tags)
        }
    }

    private func fillFromLastFm() {
        aiMessage = nil
        isFilling = true
        Task {
            defer { isFilling = false }
            guard let draft = await store.lastFmDraft(for: subject) else {
                aiMessage = store.importFailure(for: subject)
                store.clearFailure(for: subject)
                return
            }
            importedDraft = draft
            aiDraft = nil
            summary = draft.summary
            tagText = LibraryInsightEditing.tagText(draft.tags)
        }
    }

    private func fillFromAppleMusic() {
        aiMessage = nil
        isFilling = true
        Task {
            defer { isFilling = false }
            guard let draft = await store.appleMusicDraft(for: subject, library: library) else {
                aiMessage = store.importFailure(for: subject)
                store.clearFailure(for: subject)
                return
            }
            importedDraft = draft
            aiDraft = nil
            summary = draft.summary
            tagText = LibraryInsightEditing.tagText(draft.tags)
        }
    }

    private func save() {
        store.saveEdit(
            details(),
            summary: summary,
            tags: LibraryInsightEditing.tags(fromText: tagText),
            aiDraft: aiDraft,
            importedDraft: importedDraft,
            library: library
        )
        onSaved()
        dismiss()
    }
}
