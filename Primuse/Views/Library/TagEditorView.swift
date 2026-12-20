import SwiftUI
import PhotosUI
import PrimuseKit
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 用户手动编辑歌曲元数据 ── 标题 / 艺术家 / 专辑 / 年份 / 流派 / 曲号 / 碟号
/// 以及封面。支持安全媒体替换的来源会把修改写入文件内嵌标签；仅支持
/// sidecar 或只读的来源会在界面中明确提示，仍可只保存到 Primuse。写入被拒或
/// 没写成时修改同样保存在 Primuse，说明原因，音乐源能连上时自动再写。
///
/// 自动刮削回写 tag 走 ScrapeOptionsView; 这里是给"刮削抓不到 / 抓错了 /
/// 想自定义命名 / 自己用一张图当封面"场景兜底,完全手工。
struct TagEditorView: View {
    let song: Song
    /// 批量整理时的上下文：调用方给一串待整理的歌，编辑器底部就能直接翻页。
    /// 只传单首(默认)时底部翻页条自动隐藏。
    var queue: [Song] = [] // crash-pattern: allow library-array-property bounded sibling or selected songs in TagEditor navigation queue
    /// 注意参数顺序：onSave 必须排在 onNavigate 前面 —— 既有调用点都用尾随闭包
    /// 传 onSave，Swift 的前向扫描会把尾随闭包绑给第一个函数型参数。
    var onSave: ((Song) -> Void)? = nil
    var onNavigate: ((Song) -> Void)? = nil

    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var fileNameStem: String
    @State private var canRenameFile = false
    @State private var artist: String
    @State private var album: String
    @State private var genre: String
    @State private var yearText: String
    @State private var trackText: String
    @State private var discText: String
    @State private var composer: String
    @State private var bpmText: String
    @State private var mood: String
    @State private var language: String
    @State private var comment: String
    @State private var lyricsText = ""
    @State private var originalLyricsText = ""
    @State private var initialLyricsLines: [LyricLine]?
    @State private var pendingLyricsLines: [LyricLine]?
    @State private var stagedLyricVersions: [String: LyricsVersionDraft] = [:]
    @State private var lyricsHaveSourceConflict = false
    @State private var lyricsSourceSnapshot: LyricsWriteback.EditableSourceSnapshot = .unknown
    @State private var lyricsCacheSnapshot: LyricsDocumentFingerprint?
    @State private var lyricsLoading = true
    @State private var lyricsTarget: LyricsWriteback.Target = .checking
    @State private var lyricsEmbeddingMode: LyricsEmbeddingMode = .off
    @State private var tagMetadataPersistenceMode: TagMetadataPersistenceMode?
    /// 音频文件和所在文件夹能不能写,标签与封面那行说明用。
    @State private var saveLocationAccess: SaveLocationAccess = .unknown
    @State private var showFolderAccessPicker = false
    /// 等用户确认的「改成嵌入音频文件」(这首 / 全部)。
    @State private var pendingEmbedRemedy: SaveLocationPolicy.Remedy?
    /// 保存后只存在 Primuse 的歌词,用户在提示里选了解决办法:办完再把歌词写一次。
    @State private var resavesLyricsAfterRemedy = false
    /// 文件在编辑期间被别处改过、同一项两边都改了:等用户选保留哪边。
    @State private var tagConflict: TagWriteConflict?
    /// 正在问的冲突是批量编辑留下的:选完或关掉都把记录删掉。
    @State private var conflictIsRemembered = false
    /// 保存后提示里给的解决办法(只存在 Primuse 的歌词)。
    @State private var postSaveRemedies: [SaveLocationPolicy.Remedy] = []
    /// 保存已经做完、补救那一步出了错:报错关掉之后照样收尾、回调 `onSave`。
    @State private var finishesAfterAlert = false
    @State private var lyricsErrorMessage: String?
    @State private var writebackErrorMessage: String?
    @State private var writebackNoticeMessage: String?
    @State private var savedSongPendingNotice: Song?
    @State private var isSaving = false
    @State private var saveTask: Task<Void, Never>?
    @State private var activeSaveID: UUID?
    @State private var resolvedServerFilePath: String?
    @State private var coverImportID = UUID()
    @State private var isLoadingCover = false
    @State private var showLyricsDeleteConfirm = false
    @State private var showLyricsEditor = false

    @State private var showResetConfirm = false
    @State private var showEncodingFixes = false
    /// 选中但还没保存的新封面。nil 表示"维持原 song.coverArtFileName"。
    @State private var pickedCoverData: Data?
    private struct CoverSlot {
        let picture: EmbeddedPictureArchive.Picture
        let thumbnail: Data?
    }
    private struct CoverImportTarget {
        let songID: String
        let slotID: String?
    }
    private var coverImportTarget: CoverImportTarget {
        let id = coverSlots.count > 1 && coverSlots.indices.contains(visibleCoverIndex) ? coverSlots[visibleCoverIndex].picture.id : nil
        return CoverImportTarget(songID: initialSong.id, slotID: id)
    }
    @State private var coverSlots: [CoverSlot] = []
    @State private var visibleCoverIndex = 0
    @State private var stagedPictures: [String: Data] = [:]
    @State private var displayPictureID: String?
    @State private var savedDisplayPicture: Data?
    @State private var inspectingPictures = false
    @State private var choosingPictureFile = false

    /// PhotosPicker 的 selection token。change 时把它解码成 Data 存到
    /// pickedCoverData。
    @State private var coverPickerItem: PhotosPickerItem?
    @State private var didApplySplit = false
    /// 候选 chip 的数据源。同目录文件名 / 艺术家 / 流派候选都要扫库，
    /// 放进 body 每敲一个字就全库扫一遍；进入时算一次缓存住。
    @State private var cachedSiblingNames: [String] = []
    @State private var cachedArtistChips: [String] = []
    @State private var cachedGenreChips: [String] = []
    @State private var initialSong: Song

    init(song: Song, queue: [Song] = [], onSave: ((Song) -> Void)? = nil, onNavigate: ((Song) -> Void)? = nil) {
        self.song = song; self.queue = queue; self.onSave = onSave; self.onNavigate = onNavigate
        _title = State(initialValue: song.title)
        _fileNameStem = State(initialValue: ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension)
        _artist = State(initialValue: song.artistName ?? "")
        _album = State(initialValue: song.albumTitle ?? "")
        _genre = State(initialValue: song.genre ?? "")
        _yearText = State(initialValue: song.year.map(String.init) ?? "")
        _trackText = State(initialValue: song.trackNumber.map(String.init) ?? "")
        _discText = State(initialValue: song.discNumber.map(String.init) ?? "")
        _composer = State(initialValue: song.composer ?? "")
        _bpmText = State(initialValue: song.bpm.map(String.init) ?? "")
        _mood = State(initialValue: song.mood ?? "")
        _language = State(initialValue: song.language ?? "")
        _comment = State(initialValue: song.comment ?? "")
        _initialSong = State(initialValue: song)
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            legacyBody
            #endif
        }
        #if os(iOS)
        .fileImporter(isPresented: $choosingPictureFile, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            let target = coverImportTarget
            Task {
                do {
                    let bytes = try await Task.detached(priority: .userInitiated) {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                        return try Data(contentsOf: url)
                    }.value
                    await preparePickedCover(bytes, for: target)
                } catch { writebackErrorMessage = error.localizedDescription }
            }
        }
        #endif
        .task(id: song.id) { await loadEmbeddedPictures(for: library.visibleSong(id: song.id) ?? song) }
        .task(id: song.id) {
            resolvedServerFilePath = nil
            let current = library.song(id: song.id) ?? song
            let source = sourcesStore.source(id: current.sourceID)
            guard SongPathPresentationPolicy.needsServerFilePathRefresh(for: current, sourceType: source?.type) else { return }
            let fetched = await sourceManager.refreshServerFilePath(for: current, in: library, source: source)
            guard !Task.isCancelled else { return }
            resolvedServerFilePath = fetched
        }
        .task(id: song.id) {
            let requestedSongID = song.id
            if initialSong.id != requestedSongID {
                // Live-player hosts can swap their `song` value while this
                // editor (or a picker it launched) is still open. Close that
                // single-song session instead of ever applying A's state to B.
                guard onNavigate != nil else {
                    dismiss()
                    return
                }
                resetEditorState(for: song)
            }
            computeCandidates()
            let canRename = await sourceManager.canRenameSongFile(song)
            guard !Task.isCancelled, song.id == requestedSongID else { return }
            canRenameFile = canRename
            await loadLyricsEditor()
            guard !Task.isCancelled, song.id == requestedSongID else { return }
            let mode = await sourceManager.tagMetadataPersistenceMode(for: song)
            guard !Task.isCancelled, song.id == requestedSongID else { return }
            tagMetadataPersistenceMode = mode
            let access = await sourceManager.saveLocationAccess(for: song)
            guard !Task.isCancelled, song.id == requestedSongID else { return }
            saveLocationAccess = access
            // 批量编辑时同一项两边都改了、还没选的:打开这首歌就接着问。
            if tagConflict == nil,
               let remembered = PendingTagConflictStore.shared.conflict(for: library.storedSong(id: song.id) ?? song) {
                conflictIsRemembered = true
                tagConflict = remembered
            }
        }
        .onDisappear { cancelActiveSave() }
        .alert(String(localized: "tag_editor_lyrics_error_title"), isPresented: Binding(
            get: { lyricsErrorMessage != nil }, set: { if !$0 { lyricsErrorMessage = nil } }
        )) {
            Button(String(localized: "done"), role: .cancel) { finishIfSaveCompleted() }
        } message: { Text(lyricsErrorMessage ?? "") }
        .alert(String(localized: "tag_editor_writeback_error_title"), isPresented: Binding(
            get: { writebackErrorMessage != nil }, set: { if !$0 { writebackErrorMessage = nil } }
        )) {
            Button(String(localized: "done"), role: .cancel) { finishIfSaveCompleted() }
        } message: { Text(writebackErrorMessage ?? "") }
        .alert(String(localized: "tag_editor_writeback_notice_title"), isPresented: Binding(
            get: { writebackNoticeMessage != nil }, set: { if !$0 { writebackNoticeMessage = nil } }
        )) {
            ForEach(postSaveRemedies, id: \.self) { remedy in
                Button(remedy.title) { startRemedy(remedy, resavingLyrics: true) }
            }
            Button(String(localized: "done"), role: .cancel) { finishAfterNotice() }
        } message: { Text(writebackNoticeMessage ?? "") }
        .modifier(TagEditorSaveLocationPrompts(
            showsFolderPicker: $showFolderAccessPicker,
            pendingEmbedRemedy: $pendingEmbedRemedy,
            conflict: $tagConflict,
            onFolderPicked: { result in handleFolderAccessPick(result) },
            onEmbedConfirmed: { remedy in applyEmbedRemedy(remedy) },
            onEmbedCancelled: { cancelRemedy() },
            onConflictResolved: { resolution in
                forgetRememberedConflict()
                startSave(resolvedConflict: resolution)
            },
            onConflictCancelled: { forgetRememberedConflict() }
        ))
        #if os(macOS)
        // iOS 的这个确认挂在工具栏的「保存」上（见 legacyBody）。
        .confirmationDialog(
            String(localized: "tag_editor_lyrics_delete_confirm_title"),
            isPresented: $showLyricsDeleteConfirm,
            titleVisibility: .visible
        ) {
            lyricsDeleteConfirmActions
        } message: {
            Text(String(localized: "tag_editor_lyrics_delete_confirm_message"))
        }
        #endif
        #if os(iOS)
        .fullScreenCover(isPresented: $showLyricsEditor) {
            embeddedLyricsEditor
        }
        #else
        .sheet(isPresented: $showLyricsEditor) {
            embeddedLyricsEditor
        }
        #endif
        .sheet(isPresented: $showEncodingFixes) {
            EncodingFixPicker(
                fixes: encodingFixes,
                originalFields: encodingFixableFields,
                onPick: { fix in
                    applyEncodingFix(fix)
                    showEncodingFixes = false
                }
            )
        }
    }

    @ViewBuilder
    private var lyricsDeleteConfirmActions: some View {
        Button(String(localized: "tag_editor_lyrics_delete"), role: .destructive) {
            startSave(allowLyricsRemoval: true)
        }
        Button(String(localized: "cancel"), role: .cancel) {}
    }

    private var embeddedLyricsEditor: some View {
        LyricsEditorView(
            song: song,
            text: $lyricsText,
            initialLines: pendingLyricsLines ?? initialLyricsLines,
            allowsStructuredOnlyTranslationEditing: LyricsWriteback
                .allowsStructuredOnlyTranslationEditing(
                    for: pendingLyricsLines ?? initialLyricsLines,
                    mode: lyricsWritebackMode
                ),
            stagedVersions: stagedLyricVersions,
            onStageVersions: { drafts in
                stagedLyricVersions = drafts
                showLyricsEditor = false
            },
            onVersionsChanged: { removed in
                for id in removed { stagedLyricVersions.removeValue(forKey: id) }
                await loadLyricsEditor()
            }
        ) { committed, lines in
            lyricsText = committed
            pendingLyricsLines = lines
            showLyricsEditor = false
        }
    }

    /// 编码修正入口。乱码是"看得见就能判断"的问题, 所以入口常驻 —— 启发式
    /// 漏检时用户仍能自己进来试。
    @ViewBuilder
    private var encodingFixButton: some View {
        Button {
            showEncodingFixes = true
        } label: {
            Label(
                String(localized: "tag_editor_encoding_fix"),
                systemImage: encodingLooksSuspicious
                    ? "exclamationmark.triangle"
                    : "character.cursor.ibeam"
            )
            .font(.subheadline)
            .foregroundStyle(encodingLooksSuspicious ? .orange : .secondary)
        }
        .disabled(isSaving || encodingFixes.isEmpty)
    }

    private var legacyBody: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        filenameHeader
                        suggestionCard
                        titleField
                        artistField
                        albumAndYearFields
                        genreField
                        moreFieldsSection
                        lyricsCard
                        SongMotionCoverCard(song: song)
                            .disabled(isSaving)
                        resetRow
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !navigationQueue.isEmpty { queueNavigationBar }
            }
            .floatingInputPanelClearance()
            .navigationTitle(String(localized: "tag_editor_title_navigation"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "cancel")) { cancelEditing() }
                        .disabled(isLoadingCover)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { requestSave() } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text(String(localized: "save"))
                        }
                    }
                    .disabled(!canSubmitChanges)
                    // 保存时要清空歌词的确认挂在「保存」上，从按钮长出来。
                    .confirmationDialog(
                        String(localized: "tag_editor_lyrics_delete_confirm_title"),
                        isPresented: $showLyricsDeleteConfirm,
                        titleVisibility: .visible
                    ) {
                        lyricsDeleteConfirmActions
                    } message: {
                        Text(String(localized: "tag_editor_lyrics_delete_confirm_message"))
                    }
                }
            }
            .onChange(of: coverPickerItem) { _, newItem in
                Task { await loadPickedCover(newItem) }
            }
        }
    }

    // MARK: - 文件名 + 一键拆分

    /// 文件名摆最上面。大多数需要手工整理的歌，答案本来就写在文件名里 ——
    /// 点一下拆好填进去，比逐字段打字快得多。
    private var filenameHeader: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                if coverSlots.count > 1 {
                    stackedCovers(size: 76)
                } else {
                    coverPreview(size: 84, cornerRadius: 8)
                        .frame(width: 76, height: 76)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                Menu {
                    Button(String(localized: "artwork_choose_photo")) { presentCoverPicker() }
                    Button(String(localized: "artwork_choose_image_file")) { choosingPictureFile = true }
                        .accessibilityIdentifier("tagEditor.cover.chooseFile")
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 26, height: 26)
                        .background(.background, in: Circle())
                        .overlay { Circle().stroke(.primary.opacity(0.12), lineWidth: 0.5) }
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: 5)
                .accessibilityLabel(Text("tag_editor_mac_change_cover"))
                .accessibilityIdentifier("tagEditor.cover.replace")
                .disabled(coverPickerUnavailable)
            }

            if !fileNameDisplay.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("tag_editor_filename_label")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    fileNameEditor

                    Button {
                        applyFilenameSplit()
                    } label: {
                        Label("tag_editor_split_filename", systemImage: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background {
                                Capsule().fill(
                                    didApplySplit ? Color.secondary.opacity(0.14) : Color.accentColor.opacity(0.14)
                                )
                            }
                            .foregroundStyle(didApplySplit ? Color.secondary : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(splitPreview == nil)

                    if let preview = splitPreview {
                        Text(String(
                            format: String(localized: "tag_editor_split_preview %@ %@"),
                            preview.artist ?? String(localized: "unknown_artist"),
                            preview.title
                        ))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                }
            }

            Spacer(minLength: 0)
        }
    }

    private var locationSong: Song {
        guard sourcesStore.source(id: initialSong.sourceID)?.type.isServerLibrary == true else { return initialSong }
        var current = library.song(id: initialSong.id) ?? initialSong
        if let resolved = SongPathPresentationPolicy.resolvedServerFilePath(
            existing: current.serverFilePath,
            fetched: resolvedServerFilePath
        ) {
            current.serverFilePath = resolved
        }
        return current
    }

    private static func filenamePath(for song: Song, sourceType: MusicSourceType?) -> String? {
        if let path = song.serverFilePath { return path }
        if sourceType?.isServerLibrary == true || sourceType == .upnp { return nil }
        return song.filePath
    }

    private var fileNameDisplay: String {
        let current = locationSong
        let path = Self.filenamePath(for: current, sourceType: sourcesStore.source(id: current.sourceID)?.type)
        return path.map { ($0 as NSString).lastPathComponent } ?? ""
    }

    private var requestedRenameStem: String? {
        guard canRenameFile, fileNameStem != (fileNameDisplay as NSString).deletingPathExtension else { return nil }
        return fileNameStem
    }

    private var fileNameEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            if canRenameFile {
                HStack(spacing: 4) {
                    TextField("tag_editor_filename_label", text: $fileNameStem)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("tagEditor.fileName")
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    Text(verbatim: "." + (fileNameDisplay as NSString).pathExtension)
                        .foregroundStyle(.secondary)
                }
                Menu {
                    Button("song_file_rename_artist_title") {
                        fileNameStem = AudioFileRenamePlan.suggestedStem(title: title, artist: artist)
                    }
                    Button("song_file_rename_track_title") {
                        fileNameStem = AudioFileRenamePlan.suggestedStem(title: title, artist: "", track: Int(trackText))
                    }
                    Button("reset") {
                        fileNameStem = (fileNameDisplay as NSString).deletingPathExtension
                    }
                } label: {
                    Label("song_file_rename_from_tags", systemImage: "wand.and.stars")
                }
                .font(.caption.weight(.semibold))
                .accessibilityIdentifier("tagEditor.generateFileName")
            } else {
                Text(fileNameDisplay).lineLimit(2).truncationMode(.middle)
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .disabled(isSaving || isLoadingCover)
    }

    /// 当前规则下的拆分结果。空标题的结果不算数 —— 那说明规则不适用。
    private var splitPreview: FilenameTagParser.ParsedTags? {
        let parsed = FilenameTagParser.parse(fileNameDisplay, pattern: suggestedPattern)
        guard !parsed.title.isEmpty else { return nil }
        return parsed
    }

    /// 用同目录的邻居一起猜规则。单看一个文件名分不清 `A - B` 里谁是艺术家，
    /// 一整个文件夹放在一起看就分得清了。
    private var suggestedPattern: FilenameTagParser.Pattern {
        FilenameTagParser.suggestedPattern(for: cachedSiblingNames)
    }

    /// 扫库拿候选。只在进入编辑器 / 翻页换歌时跑一次。
    private func computeCandidates() {
        let sourceType = sourcesStore.source(id: song.sourceID)?.type
        let path = Self.filenamePath(for: locationSong, sourceType: sourceType)
        let directory = path.map { ($0 as NSString).deletingLastPathComponent } ?? ""
        let siblings: [String]
        if directory.isEmpty {
            siblings = [fileNameDisplay]
        } else {
            let directorySongs = (try? library.catalogHost?.mirror.caughtUpCatalog?.directorySongs(
                sourceID: song.sourceID,
                directory: AlbumArtistInferencePolicy.directory(ofPath: locationSong.filePath),
                scope: .visible,
                limit: 60
            )) ?? nil
            let names = (directorySongs ?? []).lazy
                .compactMap { Self.filenamePath(for: $0, sourceType: sourceType) }
                .filter { ($0 as NSString).deletingLastPathComponent == directory }
                .prefix(60)
                .map { ($0 as NSString).lastPathComponent }
            siblings = names.isEmpty ? [fileNameDisplay] : Array(names)
        }
        cachedSiblingNames = siblings

        var artists: [String] = []
        var seenArtists = Set<String>()
        func appendArtist(_ value: String?) {
            guard let value, !value.isEmpty,
                  seenArtists.insert(value.lowercased()).inserted else { return }
            artists.append(value)
        }
        for candidate in FilenameTagParser.candidates(for: fileNameDisplay) {
            appendArtist(candidate.tags.artist)
        }
        for neighbour in FilenameTagParser.neighbouringArtists(from: siblings) {
            appendArtist(neighbour)
        }
        if let albumID = song.albumID, !albumID.isEmpty {
            let albumArtist = library.albumSongs(albumID).first {
                $0.artistName?.isEmpty == false
            }?.artistName
            appendArtist(albumArtist)
        }
        cachedArtistChips = Array(artists.prefix(5))

        cachedGenreChips = library.catalogGenres()
            .sorted { $0.songCount == $1.songCount ? $0.name.lowercased() < $1.name.lowercased() : $0.songCount > $1.songCount }
            .prefix(12)
            .map(\.name)
    }

    private func applyFilenameSplit() {
        guard let parsed = splitPreview else { return }
        title = parsed.title
        if let parsedArtist = parsed.artist, !parsedArtist.isEmpty {
            artist = parsedArtist
        }
        if let track = parsed.trackNumber, trackText.isEmpty {
            trackText = String(track)
        }
        didApplySplit = true
    }

    // MARK: - 建议修改

    /// 规则整理对这一首给出的建议。只列用户还没动过的字段 —— 采用了、或者
    /// 自己改过了，那一条就不再出现。只填进表单，保存仍由用户点。
    private var tagSuggestions: [TagCleanupProposal] {
        guard !song.isCueTrack else { return [] }
        let year = Calendar.current.component(.year, from: Date())
        return TagCleanupPolicy.proposals(
            for: [BatchTagEditService.cleanupSong(song)],
            currentYear: year
        )
        .filter { editorText(for: $0.field) == ($0.oldValue ?? "") }
        .sorted { $0.field.sortOrder < $1.field.sortOrder }
    }

    private func editorText(for field: TagCleanupField) -> String {
        switch field {
        case .title: title
        case .artist: artist
        case .albumArtist: song.albumArtistName ?? ""
        case .album: album
        case .genre: genre
        case .year: yearText
        case .trackNumber: trackText
        case .discNumber: discText
        case .mood: mood
        }
    }

    private func applySuggestion(_ proposal: TagCleanupProposal) {
        let value = proposal.newValue ?? ""
        switch proposal.field {
        case .title: title = value
        case .artist: artist = value
        case .albumArtist, .mood: break
        case .album: album = value
        case .genre: genre = value
        case .year: yearText = value
        case .trackNumber: trackText = value
        case .discNumber: discText = value
        }
    }

    @ViewBuilder
    private var suggestionCard: some View {
        let suggestions = tagSuggestions
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label(String(localized: "tag_editor_suggestions_title"), systemImage: "wand.and.sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Spacer(minLength: 8)
                    if suggestions.count > 1 {
                        Button(String(localized: "tag_editor_suggestions_apply_all")) {
                            withAnimation(PMMotion.control.animation) {
                                suggestions.forEach(applySuggestion)
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                }
                ForEach(suggestions) { proposal in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(proposal.field.titleKey)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(proposal.oldValue ?? String(localized: "batch_edit_value_empty"))
                                    .strikethrough(proposal.oldValue != nil)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Image(systemName: "arrow.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                                Text(proposal.newValue ?? String(localized: "batch_edit_value_cleared"))
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                            }
                            .font(.subheadline)
                            if let reason = proposal.reasonText {
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 8)
                        Button(String(localized: "tag_editor_suggestion_apply")) {
                            withAnimation(PMMotion.control.animation) { applySuggestion(proposal) }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.accentColor.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .disabled(isSaving || isLoadingCover)
            .transition(.opacity)
        }
    }

    // MARK: - 字段 + 候选

    private var titleField: some View {
        VStack(alignment: .leading, spacing: 7) {
            fieldLabel("tag_editor_title")
            editableField(text: $title, placeholder: "tag_editor_title")

            chipRow(titleCandidates) { candidate in
                title = candidate
            }
        }
    }

    /// 歌名候选：各条拆分规则给出的不同解释。用户不用猜规则叫什么，
    /// 直接看结果选。
    private var titleCandidates: [String] {
        var seen = Set<String>()
        return FilenameTagParser.candidates(for: fileNameDisplay)
            .map(\.tags.title)
            .filter { $0 != title && !$0.isEmpty && seen.insert($0).inserted }
    }

    private var artistField: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                fieldLabel("tag_editor_artist")
                Spacer()
                if !artistCandidates.isEmpty {
                    Text("tag_editor_tap_candidate_hint")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            editableField(text: $artist, placeholder: "tag_editor_artist")

            chipRow(artistCandidates) { candidate in
                artist = candidate
            }
        }
    }

    /// 艺术家候选。已经填成候选值的那一项就不再重复列出来。
    private var artistCandidates: [String] {
        cachedArtistChips.filter { $0.lowercased() != artist.lowercased() }
    }

    private var albumAndYearFields: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("tag_editor_album")
                editableField(text: $album, placeholder: "tag_editor_album")
            }

            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("tag_editor_year")
                editableField(text: $yearText, placeholder: "tag_editor_year", keyboard: .numberPad)
            }
            .frame(width: 108)
        }
    }

    private var genreField: some View {
        VStack(alignment: .leading, spacing: 7) {
            fieldLabel("tag_editor_genre")
            editableField(text: $genre, placeholder: "tag_editor_genre")

            genreChipRow
        }
    }

    /// 流派可以多选:点一个加进去,再点一次拿掉;已选的高亮。几个流派在字段里用分号隔开,
    /// 这首歌会同时出现在每个流派下。
    @ViewBuilder
    private var genreChipRow: some View {
        let selected = GenreTagValues.browseNames(in: genre, format: song.fileFormat)
        let selectedKeys = Set(selected.map { $0.lowercased() })
        // 字段里已有、但不在常用候选里的也列出来,方便点掉。
        let candidates = genreCandidates + selected.filter { name in
            !genreCandidates.contains { $0.lowercased() == name.lowercased() }
        }
        if !candidates.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(candidates, id: \.self) { candidate in
                        let isSelected = selectedKeys.contains(candidate.lowercased())
                        Button {
                            toggleGenre(candidate)
                        } label: {
                            Text(candidate)
                                .font(.caption)
                                .lineLimit(1)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.14),
                                    in: Capsule()
                                )
                                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 1)
            }
            .pmStopsAtVerticalBar()
            .scrollClipDisabled()
        }
    }

    private func toggleGenre(_ candidate: String) {
        var names = GenreTagValues.browseNames(in: genre, format: song.fileFormat)
        if let index = names.firstIndex(where: { $0.lowercased() == candidate.lowercased() }) {
            names.remove(at: index)
        } else {
            names.append(candidate)
        }
        genre = GenreTagValues.joined(names) ?? ""
    }

    /// 流派候选取库里已用过的，按使用频次排。让用户复用既有写法，
    /// 而不是每次自己想一个近义词。
    private var genreCandidates: [String] {
        cachedGenreChips
    }

    private var moreFieldsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 7) {
                    fieldLabel("tag_editor_track")
                    editableField(text: $trackText, placeholder: "tag_editor_track", keyboard: .numberPad)
                }
                VStack(alignment: .leading, spacing: 7) {
                    fieldLabel("tag_editor_disc")
                    editableField(text: $discText, placeholder: "tag_editor_disc", keyboard: .numberPad)
                }
                VStack(alignment: .leading, spacing: 7) {
                    fieldLabel("tag_editor_bpm")
                    editableField(text: $bpmText, placeholder: "tag_editor_bpm", keyboard: .numberPad)
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("tag_editor_composer")
                editableField(text: $composer, placeholder: "tag_editor_composer")
            }
            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("tag_editor_mood")
                editableField(text: $mood, placeholder: "tag_editor_mood")
                CustomTagChips(text: $mood) { GenreTagValues.names(in: initialSong.mood) }
            }
            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("tag_editor_language")
                editableField(text: $language, placeholder: "tag_editor_language")
            }
            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("tag_editor_comment")
                editableField(text: $comment, placeholder: "tag_editor_comment")
            }
            encodingFixButton.padding(.top, 2)
        }
    }

    private var lyricsCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            fieldLabel("tag_editor_lyrics_section")

            Button {
                showLyricsEditor = true
            } label: {
                HStack(spacing: 12) {
                    if lyricsLoading {
                        ProgressView().controlSize(.small)
                        Text(String(localized: "tag_editor_lyrics_writeback_checking"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(lyricsSummaryTitle)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(lyricsSummaryDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(14)
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.secondary.opacity(0.08))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(
                                    hasLyricsChanges ? Color.accentColor.opacity(0.5) : Color.secondary.opacity(0.14),
                                    lineWidth: hasLyricsChanges ? 1 : 0.5
                                )
                        }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(lyricsLoading || isSaving)
            .accessibilityIdentifier("tagEditor.lyrics")

            if showsNewLyricsWritebackStatus {
                lyricsWritebackStatus
                    .font(.caption2)
            }
            lyricsRemedyButtons
        }
    }

    private var resetRow: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(tagMetadataStatusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                tagRemedyButtons
            }
            Spacer(minLength: 10)
            Button(role: .destructive) {
                showResetConfirm = true
            } label: {
                Label("tag_editor_reset", systemImage: "arrow.uturn.backward")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .disabled(!hasChanges || isSaving || isLoadingCover)
            // 挂在触发按钮上，弹框从按钮长出来而不是贴在整页边缘。
            .confirmationDialog(
                String(localized: "tag_editor_reset_confirm"),
                isPresented: $showResetConfirm,
                titleVisibility: .visible
            ) {
                Button(String(localized: "tag_editor_reset"), role: .destructive) { resetFromOriginal() }
                Button(String(localized: "cancel"), role: .cancel) {}
            }
        }
        .padding(.top, 4)
    }

    private func fieldLabel(_ key: String.LocalizationValue) -> some View {
        Text(String(localized: key))
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func editableField(
        text: Binding<String>,
        placeholder: String.LocalizationValue,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        HStack(spacing: 8) {
            TextField(String(localized: placeholder), text: text)
                .font(.system(size: 15))
                .keyboardType(keyboard)
                .textInputAutocapitalization(keyboard == .default ? .words : .never)

            if !text.wrappedValue.isEmpty {
                Button {
                    text.wrappedValue = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            text.wrappedValue.isEmpty
                                ? Color.secondary.opacity(0.14)
                                : Color.accentColor.opacity(0.35),
                            lineWidth: 0.8
                        )
                }
        }
    }

    @ViewBuilder
    private func chipRow(_ candidates: [String], onPick: @escaping (String) -> Void) -> some View {
        if !candidates.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(candidates, id: \.self) { candidate in
                        Button {
                            onPick(candidate)
                        } label: {
                            Text(candidate)
                                .font(.caption)
                                .lineLimit(1)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 1)
            }
            .pmStopsAtVerticalBar()
            .scrollClipDisabled()
        }
    }

    // MARK: - 批量翻页

    /// 翻页队列排除当前这首，用它判断底部条要不要出现。
    private var navigationQueue: [Song] {
        queue.count > 1 ? queue : []
    }

    private var currentQueueIndex: Int? {
        navigationQueue.firstIndex { $0.id == song.id }
    }

    private var queueNavigationBar: some View {
        let index = currentQueueIndex
        let previous = index.flatMap { $0 > 0 ? navigationQueue[$0 - 1] : nil }
        let next = index.flatMap { $0 + 1 < navigationQueue.count ? navigationQueue[$0 + 1] : nil }

        return HStack(spacing: 12) {
            Button {
                if let previous { navigate(to: previous) }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .background(Color.secondary.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(previous == nil || isSaving || lyricsLoading || isLoadingCover)
            .opacity(previous == nil ? 0.35 : 1)

            VStack(spacing: 3) {
                Text(next.map {
                    String(format: String(localized: "tag_editor_next_song %@"), $0.title)
                } ?? String(localized: "tag_editor_queue_last"))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let index {
                    Text(String(
                        format: String(localized: "tag_editor_queue_position %lld %lld"),
                        index + 1,
                        navigationQueue.count
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)

            Button {
                if let next { navigate(to: next) }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .background(Color.accentColor.opacity(0.16), in: Circle())
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(next == nil || isSaving || lyricsLoading || isLoadingCover)
            .opacity(next == nil ? 0.35 : 1)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// 翻页前先把当前这首存掉 —— 用户在这一屏做的修改不该因为翻页而丢失。
    private func navigate(to target: Song) {
        guard let onNavigate else { return }
        if canSubmitChanges {
            startSave { if $0 { onNavigate(target) } }
        } else {
            onNavigate(target)
        }
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                if coverSlots.count > 1 {
                    stackedCovers(size: 56)
                } else {
                    coverPreview(size: 56, cornerRadius: 6)
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                        }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "tag_editor_mac_title"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Text(String(localized: "tag_editor_mac_subtitle"))
                        .font(PMFont.caption)
                        .foregroundStyle(PMColor.textMuted)
                }

                Spacer()

                MotionCoverMacButton(owner: .song(song.id), albumID: song.albumID) {
                    Label(String(localized: "motion_cover_title"), systemImage: "film")
                        .font(PMFont.bodyM)
                        .foregroundStyle(PMColor.text)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(PMColor.glassBtn, in: .rect(cornerRadius: 5))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                        }
                }

                PhotosPicker(
                    selection: $coverPickerItem,
                    matching: .images,
                    preferredItemEncoding: .current,
                    photoLibrary: .shared()
                ) {
                    Label(String(localized: "tag_editor_mac_change_cover"), systemImage: "photo.on.rectangle")
                        .font(PMFont.bodyM)
                        .foregroundStyle(PMColor.text)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(PMColor.glassBtn, in: .rect(cornerRadius: 5))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                        }
                }
                .buttonStyle(.plain)
                .disabled(coverPickerUnavailable)
                .accessibilityIdentifier("tagEditor.cover.replace")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            ScrollView {
                VStack(spacing: 6) {
                    if canRenameFile {
                        fileNameEditor.padding(.vertical, 8)
                    }
                    suggestionCard
                        .padding(.bottom, tagSuggestions.isEmpty ? 0 : 6)
                    macField(String(localized: "tag_editor_title"), text: $title, original: initialSong.title)
                    macField(String(localized: "tag_editor_artist"), text: $artist, original: initialSong.artistName ?? "")
                    macField(String(localized: "tag_editor_album"), text: $album, original: initialSong.albumTitle ?? "")
                    macField(String(localized: "tag_editor_composer"), text: $composer, original: initialSong.composer ?? "")
                    macEncodingFixRow
                    macReadOnlyField(String(localized: "tag_editor_field_format"), value: song.detailedFormatName)
                    macReadOnlyField(String(localized: "tag_editor_field_audio_spec"), value: macAudioSpec)
                    macField(String(localized: "tag_editor_genre"), text: $genre, original: initialSong.genre ?? "")
                    genreChipRow
                    macField(String(localized: "tag_editor_year"), text: $yearText, original: initialSong.year.map(String.init) ?? "")

                    HStack(spacing: 10) {
                        macField(String(localized: "tag_editor_track"), text: $trackText, original: initialSong.trackNumber.map(String.init) ?? "")
                        macField(String(localized: "tag_editor_disc"), text: $discText, original: initialSong.discNumber.map(String.init) ?? "")
                    }
                    macField(String(localized: "tag_editor_bpm"), text: $bpmText, original: initialSong.bpm.map(String.init) ?? "")
                    macField(String(localized: "tag_editor_mood"), text: $mood, original: initialSong.mood ?? "")
                    CustomTagChips(text: $mood) { GenreTagValues.names(in: initialSong.mood) }
                    macField(String(localized: "tag_editor_language"), text: $language, original: initialSong.language ?? "")
                    macField(String(localized: "tag_editor_comment"), text: $comment, original: initialSong.comment ?? "")

                    macLyricsEditor

                    macReadOnlyField(String(localized: "tag_editor_field_file_size"), value: macFileSizeText)
                    macReadOnlyField(String(localized: "tag_editor_field_duration"), value: macDurationText)
                    if let path = SongPathPresentationPolicy.displayPath(for: locationSong, sourceType: sourcesStore.source(id: initialSong.sourceID)?.type) {
                        macReadOnlyField(String(localized: "tag_editor_field_location"), value: path, monospace: true)
                    }

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(PMColor.textFaint)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(tagMetadataStatusText)
                                .font(PMFont.caption)
                                .foregroundStyle(PMColor.textFaint)
                                .fixedSize(horizontal: false, vertical: true)
                            tagRemedyButtons
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(PMColor.rowHover, in: .rect(cornerRadius: 6))
                    .padding(.top, 6)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            HStack(spacing: 10) {
                Text(hasChanges
                     ? String(format: String(localized: "tag_editor_mac_changed_format"), macChangedCount)
                     : String(localized: "tag_editor_mac_unchanged"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hasChanges ? PMColor.brand : PMColor.textFaint)

                Spacer()

                Button {
                    showResetConfirm = true
                } label: {
                    Text(String(localized: "tag_editor_reset"))
                        .font(PMFont.bodyM)
                        .foregroundStyle(hasChanges ? PMColor.text : PMColor.textFaint)
                        .frame(height: 26)
                        .padding(.horizontal, 12)
                        .background(PMColor.glassBtn, in: .rect(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .disabled(!hasChanges || lyricsLoading || isSaving || isLoadingCover)

                Button {
                    cancelEditing()
                } label: {
                    Text(String(localized: "cancel"))
                        .font(PMFont.bodyM)
                        .foregroundStyle(PMColor.text)
                        .frame(height: 26)
                        .padding(.horizontal, 14)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .disabled(isLoadingCover)

                Button {
                    requestSave()
                } label: {
                    Group {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(String(localized: "tag_editor_mac_save"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(height: 26)
                    .padding(.horizontal, 14)
                    .background(hasChanges ? PMColor.brand : PMColor.textFaint.opacity(0.45),
                                in: .rect(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .disabled(!canSubmitChanges)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 620)
        .background(PMColor.bg)
        .foregroundStyle(PMColor.text)
        .confirmationDialog(
            String(localized: "tag_editor_reset_confirm"),
            isPresented: $showResetConfirm,
            titleVisibility: .visible
        ) {
            Button(String(localized: "tag_editor_reset"), role: .destructive) { resetFromOriginal() }
            Button(String(localized: "cancel"), role: .cancel) {}
        }
        .task(id: coverPickerItem) { await loadPickedCover(coverPickerItem) }
    }

    private func macField(_ label: String, text: Binding<String>, original: String) -> some View {
        let changed = fieldChanged(text.wrappedValue, original)

        return HStack(spacing: 10) {
            Text(label)
                .font(PMFont.bodyS)
                .foregroundStyle(PMColor.textMuted)
                .frame(width: 110, alignment: .leading)

            TextField(label, text: text, prompt: Text(verbatim: "—"))
                .textFieldStyle(.plain)
                .font(PMFont.bodyS)
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(PMColor.bgElev, in: .rect(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(changed ? PMColor.brand.opacity(0.55) : PMColor.dividerStrong, lineWidth: 0.5)
                }

            Circle()
                .fill(changed ? PMColor.brand : .clear)
                .frame(width: 8, height: 8)
                .help(changed ? Text(String(localized: "tag_editor_mac_field_changed")) : Text(verbatim: ""))
        }
    }

    /// 与 macField 对齐的编码修正行 —— 左侧留出同宽标签列, 按钮落在输入框位置。
    private var macEncodingFixRow: some View {
        HStack(spacing: 10) {
            Text(verbatim: "")
                .frame(width: 110, alignment: .leading)

            Button {
                showEncodingFixes = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: encodingLooksSuspicious
                          ? "exclamationmark.triangle"
                          : "character.cursor.ibeam")
                        .font(.system(size: 10, weight: .semibold))
                    Text(String(localized: "tag_editor_encoding_fix"))
                        .font(PMFont.caption)
                }
                .foregroundStyle(encodingLooksSuspicious ? PMColor.brand : PMColor.textMuted)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            encodingLooksSuspicious
                                ? PMColor.brand.opacity(0.5)
                                : PMColor.dividerStrong,
                            lineWidth: 0.5
                        )
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isSaving || encodingFixes.isEmpty)

            Spacer(minLength: 0)

            Circle().fill(.clear).frame(width: 8, height: 8)
        }
    }

    private func macReadOnlyField(_ label: String, value: String, monospace: Bool = false) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(PMFont.bodyS)
                .foregroundStyle(PMColor.textMuted)
                .frame(width: 110, alignment: .leading)

            Text(value.isEmpty ? "—" : value)
                .font(monospace ? .system(size: 11.5, design: .monospaced) : PMFont.bodyS)
                .foregroundStyle(value.isEmpty ? PMColor.textFaint : PMColor.text)
                .lineLimit(monospace ? nil : 1)
                .fixedSize(horizontal: false, vertical: monospace)
                .textSelection(.enabled)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, monospace ? 5 : 0)
                .frame(minHeight: monospace ? 34 : 26)
                .background(PMColor.bgElev.opacity(0.72), in: .rect(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
                }

            Circle()
                .fill(.clear)
                .frame(width: 8, height: 8)
        }
    }

    private var macChangedCount: Int {
        metadataEdits.count + extendedChangeCount + (requestedRenameStem == nil ? 0 : 1)
            + (pickedCoverData == nil ? 0 : 1) + stagedPictures.count + (displayPictureID == nil ? 0 : 1) + (hasLyricsChanges ? 1 : 0)
    }

    private var macLyricsEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "tag_editor_lyrics_section"))
                .font(PMFont.bodyS)
                .foregroundStyle(PMColor.textMuted)
            // 说明里有落在哪里、为什么、怎么解决,一行放不下,单独占几行。
            if showsNewLyricsWritebackStatus {
                lyricsWritebackStatus
                    .font(PMFont.caption)
            }
            lyricsRemedyButtons

            Button {
                showLyricsEditor = true
            } label: {
                HStack(spacing: 10) {
                    if lyricsLoading {
                        ProgressView().controlSize(.small)
                        Text(String(localized: "tag_editor_lyrics_writeback_checking"))
                            .font(PMFont.caption)
                            .foregroundStyle(PMColor.textMuted)
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(lyricsSummaryTitle)
                                .font(PMFont.bodyS)
                                .foregroundStyle(PMColor.text)
                            Text(lyricsSummaryDetail)
                                .font(PMFont.caption)
                                .foregroundStyle(PMColor.textMuted)
                        }
                    }
                    Spacer()
                    if !lyricsLoading {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PMColor.textFaint)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(lyricsLoading || isSaving)
            .background(PMColor.bgElev, in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(hasLyricsChanges ? PMColor.brand.opacity(0.55) : PMColor.dividerStrong, lineWidth: 0.5)
            }

            if !lyricsLoading, !lyricsPreviewLines.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(lyricsPreviewLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PMColor.textFaint)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 2)
            }

            lyricsEditorControls

            Text(String(localized: "tag_editor_lyrics_format_hint"))
                .font(PMFont.caption)
                .foregroundStyle(PMColor.textFaint)
        }
        .padding(.top, 6)
    }

    private var macAudioSpec: String {
        let parts = [song.formattedSampleRate, song.formattedBitDepthDetail, song.formattedBitRate]
            .compactMap { $0 }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private var macFileSizeText: String {
        guard song.fileSize > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: song.fileSize, countStyle: .file)
    }

    private var macDurationText: String {
        guard song.duration > 0 else { return "—" }
        let total = song.duration.rounded().finiteInt()
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func fieldChanged(_ current: String, _ original: String) -> Bool {
        current.trimmingCharacters(in: .whitespacesAndNewlines)
            != original.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #endif

    /// 摘要区展示前几行,让用户不进编辑器也能确认这首歌到底有没有歌词。
    private var lyricsPreviewLines: [String] {
        let nonEmpty = LyricsWriteback.normalized(lyricsText)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return Array(nonEmpty.prefix(3))
    }

    private var lyricsSummaryTitle: String {
        LyricsWriteback.normalized(lyricsText).isEmpty
            ? String(localized: "tag_editor_lyrics_add")
            : String(localized: "tag_editor_lyrics_edit")
    }

    private var lyricsSummaryDetail: String {
        let content = LyricsWriteback.normalized(lyricsText)
        guard !content.isEmpty else {
            return String(localized: "tag_editor_lyrics_summary_empty")
        }
        let document = LyricsEditorDocument(parsing: content)
        if document.unstampedCount > 0, document.stampedCount > 0 {
            return String(
                format: String(localized: "tag_editor_lyrics_summary_partial"),
                document.stampedCount,
                document.lines.count
            )
        }
        return String(
            format: String(localized: "tag_editor_lyrics_summary_format"),
            document.lines.count,
            lyricsFormatLabel(LyricsFormat.detect(content))
        )
    }

    private var showsNewLyricsWritebackStatus: Bool {
        if case .content = lyricsSourceSnapshot { return false }
        return !lyricsLoading && originalLyricsText.isEmpty && initialLyricsLines?.isEmpty != false
            && stagedLyricVersions.isEmpty && !lyricsHaveSourceConflict
    }

    private var lyricsWritebackStatus: some View {
        Label(lyricsTarget.fullNotice, systemImage: lyricsStatusIcon)
            .foregroundStyle(lyricsStatusColor)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var lyricsStatusIcon: String {
        switch lyricsTarget.mode {
        case .checking: return "hourglass"
        case .sidecar: return "externaldrive.badge.checkmark"
        case .mediaServer: return "server.rack"
        case .localOnly: return "lock"
        case .unavailable: return "exclamationmark.triangle"
        case .temporarilyUnavailable: return "arrow.clockwise"
        }
    }

    private var lyricsStatusColor: Color {
        switch lyricsTarget.mode {
        case .checking, .sidecar, .mediaServer: return .secondary
        // 这次没连上，不代表源不可写 —— 用可重试的说法和不那么告警的颜色。
        case .localOnly, .temporarilyUnavailable: return .orange
        case .unavailable: return .red
        }
    }

    /// 能一键解决的办法:授权所在文件夹、改成嵌入音频文件。
    @ViewBuilder
    private var lyricsRemedyButtons: some View {
        if !lyricsLoading {
            remedyButtons(lyricsTarget.plan.remedies)
        }
    }

    /// 标签那一行:只收封面文件的格式又没有文件夹授权时,给授权按钮。歌词那边已经有的不重复给。
    @ViewBuilder
    private var tagRemedyButtons: some View {
        let remedies = currentTagPlan?.remedies.filter { !lyricsTarget.plan.remedies.contains($0) } ?? []
        remedyButtons(remedies)
    }

    @ViewBuilder
    private func remedyButtons(_ remedies: [SaveLocationPolicy.Remedy]) -> some View {
        if !remedies.isEmpty {
            HStack(spacing: 12) {
                ForEach(remedies, id: \.self) { remedy in
                    Button(remedy.title) { startRemedy(remedy, resavingLyrics: false) }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                        .buttonStyle(.plain)
                }
            }
            .disabled(isSaving)
        }
    }

    @ViewBuilder
    private var lyricsEditorControls: some View {
        let validation = currentLyricsValidation
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Label(lyricsFormatLabel(validation?.format), systemImage: lyricsFormatIcon(validation?.format))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(validation?.issues.isEmpty == false ? .red : .secondary)
                Spacer()
                if !LyricsWriteback.normalized(lyricsText).isEmpty {
                    Button(role: .destructive) {
                        lyricsText = ""
                    } label: {
                        Label(String(localized: "tag_editor_lyrics_clear"), systemImage: "trash")
                            .font(.caption)
                    }
                    #if os(macOS)
                    .buttonStyle(.plain)
                    #endif
                    .disabled(isSaving || isLoadingCover)
                }
            }

            if let validation, !validation.issues.isEmpty {
                let lineNumbers = validation.issues.map(\.lineNumber)
                Text(
                    String(
                        format: String(localized: "tag_editor_lyrics_invalid_lines_format"),
                        lineNumbers.map(String.init).joined(separator: ", ")
                    )
                )
                .font(.caption)
                .foregroundStyle(.red)
            }
        }
    }

    private var coverPickerUnavailable: Bool {
        inspectingPictures || isSaving || isLoadingCover || (coverSlots.count > 1 && tagMetadataPersistenceMode != .embedded)
    }

    @MainActor
    private func loadEmbeddedPictures(for target: Song) async {
        inspectingPictures = true
        defer { if !Task.isCancelled && song.id == target.id { inspectingPictures = false } }
        do {
            let pictures = try await sourceManager.editorEmbeddedPictures(for: target, in: library)
            let slots = await Task.detached(priority: .utility) {
                pictures.map { picture in
                    CoverSlot(picture: picture, thumbnail: ArtworkImageCompatibility.staticFirstFrameJPEG(
                        from: picture.data, maximumPixelSize: 256))
                }
            }.value
            guard !Task.isCancelled, song.id == target.id else { return }
            coverSlots = slots
            visibleCoverIndex = slots.firstIndex { $0.picture.role == 3 } ?? 0
        } catch {
            if !Task.isCancelled && song.id == target.id { coverSlots = []; visibleCoverIndex = 0 }
        }
    }

    private func stackedCovers(size: CGFloat) -> some View {
        let count = coverSlots.count
        return Button {
            visibleCoverIndex = (visibleCoverIndex + 1) % count
        } label: {
            ZStack {
                ForEach(Array((0..<min(count, 3)).reversed()), id: \.self) { depth in
                    let slot = coverSlots[(visibleCoverIndex + depth) % count]
                    Group {
                        if let preview = stagedPictures[slot.picture.id] ?? slot.thumbnail, let image = PlatformImage(data: preview) {
                            Image(platformImage: image).resizable().scaledToFill()
                        } else {
                            Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity).background(.regularMaterial)
                        }
                    }
                    .frame(width: size - 8, height: size - 8)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.12))
                    .overlay { RoundedRectangle(cornerRadius: size * 0.12).stroke(.primary.opacity(0.15), lineWidth: 0.5) }
                    .rotationEffect(.degrees(Double(depth) * 4))
                    .offset(x: CGFloat(depth) * 2.5, y: CGFloat(depth) * -2)
                }
            }
            .frame(width: size, height: size)
            .overlay(alignment: .topLeading) {
                Text(verbatim: "\(visibleCoverIndex + 1)/\(count)").font(.caption2.monospacedDigit())
                    .padding(.horizontal, 4).background(.regularMaterial, in: Capsule())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("tag_editor_picture_next"))
        .accessibilityValue(Text(verbatim: "\(visibleCoverIndex + 1)/\(count)"))
        .accessibilityIdentifier("tagEditor.cover.next")
        .disabled(isSaving || isLoadingCover)
        .overlay(alignment: .bottomLeading) {
            Menu {
                Button {
                    let slot = coverSlots[visibleCoverIndex].picture
                    displayPictureID = slot.id
                    savedDisplayPicture = stagedPictures[slot.id] ?? slot.data
                } label: {
                    Label(String(localized: "tag_editor_picture_use_for_display"), systemImage: "photo")
                }
                .accessibilityIdentifier("tagEditor.cover.useForDisplay")
            } label: {
                Image(systemName: "ellipsis.circle.fill").symbolRenderingMode(.palette)
                    .foregroundStyle(.primary, .regularMaterial).padding(3)
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .fixedSize()
            .accessibilityLabel(Text("tag_editor_picture_use_for_display"))
            .accessibilityIdentifier("tagEditor.cover.options")
            .disabled(isSaving || isLoadingCover)
        }
    }

    @ViewBuilder
    private func coverPreview(size: CGFloat, cornerRadius: CGFloat) -> some View {
        let reference = (library.song(id: song.id) ?? song).coverArtFileName
        if let data = pickedCoverData, let img = PlatformImage(data: data) {
            UploadedArtworkAnimation(previewData: data, presentationRole: .animatedHero) {
                Image(platformImage: img).resizable().aspectRatio(contentMode: .fill)
            }
        } else if reference?.isEmpty ?? true, coverSlots.count == 1,
                  let thumbnail = coverSlots.first?.thumbnail, let image = PlatformImage(data: thumbnail) {
            Image(platformImage: image).resizable().scaledToFill()
        } else {
            CachedArtworkView(
                coverRef: reference,
                songID: song.id,
                size: size,
                cornerRadius: cornerRadius,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                presentationRole: .animatedHero
            )
        }
    }

    private func loadPickedCover(_ item: PhotosPickerItem?) async {
        let target = coverImportTarget
        guard let item, let data = try? await item.loadTransferable(type: Data.self) else { return }
        await preparePickedCover(data, for: target)
    }

    @MainActor
    private func preparePickedCover(_ data: Data, for target: CoverImportTarget) async {
        guard target.songID == initialSong.id, !isSaving else { return }
        let requestID = UUID()
        coverImportID = requestID
        isLoadingCover = true
        defer { if coverImportID == requestID { isLoadingCover = false } }
        let processed = await Task.detached(priority: .userInitiated) {
            LibraryArtworkImageProcessor.processUpload(data)
        }.value
        guard !Task.isCancelled, coverImportID == requestID, target.songID == initialSong.id else { return }
        guard let processed else {
            writebackErrorMessage = String(localized: "artwork_invalid_image")
            return
        }
        if let slotID = target.slotID {
            guard coverSlots.contains(where: { $0.picture.id == slotID }) else { return }
            guard let embeddable = SidecarWriteService.embeddableCoverData(processed) else {
                writebackErrorMessage = String(localized: "artwork_invalid_image")
                return
            }
            stagedPictures[slotID] = embeddable
        } else { pickedCoverData = processed }
    }

    private var metadataEdits: [TagCleanupProposal] {
        Self.metadataEdits(for: initialSong, fileName: fileNameDisplay, fields: [
            (.title, title), (.artist, artist), (.album, album), (.genre, genre),
            (.year, yearText), (.trackNumber, trackText), (.discNumber, discText)
        ])
    }

    static func metadataEdits(for song: Song, fileName: String, fields: [(TagCleanupField, String)]) -> [TagCleanupProposal] {
        let original = BatchTagEditService.cleanupSong(song)
        return fields.compactMap { field, text in
            let old = original.value(of: field)
            let entered = trimmedOrNil(text)
            guard entered != trimmedOrNil(old ?? "") else { return nil }
            let value: String?
            switch field {
            case .title: value = entered ?? trimmedOrNil(fileName) ?? old
            case .year, .trackNumber, .discNumber: value = entered.flatMap(Int.init).map(String.init)
            default: value = entered
            }
            guard value != old else { return nil }
            return TagCleanupProposal(songID: song.id, field: field, oldValue: old, newValue: value, reason: .assistant)
        }
    }

    private var parsedBPM: Int? {
        guard let v = Self.trimmedOrNil(bpmText).flatMap(Int.init), v > 0 else { return nil }
        return v
    }

    private var extendedTagEdits: EmbeddedMetadataEdits.ExtendedTagEdits {
        var edits = EmbeddedMetadataEdits.ExtendedTagEdits()
        let newComment = Self.trimmedOrNil(comment), newMood = Self.trimmedOrNil(mood)
        let newLanguage = Self.trimmedOrNil(language), newComposer = Self.trimmedOrNil(composer), newBPM = parsedBPM
        if newComment != Self.trimmedOrNil(initialSong.comment ?? "") { edits.comment = .set(newComment) }
        if newMood != Self.trimmedOrNil(initialSong.mood ?? "") { edits.mood = .set(newMood) }
        if newLanguage != Self.trimmedOrNil(initialSong.language ?? "") { edits.language = .set(newLanguage) }
        if newComposer != Self.trimmedOrNil(initialSong.composer ?? "") { edits.composer = .set(newComposer) }
        if newBPM != initialSong.bpm { edits.bpm = .set(newBPM) }
        return edits
    }

    private var extendedChangeCount: Int {
        let e = extendedTagEdits
        return (e.comment == .keep ? 0 : 1) + (e.mood == .keep ? 0 : 1) + (e.language == .keep ? 0 : 1)
            + (e.composer == .keep ? 0 : 1) + (e.bpm == .keep ? 0 : 1)
    }

    private static func applyingExtended(_ edits: EmbeddedMetadataEdits.ExtendedTagEdits, to song: inout Song) {
        if case .set(let v) = edits.comment { song.comment = v }
        if case .set(let v) = edits.mood { song.mood = v }
        if case .set(let v) = edits.language { song.language = v }
        if case .set(let v) = edits.composer { song.composer = v }
        if case .set(let v) = edits.bpm { song.bpm = v }
    }

    private var hasChanges: Bool {
        !metadataEdits.isEmpty || extendedChangeCount > 0 || requestedRenameStem != nil || pickedCoverData != nil
            || !stagedPictures.isEmpty || displayPictureID != nil || hasLyricsChanges
    }

    private var hasLyricsChanges: Bool {
        !stagedLyricVersions.isEmpty || hasDefaultLyricsChanges
    }

    private var hasDefaultLyricsChanges: Bool {
        guard !lyricsLoading else { return false }
        let textChanged = LyricsWriteback.normalized(lyricsText)
            != LyricsWriteback.normalized(originalLyricsText)
        guard let pendingLyricsLines else { return textChanged }
        let baselineLines = initialLyricsLines
            ?? LyricsEditorDocument(parsing: originalLyricsText).lyricLines()
        let structureChanged = LyricsDocumentFingerprint(lines: baselineLines)
            != LyricsDocumentFingerprint(lines: pendingLyricsLines)
        return textChanged || structureChanged
    }

    private var currentTagPlan: SaveLocationPolicy.Plan? {
        guard let tagMetadataPersistenceMode else { return nil }
        let facts = SaveLocationPolicy.Facts(
            audioFile: saveLocationAccess.audioFile,
            folder: saveLocationAccess.folder
        )
        return SaveLocationPolicy.tagPlan(facts, capability: tagMetadataPersistenceMode.capability)
    }

    private var tagMetadataStatusText: String {
        guard let plan = currentTagPlan else {
            return String(localized: "tag_editor_metadata_writeback_checking")
        }
        let text = TagMetadataWritebackCoordinator.noticeText(for: plan)
        guard saveLocationAccess.hasICloudConflict else { return text }
        return text + "\n" + String(localized: "save_location_icloud_conflict")
    }

    private var currentLyricsValidation: LyricsEditableValidation? {
        let content = LyricsWriteback.normalized(lyricsText)
        return content.isEmpty ? nil : LyricsContentParser.validateEditableText(content)
    }

    private var canSubmitChanges: Bool {
        guard initialSong.id == song.id, hasChanges, !isLoadingCover, !isSaving else { return false }
        guard hasDefaultLyricsChanges else { return true }
        let content = LyricsWriteback.normalized(lyricsText)
        if content.isEmpty {
            return !LyricsWriteback.normalized(originalLyricsText).isEmpty
        }
        return currentLyricsValidation?.isValid == true
    }

    private func lyricsFormatLabel(_ format: LyricsFormat?) -> String {
        switch format {
        case .plain: return String(localized: "lyrics_format_plain_short")
        case .lineLevel: return "LRC"
        case .wordLevel: return "ELRC"
        case nil: return String(localized: "tag_editor_lyrics_format_empty")
        }
    }

    private func lyricsFormatIcon(_ format: LyricsFormat?) -> String {
        switch format {
        case .plain: return "text.alignleft"
        case .lineLevel: return "clock"
        case .wordLevel: return "waveform"
        case nil: return "text.badge.minus"
        }
    }

    @MainActor
    private func requestSave() {
        if hasDefaultLyricsChanges,
           LyricsWriteback.normalized(lyricsText).isEmpty,
           !LyricsWriteback.normalized(originalLyricsText).isEmpty {
            showLyricsDeleteConfirm = true
            return
        }
        startSave()
    }

    @MainActor
    private func startSave(
        allowLyricsRemoval: Bool = false,
        resolvedConflict: TagWriteConflict.Resolution? = nil,
        onSaved: ((Bool) -> Void)? = nil
    ) {
        guard canSubmitChanges || (resolvedConflict != nil && !isSaving && !isLoadingCover) else { return }
        let saveID = UUID()
        activeSaveID = saveID
        isSaving = true
        saveTask = Task { @MainActor in
            let succeeded = await save(allowLyricsRemoval: allowLyricsRemoval, resolvedConflict: resolvedConflict, saveID: saveID)
            guard activeSaveID == saveID else { return }
            activeSaveID = nil
            saveTask = nil
            isSaving = false
            onSaved?(succeeded)
        }
    }

    private static func appendNotice(_ current: inout String?, _ addition: String?) {
        let parts = [current, addition].compactMap { $0 }.filter { !$0.isEmpty }
        current = parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// - Parameter resolvedConflict: 文件在别处也改过、用户在冲突面板里选好之后要写的两行和封面。
    ///   批量编辑留下的冲突在打开时就问,这时表单里可以没有别的改动。
    @MainActor
    private func save(
        allowLyricsRemoval: Bool = false,
        resolvedConflict: TagWriteConflict.Resolution? = nil,
        saveID: UUID
    ) async -> Bool {
        var isSaveActive: Bool { activeSaveID == saveID && !Task.isCancelled }
        // 冲突判断按库里记的文件身份做：从正在播放或列表打开时拿到的那份可能是
        // 重扫前的旧行，拿它去写回会一直判成「编辑期间已发生变化」。
        var original = resolvedConflict?.original ?? library.storedSong(id: song.id) ?? song
        let renameStem = requestedRenameStem
        let lyricsChanged = hasDefaultLyricsChanges
        var updated = resolvedConflict?.updated ?? BatchTagEditService.song(original, applying: metadataEdits)
        if let renameStem {
            do {
                try await sourceManager.validateSongFileRename(original, stem: renameStem)
                guard isSaveActive else { return false }
            } catch {
                guard isSaveActive, !OperationCancellationPolicy.isCancellation(error) else { return false }
                writebackErrorMessage = error.localizedDescription
                return false
            }
        }

        // 冲突里选了文件里现在的封面:这张不写,资料库的封面换成文件里那张。
        let coverData: Data? = resolvedConflict != nil
            ? (resolvedConflict?.coverData == nil ? nil : pickedCoverData)
            : pickedCoverData
        let localDisplayPicture = displayPictureID.flatMap { stagedPictures[$0] ?? savedDisplayPicture }
        if !stagedPictures.isEmpty {
            do {
                let current = try await sourceManager.writeEmbeddedPictures(stagedPictures, for: original)
                guard isSaveActive else { return false }
                var refreshed = current
                if let main = (coverSlots.first(where: { $0.picture.role == 3 }) ?? coverSlots.first)?.picture,
                   let replacement = stagedPictures[main.id],
                   current.coverArtFileName == nil || StoredArtworkOrigin.resolve(current.coverArtFileName) == .embedded {
                    refreshed.coverArtFileName = await MetadataAssetStore.shared.storeAttributedCover(replacement, songID: current.id, origin: .embedded)
                    CachedArtworkView.invalidateCache(for: current.id)
                }
                library.replaceSong(refreshed)
                original = refreshed
                updated.filePath = refreshed.filePath
                updated.fileSize = refreshed.fileSize
                updated.lastModified = refreshed.lastModified
                updated.revision = refreshed.revision
                updated.coverArtFileName = refreshed.coverArtFileName
                stagedPictures = [:]
                savedDisplayPicture = localDisplayPicture
                await loadEmbeddedPictures(for: refreshed)
                guard isSaveActive else { return false }
            } catch {
                guard isSaveActive, !OperationCancellationPolicy.isCancellation(error) else { return false }
                writebackErrorMessage = error.localizedDescription
                return false
            }
        }

        let extEdits = extendedTagEdits
        Self.applyingExtended(extEdits, to: &updated)
        let standardTagOrCoverChanged = coverData != nil || SongUserMetadataPolicy.editableFieldsChanged(from: original, to: updated)
        // Do not update that reference before remote verification: otherwise a
        // failed WebDAV replacement would still make the app show the new cover.
        let tagOrCoverChanged = standardTagOrCoverChanged || extEdits.hasChanges
        // 只有真的写了用户的值才打「用户编辑」标记;冲突里全选文件里的值,资料库只是跟上文件。
        if tagOrCoverChanged { updated.userMetadataEditedAt = Date() }

        var sourceMutationOccurred = false
        var metadataSavedLocally = false
        var metadataWritebackNotice: String?
        if standardTagOrCoverChanged {
            // 写不进源的修改(只读源、拒绝写入、连不上、写到一半失败)照样存在 Primuse,
            // 和批量编辑同一套判断;没写成的说明原因,记进补写清单,音乐源能连上时自动再写。
            let written: BatchTagEditService.Written
            var explainsKeptLocal = false
            do {
                // 扩展标签跟着这一次写入走（任务本地值），不放进进程共享的状态：
                // 批量编辑或刮削写回同时进行时，不会把这首歌的扩展标签写进别的文件。
                let report = try await EmbeddedExtendedTagScope.run(extEdits) {
                    try await sourceManager.writeTagMetadata(
                        original: original, updated: updated, coverData: coverData
                    )
                }
                guard isSaveActive else { return false }
                if let conflict = report.conflict {
                    // 同一项两边都改了:不写、不关页面,草稿留着,让用户选保留哪边。
                    tagConflict = conflict
                    return false
                }
                if report.conflictRereadFailed {
                    // 文件被别处改过、重读也没成:如实说明,草稿留着,稍后再保存。
                    writebackErrorMessage = report.issueMessage
                    return false
                }
                written = BatchTagEditService.written(from: report)
                sourceMutationOccurred = report.remoteMutationOccurred
                // 拒绝写入、只读源的说明里已经写了「只保存在 Primuse」。
                explainsKeptLocal = written.missedWrite && report.localSaveNotice == nil
            } catch {
                guard isSaveActive, !OperationCancellationPolicy.isCancellation(error) else { return false }
                written = BatchTagEditService.written(after: error, song: updated, coverChanged: coverData != nil)
                explainsKeptLocal = true
            }
            updated = written.song
            Self.applyingExtended(extEdits, to: &updated)
            metadataSavedLocally = written.isLocalOnly
            metadataWritebackNotice = written.notice
            // 补写只写文字标签,只换了封面的不进补写清单。
            let rewritesLater = written.missedWrite && SongUserMetadataPolicy.editableFieldsChanged(from: original, to: updated)
            if explainsKeptLocal {
                Self.appendNotice(&metadataWritebackNotice, String(localized: rewritesLater
                    ? "tag_editor_metadata_writeback_kept_local_retry"
                    : "tag_editor_metadata_writeback_kept_local"))
            }
            if rewritesLater {
                // Written again on its own once the source takes writes,
                // like a batch edit the source did not take.
                PendingTagWritebackStore.shared.record(BatchTagEditService.LocalOnlyWrite(
                    songID: updated.id, title: updated.title, artist: updated.artistName,
                    sourceID: updated.sourceID, filePath: updated.filePath, reason: written.notice,
                    canRetry: true, refused: written.wasRefused, missedWrite: true, original: original
                ))
            }
        } else if extEdits.hasChanges {
            let mode = await sourceManager.tagMetadataPersistenceMode(for: original)
            guard isSaveActive else { return false }
            if mode == .embedded, await sourceManager.supportsEmbeddedTagWrite(for: original) {
                let commentEdit: EmbeddedLyricsEdit
                switch extEdits.comment {
                case .keep: commentEdit = .keep
                case .set(let s): commentEdit = s.map { .set($0) } ?? .remove
                }
                do {
                    let rewritten = try await EmbeddedExtendedTagScope.run(extEdits) {
                        try await sourceManager.writeEmbeddedComment(commentEdit, for: original)
                    }
                    guard isSaveActive else { return false }
                    updated.filePath = rewritten.filePath; updated.fileSize = rewritten.fileSize
                    updated.lastModified = rewritten.lastModified; updated.revision = rewritten.revision
                    sourceMutationOccurred = true
                } catch {
                    guard isSaveActive, !OperationCancellationPolicy.isCancellation(error) else { return false }
                    let fallback = BatchTagEditService.written(after: error, song: updated, coverChanged: false)
                    metadataSavedLocally = fallback.isLocalOnly
                    metadataWritebackNotice = fallback.notice
                    if fallback.missedWrite {
                        Self.appendNotice(&metadataWritebackNotice, String(localized: "tag_editor_metadata_writeback_kept_local"))
                    }
                }
            } else if mode == .localOnly {
                metadataSavedLocally = true
                Self.appendNotice(&metadataWritebackNotice, String(localized: "save_location_tags_read_only_source"))
            } else {
                metadataSavedLocally = true
            }
        }

        if coverData == nil, let fileCover = resolvedConflict?.adoptedFileCover,
           let fileName = await MetadataAssetStore.shared.storeAttributedCover(fileCover, songID: song.id, origin: .embedded) {
            updated.coverArtFileName = fileName
            CachedArtworkView.invalidateCache(for: song.id)
        }
        if let coverData = localDisplayPicture ?? coverData {
            guard let newFileName = await MetadataAssetStore.shared.storeAttributedCover(coverData, songID: song.id, origin: .selected) else {
                // Embedded writeback may already have succeeded. Keep the
                // durable library fields aligned with the verified media file,
                // but never leave the previous local cover reference visible.
                if sourceMutationOccurred {
                    updated.coverArtFileName = nil
                    library.replaceSong(updated)
                    invalidateSelectedCoverIfNeeded()
                }
                writebackErrorMessage = String(localized: "tag_editor_cover_cache_failed")
                return false
            }
            updated.coverArtFileName = newFileName
            library.replaceSong(updated, choosingCover: newFileName)
            // 换的图在其它设备上也换(iCloud 同步手改的标签)。
            SongTagEditStore.shared.recordUserChosenCovers(songIDs: [song.id])
            if localDisplayPicture != nil {
                displayPictureID = nil
                savedDisplayPicture = nil
                CachedArtworkView.invalidateCache(for: song.id)
            }
        }

        // 冲突里选了「文件里的值」的那几项没写文件,资料库这一行也要跟着文件。
        var needsLibraryReplace = tagOrCoverChanged || resolvedConflict != nil
        if lyricsChanged {
            // Lyrics persistence merges into the latest library row. Publish
            // accepted tags first so that merge retains this editor's changes,
            // including a local-only edit after the source refused write access.
            if sourceMutationOccurred || metadataSavedLocally { library.replaceSong(updated) }
            guard isSaveActive else { return false }
            let target: LyricsWriteback.Target
            switch lyricsTarget.mode {
            case .checking, .temporarilyUnavailable:
                target = await resolveLyricsWritebackMode(for: updated)
            default:
                target = lyricsTarget
            }
            guard isSaveActive else { return false }
            let outcome = await LyricsWriteback.save(
                text: lyricsText, for: updated, mode: target.mode, allowRemoval: allowLyricsRemoval,
                structuredLines: pendingLyricsLines ?? initialLyricsLines,
                sourceSnapshot: lyricsSourceSnapshot, cacheSnapshot: lyricsCacheSnapshot,
                sourceManager: sourceManager, library: library
            )
            guard isSaveActive else { return false }
            guard outcome.succeeded else {
                // The media object may already have been atomically replaced.
                // Keep the library aligned with that verified source state even
                // if the independent lyrics sidecar operation failed afterward.
                if sourceMutationOccurred {
                    if let latest = library.storedSong(id: updated.id) {
                        updated.filePath = latest.filePath
                        updated.fileSize = latest.fileSize
                        updated.lastModified = latest.lastModified
                        updated.revision = latest.revision
                    }
                    library.replaceSong(updated)
                    invalidateSelectedCoverIfNeeded()
                }
                lyricsErrorMessage = outcome.errorMessage
                return false
            }
            updated = outcome.updatedSong
            lyricsCacheSnapshot = outcome.cacheSnapshot
            if let lyricsNotice = outcome.notice {
                // 清空后的如实说明(文件里的歌词还在、只在 Primuse 里隐藏了等)，不套「只存在本机」那句。
                Self.appendNotice(&metadataWritebackNotice, lyricsNotice)
            } else if outcome.persistence == .localOnly {
                Self.appendNotice(&metadataWritebackNotice, LyricsWriteback.keptLocallyMessage(requested: target))
                postSaveRemedies = target.plan.remedies
            } else if target.plan.reason != .none {
                // 落点和设置不一样(单独添加的文件只嵌入了、格式不能嵌入只写了歌词文件):说一声。
                Self.appendNotice(&metadataWritebackNotice, target.fullNotice)
                postSaveRemedies = target.plan.remedies
            }
            if let embeddedCopyError = outcome.embeddedCopyError {
                Self.appendNotice(&metadataWritebackNotice, String(format: String(localized: "lyrics_embed_copy_failed_format"), embeddedCopyError))
            }
            // LyricsWriteback 已经把标签与歌词一起写回 MusicLibrary；只有后面
            // 封面又发生变化时，才需要再 replace 一次。
            needsLibraryReplace = false
        }

        if needsLibraryReplace { library.replaceSong(updated) }
        if !stagedLyricVersions.isEmpty {
            do {
                for id in stagedLyricVersions.keys.sorted() {
                    guard isSaveActive else { return false }
                    guard let draft = stagedLyricVersions[id] else { continue }
                    try await draft.save(for: library.storedSong(id: updated.id) ?? updated, sourceManager: sourceManager, library: library)
                    stagedLyricVersions.removeValue(forKey: id)
                }
                updated = library.storedSong(id: updated.id) ?? updated
            } catch {
                guard isSaveActive, !OperationCancellationPolicy.isCancellation(error) else { return false }
                lyricsErrorMessage = error.localizedDescription
                return false
            }
        }
        if let renameStem {
            do {
                guard isSaveActive else { return false }
                let result = try await sourceManager.renameSongFile(updated, stem: renameStem)
                guard isSaveActive else { return false }
                updated = result.song
                library.replaceSong(updated)
                Self.appendNotice(&metadataWritebackNotice, result.notice)
            } catch SongFileRenameError.partial(let result, let message) {
                library.replaceSong(result.song)
                fileNameStem = ((result.song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
                savedSongPendingNotice = result.song
                writebackNoticeMessage = message
                return false
            } catch {
                guard isSaveActive, !OperationCancellationPolicy.isCancellation(error) else { return false }
                writebackErrorMessage = error.localizedDescription
                return false
            }
        }
        guard isSaveActive else { return false }
        invalidateSelectedCoverIfNeeded()
        if let metadataWritebackNotice {
            savedSongPendingNotice = updated
            writebackNoticeMessage = metadataWritebackNotice
            return false
        }
        onSave?(updated)
        dismiss()
        return true
    }

    private func invalidateSelectedCoverIfNeeded() {
        guard pickedCoverData != nil else { return }
        if let oldRef = song.coverArtFileName {
            CachedArtworkView.invalidateCache(for: oldRef)
        }
        CachedArtworkView.invalidateCache(for: song.id)
    }

    @MainActor
    private func loadLyricsEditor() async {
        let requestedSong = song
        let requestedSongID = requestedSong.id
        lyricsLoading = true
        lyricsTarget = .checking
        // 读歌词和探测写回目标互不依赖，各自还都要列一次歌曲所在目录；
        // 排成一条线走等于让用户多等一整轮网络往返。
        let probe = Task { @MainActor in
            await LyricsWriteback.resolveTarget(
                for: requestedSong,
                sourceManager: sourceManager,
                sourcesStore: sourcesStore
            )
        }
        let payload = await LyricsWriteback.loadEditablePayload(
            for: requestedSong,
            sourceManager: sourceManager
        )
        guard !Task.isCancelled, song.id == requestedSongID else {
            probe.cancel()
            return
        }
        let target = await probe.value.protectingSourceConflict(payload.hasSourceConflict)
        let embeddingMode = await sourceManager.lyricsEmbeddingMode(for: requestedSong)
        guard !Task.isCancelled, song.id == requestedSongID else { return }
        lyricsEmbeddingMode = embeddingMode
        lyricsHaveSourceConflict = payload.hasSourceConflict
        lyricsSourceSnapshot = payload.sourceSnapshot
        lyricsCacheSnapshot = payload.cacheSnapshot
        lyricsTarget = target
        lyricsText = payload.text
        originalLyricsText = payload.text
        initialLyricsLines = payload.structuredLines
        pendingLyricsLines = nil
        lyricsLoading = false
    }

    @MainActor
    private func resolveLyricsWritebackMode(for song: Song) async -> LyricsWriteback.Target {
        let target = await LyricsWriteback.resolveTarget(
            for: song,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore
        ).protectingSourceConflict(lyricsHaveSourceConflict)
        lyricsEmbeddingMode = await sourceManager.lyricsEmbeddingMode(for: song)
        lyricsTarget = target
        return target
    }

    private var lyricsWritebackMode: LyricsWriteback.Mode { lyricsTarget.mode }

    // MARK: - 保存位置:解决办法

    /// `resavingLyrics`:保存已经做完、歌词只存在了 Primuse,办完再把歌词写一次,然后关页面。
    private func startRemedy(_ remedy: SaveLocationPolicy.Remedy, resavingLyrics: Bool) {
        resavesLyricsAfterRemedy = resavingLyrics
        Task { @MainActor in
            // 从保存结果的提示框里点的:等提示框退场再弹,不然系统可能不弹。弹不出来时取消按钮照样能收尾。
            if resavingLyrics { try? await Task.sleep(for: .milliseconds(450)) }
            switch remedy {
            case .grantFolderAccess:
                showFolderAccessPicker = true
            case .embedThisSong, .embedAllSongs:
                pendingEmbedRemedy = remedy
            }
        }
    }

    private func forgetRememberedConflict() {
        guard conflictIsRemembered else { return }
        conflictIsRemembered = false
        PendingTagConflictStore.shared.clear(songID: song.id)
    }

    /// 取消:正在写回远端时先中断上传并退出保存态;保存已完成只差补救的把结果交给调用方。
    private func cancelEditing() {
        if isSaving {
            cancelActiveSave()
        } else if savedSongPendingNotice != nil {
            resavesLyricsAfterRemedy = false
            finishAfterNotice()
        } else {
            dismiss()
        }
    }

    private func cancelActiveSave() {
        activeSaveID = nil
        saveTask?.cancel()
        saveTask = nil
        isSaving = false
    }

    /// 报错框关掉时:保存已经做完、是补救那一步出的错,照样收尾。
    private func finishIfSaveCompleted() {
        guard finishesAfterAlert else { return }
        finishesAfterAlert = false
        finishAfterNotice()
    }

    private func cancelRemedy() {
        guard resavesLyricsAfterRemedy else { return }
        resavesLyricsAfterRemedy = false
        finishAfterNotice()
    }

    private func handleFolderAccessPick(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let folderURL):
            Task { @MainActor in
                do {
                    try await sourceManager.grantFolderAccess(for: song, folderURL: folderURL)
                } catch {
                    finishesAfterAlert = resavesLyricsAfterRemedy
                    resavesLyricsAfterRemedy = false
                    writebackErrorMessage = error.localizedDescription
                    return
                }
                await remedyDidApply(grantedFolder: true)
            }
        case .failure(let error):
            guard !OperationCancellationPolicy.isCancellation(error) else {
                cancelRemedy()
                return
            }
            finishesAfterAlert = resavesLyricsAfterRemedy
            resavesLyricsAfterRemedy = false
            writebackErrorMessage = error.localizedDescription
        }
    }

    private func applyEmbedRemedy(_ remedy: SaveLocationPolicy.Remedy) {
        remedy.applyEmbedding(for: song.id)
        Task { @MainActor in await remedyDidApply(grantedFolder: false) }
    }

    /// 授权或改了保存方式之后重新探测;保存后点的,就把歌词再写一次。
    private func remedyDidApply(grantedFolder: Bool) async {
        let current = library.storedSong(id: song.id) ?? song
        if grantedFolder {
            // 授权之后旁边原有的歌词文件也看得见了:重拍来源快照,继续保存才不会被当成来源被别处改过。
            lyricsSourceSnapshot = await LyricsWriteback.currentSourceSnapshot(for: current, sourceManager: sourceManager)
        }
        let target = await resolveLyricsWritebackMode(for: current)
        saveLocationAccess = await sourceManager.saveLocationAccess(for: current)
        guard resavesLyricsAfterRemedy else { return }
        resavesLyricsAfterRemedy = false
        await resaveLyrics(to: target, for: current)
    }

    /// 歌词已经存在 Primuse,换到能写文件的目标再存一次。标签和封面那次已经存好,不重复写。
    private func resaveLyrics(to target: LyricsWriteback.Target, for current: Song) async {
        guard !target.plan.keepsOnlyInPrimuse, target.plan.destination != .undetermined else {
            writebackNoticeMessage = LyricsWriteback.keptLocallyMessage(requested: target)
            postSaveRemedies = []
            return
        }
        let saveID = UUID()
        activeSaveID = saveID
        isSaving = true
        let task = Task { @MainActor in
            let outcome = await LyricsWriteback.save(
                text: lyricsText, for: current, mode: target.mode, allowRemoval: false,
                structuredLines: pendingLyricsLines ?? initialLyricsLines,
                sourceSnapshot: lyricsSourceSnapshot, cacheSnapshot: lyricsCacheSnapshot,
                sourceManager: sourceManager, library: library
            )
            guard activeSaveID == saveID, !Task.isCancelled else { return }
            activeSaveID = nil
            saveTask = nil
            isSaving = false
            postSaveRemedies = []
            guard outcome.succeeded else {
                finishesAfterAlert = true
                lyricsErrorMessage = outcome.errorMessage
                return
            }
            lyricsCacheSnapshot = outcome.cacheSnapshot
            savedSongPendingNotice = outcome.updatedSong
            if let embeddedCopyError = outcome.embeddedCopyError {
                writebackNoticeMessage = String(format: String(localized: "lyrics_embed_copy_failed_format"), embeddedCopyError)
                return
            }
            finishAfterNotice()
        }
        saveTask = task
        await task.value
    }

    /// 关掉保存后的提示:把存好的那一行交给调用方,关页面。
    private func finishAfterNotice() {
        postSaveRemedies = []
        guard let savedSongPendingNotice else { return }
        self.savedSongPendingNotice = nil
        onSave?(savedSongPendingNotice)
        dismiss()
    }

    private func resetFromOriginal() {
        initialSong = song; title = song.title; fileNameStem = (fileNameDisplay as NSString).deletingPathExtension
        artist = song.artistName ?? ""; album = song.albumTitle ?? ""; genre = song.genre ?? ""
        yearText = song.year.map(String.init) ?? ""; trackText = song.trackNumber.map(String.init) ?? ""
        discText = song.discNumber.map(String.init) ?? ""; composer = song.composer ?? ""
        bpmText = song.bpm.map(String.init) ?? ""; mood = song.mood ?? ""
        language = song.language ?? ""; comment = song.comment ?? ""
        lyricsText = originalLyricsText; pendingLyricsLines = initialLyricsLines; stagedLyricVersions = [:]
        stagedPictures = [:]; displayPictureID = nil; savedDisplayPicture = nil
        pickedCoverData = nil; coverPickerItem = nil
    }

    @MainActor
    private func resetEditorState(for song: Song) {
        cancelActiveSave()
        initialSong = song; coverSlots = []; visibleCoverIndex = 0; coverImportID = UUID(); isLoadingCover = false
        title = song.title; fileNameStem = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
        canRenameFile = false; artist = song.artistName ?? ""; album = song.albumTitle ?? ""; genre = song.genre ?? ""
        yearText = song.year.map(String.init) ?? ""; trackText = song.trackNumber.map(String.init) ?? ""
        discText = song.discNumber.map(String.init) ?? ""; composer = song.composer ?? ""
        bpmText = song.bpm.map(String.init) ?? ""; mood = song.mood ?? ""
        language = song.language ?? ""; comment = song.comment ?? ""
        lyricsText = ""; originalLyricsText = ""; stagedLyricVersions = [:]
        initialLyricsLines = nil; pendingLyricsLines = nil; lyricsHaveSourceConflict = false
        lyricsSourceSnapshot = .unknown; lyricsCacheSnapshot = nil; lyricsLoading = true; lyricsTarget = .checking
        tagMetadataPersistenceMode = nil; saveLocationAccess = .unknown; postSaveRemedies = []
        resavesLyricsAfterRemedy = false; pendingEmbedRemedy = nil; tagConflict = nil; conflictIsRemembered = false
        lyricsErrorMessage = nil; writebackErrorMessage = nil; writebackNoticeMessage = nil; savedSongPendingNotice = nil
        showLyricsDeleteConfirm = false; showLyricsEditor = false; showResetConfirm = false; showEncodingFixes = false
        stagedPictures = [:]; displayPictureID = nil; savedDisplayPicture = nil
        pickedCoverData = nil; coverPickerItem = nil; didApplySplit = false
        cachedSiblingNames.removeAll(keepingCapacity: true)
        cachedArtistChips.removeAll(keepingCapacity: true)
        cachedGenreChips.removeAll(keepingCapacity: true)
    }

    private static func trimmedOrNil(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    // MARK: - 文字编码修正

    /// 表单里受编码影响的文本字段, 顺序与 `applyEncodingFix` 一一对应。
    /// 曲号/碟号/年份是数字, 不会有乱码问题。
    private var encodingFixableFields: [String] {
        [title, artist, album, genre, composer, mood, language, comment]
    }

    /// 整批重解的候选方案。自动修复必须保守, 猜错会把好数据改坏; 这里让用户
    /// 看着预览选, 所以列得比自动模式宽。
    private var encodingFixes: [TextEncodingRepair.EncodingFix] {
        TextEncodingRepair.availableFixes(for: encodingFixableFields)
    }

    /// 只在文本看着像乱码时才把入口显亮 —— 启发式会漏, 所以入口始终可点。
    private var encodingLooksSuspicious: Bool {
        encodingFixableFields.contains { field in
            !field.isEmpty && (TextEncodingRepair.looksCorrupted(field) || TextEncodingRepair.hasUnrecoverableReplacement(in: field))
        }
    }

    private func applyEncodingFix(_ fix: TextEncodingRepair.EncodingFix) {
        guard fix.fields.count == 8 else { return }
        title = fix.fields[0]; artist = fix.fields[1]; album = fix.fields[2]; genre = fix.fields[3]
        composer = fix.fields[4]; mood = fix.fields[5]; language = fix.fields[6]; comment = fix.fields[7]
    }

    private func presentCoverPicker() {
        #if os(iOS)
        let target = coverImportTarget
        TagEditorCoverPickerSession.present { data in
            Task { await preparePickedCover(data, for: target) }
        }
        #endif
    }

}

/// 解决「只能存在 Primuse」的两件事:授权歌曲所在文件夹的选择器、改成嵌入音频文件的确认。
/// 标签编辑器和歌词编辑器共用。
struct SaveLocationRemedyPrompts: ViewModifier {
    @Binding var showsFolderPicker: Bool
    @Binding var pendingEmbedRemedy: SaveLocationPolicy.Remedy?
    let onFolderPicked: (Result<URL, any Error>) -> Void
    let onEmbedConfirmed: (SaveLocationPolicy.Remedy) -> Void
    let onCancelled: () -> Void

    func body(content: Content) -> some View {
        content
            .fileImporter(
                isPresented: $showsFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false,
                onCompletion: { result in
                    switch result {
                    case .success(let urls):
                        guard let url = urls.first else { onCancelled(); return }
                        onFolderPicked(.success(url))
                    case .failure(let error):
                        onFolderPicked(.failure(error))
                    }
                },
                onCancellation: { onCancelled() }
            )
            .confirmationDialog(
                String(localized: "lyrics_embed_confirm_title"),
                isPresented: Binding(
                    get: { pendingEmbedRemedy != nil },
                    set: { if !$0 { pendingEmbedRemedy = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingEmbedRemedy
            ) { remedy in
                Button(remedy.title) { onEmbedConfirmed(remedy) }
                Button(String(localized: "cancel"), role: .cancel) { onCancelled() }
            } message: { remedy in
                // 这首改成「只嵌入音频文件」;全部改成「歌词文件并嵌入音频」:说的代价要和改成的那一档一致。
                Text(remedy == .embedAllSongs
                     ? LyricsEmbeddingMode.alongside.confirmationMessage
                     : LyricsEmbeddingMode.embedOnly.confirmationMessage)
            }
    }
}

/// 标签编辑器里和保存位置有关的几个弹出:授权所在文件夹的选择器、改成嵌入的确认、标签冲突的选择。
/// 合成一个修饰器挂上去,不把编辑器本身的视图类型一层层加深。
private struct TagEditorSaveLocationPrompts: ViewModifier {
    @Binding var showsFolderPicker: Bool
    @Binding var pendingEmbedRemedy: SaveLocationPolicy.Remedy?
    @Binding var conflict: TagWriteConflict?
    let onFolderPicked: (Result<URL, any Error>) -> Void
    let onEmbedConfirmed: (SaveLocationPolicy.Remedy) -> Void
    let onEmbedCancelled: () -> Void
    let onConflictResolved: (TagWriteConflict.Resolution) -> Void
    let onConflictCancelled: () -> Void

    func body(content: Content) -> some View {
        content
            .modifier(SaveLocationRemedyPrompts(
                showsFolderPicker: $showsFolderPicker, pendingEmbedRemedy: $pendingEmbedRemedy,
                onFolderPicked: onFolderPicked, onEmbedConfirmed: onEmbedConfirmed, onCancelled: onEmbedCancelled
            ))
            .sheet(isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })) {
                if let current = conflict {
                    TagWriteConflictSheet(
                        conflict: current,
                        onCancel: { conflict = nil; onConflictCancelled() },
                        onSave: { resolution in conflict = nil; onConflictResolved(resolution) }
                    )
                }
            }
    }
}

/// 文件在编辑期间被别处改过、同一项两边都改了:把「文件里现在的值」和「你的修改」摆出来,
/// 逐项选保留哪边。默认保留你的修改;别的修改不受影响。
private struct TagWriteConflictSheet: View {
    let conflict: TagWriteConflict
    let onCancel: () -> Void
    let onSave: (TagWriteConflict.Resolution) -> Void

    @State private var keepsFile: Set<TagMetadataWritebackField> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "save_location_conflict_title")).font(.headline)
            Text(String(localized: "save_location_conflict_message"))
                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(conflict.fields, id: \.self) { row($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 16) {
                Button(String(localized: "save_location_conflict_keep_file")) { keepsFile = Set(conflict.fields) }
                Button(String(localized: "save_location_conflict_keep_mine")) { keepsFile = [] }
            }
            .font(.caption.weight(.semibold)).buttonStyle(.plain).foregroundStyle(.tint)
            HStack(spacing: 12) {
                Spacer()
                Button(String(localized: "cancel"), role: .cancel) { onCancel() }
                Button(String(localized: "save")) { onSave(conflict.resolved(keepingFileValueFor: keepsFile)) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 460).frame(minHeight: 320)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func row(_ field: TagMetadataWritebackField) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(field.localizedName).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            option(field, keepsFileValue: true)
            option(field, keepsFileValue: false)
        }
    }

    private func option(_ field: TagMetadataWritebackField, keepsFileValue: Bool) -> some View {
        let selected = keepsFile.contains(field) == keepsFileValue
        let label = String(localized: keepsFileValue ? "save_location_conflict_file_value" : "save_location_conflict_your_value")
        let value = keepsFileValue ? conflict.fileValue(field) : conflict.editedValue(field)
        let shown = TagWriteConflictPolicy.normalized(value) ?? String(localized: "save_location_conflict_empty_value")
        let cover: PlatformImage? = field == .cover
            ? (keepsFileValue ? conflict.fileTags.coverData : conflict.editedCover).flatMap { PlatformImage(data: $0) }
            : nil
        let mark: AnyShapeStyle = selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)
        return Button {
            if keepsFileValue { keepsFile.insert(field) } else { keepsFile.remove(field) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").foregroundStyle(mark)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                    if let cover {
                        Image(platformImage: cover).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Text(field == .cover ? String(localized: "save_location_conflict_empty_value") : shown).lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

#if os(iOS)
@MainActor
private final class TagEditorCoverPickerSession: NSObject, PHPickerViewControllerDelegate, @unchecked Sendable {
    private static var activeSessions: [ObjectIdentifier: TagEditorCoverPickerSession] = [:]
    private let onPick: @MainActor (Data) -> Void
    private init(onPick: @escaping @MainActor (Data) -> Void) { self.onPick = onPick }

    static func present(onPick: @escaping @MainActor (Data) -> Void) {
        guard let presenter = activePresenter() else { return }
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images; configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        let session = TagEditorCoverPickerSession(onPick: onPick)
        picker.delegate = session; picker.modalPresentationStyle = .fullScreen
        activeSessions[ObjectIdentifier(picker)] = session
        presenter.present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else { finish(picker: picker, data: nil); return }
        let type = provider.hasItemConformingToTypeIdentifier(UTType.gif.identifier)
            ? UTType.gif.identifier : UTType.image.identifier
        provider.loadDataRepresentation(forTypeIdentifier: type) { [weak self, weak picker] data, _ in
            Task { @MainActor [weak self, weak picker] in
                guard let self, let picker else { return }
                finish(picker: picker, data: data)
            }
        }
    }

    private func finish(picker: PHPickerViewController, data: Data?) {
        if let data { onPick(data) }
        picker.dismiss(animated: true) { Self.activeSessions[ObjectIdentifier(picker)] = nil }
    }

    private static func activePresenter() -> UIViewController? {
        let keyWindow = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        guard let root = keyWindow?.rootViewController else { return nil }
        return topmostViewController(from: root)
    }

    private static func topmostViewController(from controller: UIViewController) -> UIViewController {
        if let presented = controller.presentedViewController { return topmostViewController(from: presented) }
        if let navigation = controller as? UINavigationController, let visible = navigation.visibleViewController {
            return topmostViewController(from: visible)
        }
        if let tab = controller as? UITabBarController, let selected = tab.selectedViewController {
            return topmostViewController(from: selected)
        }
        return controller
    }
}
#endif
