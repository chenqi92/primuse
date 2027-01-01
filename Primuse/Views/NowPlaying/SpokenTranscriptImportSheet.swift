import PrimuseKit
import SwiftUI
import UniformTypeIdentifiers

/// 「导入文字稿」给哪本书(#461),章节按阅读顺序。
struct SpokenTranscriptImportRequest: Identifiable {
    let id = UUID()
    let title: String
    let songs: [Song] // crash-pattern: allow library-array-property bounded chapters of the single audiobook for transcript import

    /// 一本书的章节按书里的顺序排(书架给的歌曲不一定是这个顺序)。
    static func readingOrder(_ songs: [Song], of book: SpokenWordBook) -> [Song] {
        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = book.items.compactMap { byID[$0.id] }
        return ordered.count == songs.count ? ordered : songs
    }

    /// 正在听的这本书(本机下载或 RSS 订阅的播客单集也算一本)。
    @MainActor
    static func currentBook(player: AudioPlayerService, library: MusicLibrary) -> SpokenTranscriptImportRequest? {
        guard let song = player.currentSong else { return nil }
        let book = player.currentSpokenWordBook
        let resolved = (book?.items.map(\.id) ?? [song.id]).compactMap { id in
            library.song(id: id) ?? (id == song.id ? song : nil)
        }
        let songs = resolved.isEmpty ? [song] : resolved
        return SpokenTranscriptImportRequest(title: book?.title ?? song.albumTitle ?? song.title, songs: songs)
    }
}

/// 一次给一本书的各章导入一批文字稿文件(#461)。选好文件后按文件名对到章节
/// (`SpokenTranscriptImportMatcher`),先列出哪份对到哪一章、哪些对不上,确认后再写。
/// 导入的文字稿保留原来的句段与逐词时间,算作用户提供的:服务器稿、生成稿都不会自动换掉它。
struct SpokenTranscriptImportSheet: View {
    let request: SpokenTranscriptImportRequest

    @Environment(\.dismiss) private var dismiss
    @State private var phase: SpokenTranscriptImportPhase = .choosing
    @State private var showsImporter = false

    var body: some View {
        NavigationStack {
            Form {
                SpokenTranscriptImportContent(
                    title: request.title,
                    phase: phase,
                    onChoose: { showsImporter = true }
                )
            }
            #if os(macOS)
            .macFormSheet(title: Text("transcript_import_title"), systemImage: "square.and.arrow.down.on.square") {
                if !phase.hidesCancelButton {
                    Button("cancel") { dismiss() }
                        .buttonStyle(.macSheet)
                        .keyboardShortcut(.cancelAction)
                }
                confirmButton
                    .buttonStyle(.macSheetPrimary)
            }
            #else
            .navigationTitle(Text("transcript_import_title"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if !phase.hidesCancelButton {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("cancel") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    confirmButton
                }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
        .fileImporter(
            isPresented: $showsImporter,
            allowedContentTypes: Self.contentTypes,
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            Task { await prepare(urls) }
        }
    }

    /// 列出对上的几份之后才能导入;导入完换成「完成」。
    @ViewBuilder
    private var confirmButton: some View {
        switch phase {
        case .review(let plan):
            Button(String(format: String(localized: "transcript_import_confirm %lld"), Int64(plan.rows.count))) {
                Task { await commit(plan) }
            }
            .disabled(plan.rows.isEmpty)
        case .done(let outcome) where !outcome.failed.isEmpty:
            Button("retry") { Task { await retry(outcome) } }
        case .done:
            Button("done") { dismiss() }
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
        case .choosing, .reading, .importing:
            EmptyView()
        }
    }

    /// 能选的文件:各种能读的歌词 / 字幕格式、纯文本与二进制兜底(兼容被第三方应用关联的字幕扩展名)。
    static let contentTypes: [UTType] = {
        var types: [UTType] = [.plainText, .text, .data]
        for fileExtension in PrimuseConstants.readableLyricsExtensions + ["txt"] {
            if let type = UTType(filenameExtension: fileExtension), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()

    // MARK: - Reading and matching

    private func prepare(_ urls: [URL]) async {
        phase = .reading
        let files = await SpokenTranscriptImportReader.read(urls)
        let tracks = await SpokenTranscriptImportReader.tracks(for: request.songs)
        let result = SpokenTranscriptImportMatcher.match(
            files: files.map { SpokenTranscriptImportMatcher.File(name: $0.name, level: $0.level) },
            tracks: tracks
        )
        let segments = SpokenTranscriptTrackTimeline.segments(durations: request.songs.map(\.duration))
        var rows: [SpokenTranscriptImportPlan.Row] = []
        for match in result.matches {
            guard let index = request.songs.firstIndex(where: { $0.id == match.trackID }),
                  let lines = files[match.fileIndex].lines else { continue }
            let song = request.songs[index]
            let localized = SpokenTranscriptTrackTimeline.localized(lines, in: segments[index])
            let current = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id)
            rows.append(SpokenTranscriptImportPlan.Row(
                song: song,
                fileName: files[match.fileIndex].name,
                lines: SpokenTranscriptImportPolicy.importedDocument(localized, fileName: files[match.fileIndex].name),
                replacesUserTranscript: current.flatMap(SpokenTranscriptOrigin.init(lines:)) == .userProvided
            ))
        }
        let skipped = result.skipped.map {
            SpokenTranscriptImportPlan.Skipped(
                fileIndex: $0.fileIndex, fileName: files[$0.fileIndex].name, reason: $0.reason,
                isGarbled: files[$0.fileIndex].isGarbled
            )
        }
        phase = .review(SpokenTranscriptImportPlan(rows: rows, skipped: skipped))
    }

    private func commit(_ plan: SpokenTranscriptImportPlan, alreadyImported: Int = 0) async {
        phase = .importing
        let failed = await SpokenTranscriptImportWriter.save(plan.rows)
        let outcome = SpokenTranscriptImportOutcome(
            imported: alreadyImported + plan.rows.count - failed.count, failed: failed
        )
        plog("📜 imported \(outcome.imported) transcript(s) into '\(request.title)' failed=\(failed.count)")
        phase = .done(outcome)
    }

    private func retry(_ outcome: SpokenTranscriptImportOutcome) async {
        await commit(SpokenTranscriptImportPlan(rows: outcome.failed, skipped: []), alreadyImported: outcome.imported)
    }
}

/// 一批文字稿写完的结果。没存成的留着,可以再试。
struct SpokenTranscriptImportOutcome {
    let imported: Int
    let failed: [SpokenTranscriptImportPlan.Row]
}

enum SpokenTranscriptImportWriter {
    /// 逐份存进 Primuse,返回没存成的。同一章的文字稿可能正在被别处写(自动读取、另一处保存),隔一下再试两次。
    @MainActor
    static func save(
        _ rows: [SpokenTranscriptImportPlan.Row], store: MetadataAssetStore = .shared
    ) async -> [SpokenTranscriptImportPlan.Row] {
        var failed: [SpokenTranscriptImportPlan.Row] = []
        for row in rows {
            var saved = false
            for attempt in 0..<3 where !saved {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(200)) }
                saved = await store.cacheLyrics(row.lines, forSongID: row.song.id, force: true, origin: .user)
            }
            guard saved else {
                failed.append(row)
                continue
            }
            NotificationCenter.default.post(name: .primuseLyricsDidChange, object: row.song.id)
        }
        return failed
    }
}

enum SpokenTranscriptImportPhase {
    case choosing
    case reading
    case review(SpokenTranscriptImportPlan)
    case importing
    case done(SpokenTranscriptImportOutcome)

    /// 全部存成后只剩「完成」;有没存成的,留着「取消」给不想再试的人关掉。
    var hidesCancelButton: Bool {
        if case .done(let outcome) = self { return outcome.failed.isEmpty }
        return false
    }
}

struct SpokenTranscriptImportPlan {
    struct Row: Identifiable {
        let song: Song
        let fileName: String
        let lines: [LyricLine]
        let replacesUserTranscript: Bool

        var id: String { song.id }
    }

    struct Skipped: Identifiable {
        let fileIndex: Int
        let fileName: String
        let reason: SpokenTranscriptImportMatcher.SkipReason
        /// 读得出来,但大半是乱码。
        var isGarbled = false

        var id: Int { fileIndex }
    }

    let rows: [Row]
    let skipped: [Skipped]
}

/// 面板里的几段,按进行到哪一步换内容。
private struct SpokenTranscriptImportContent: View {
    let title: String
    let phase: SpokenTranscriptImportPhase
    let onChoose: () -> Void

    var body: some View {
        switch phase {
        case .choosing:
            introSection
        case .reading, .importing:
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("lyrics_sources_editor_loading")
                        .foregroundStyle(.secondary)
                }
            }
        case .review(let plan):
            SpokenTranscriptImportReview(plan: plan, onChoose: onChoose)
        case .done(let outcome):
            if outcome.imported > 0 {
                Section {
                    Text(verbatim: String(format: String(localized: "transcript_import_done %lld"), Int64(outcome.imported)))
                }
            }
            if !outcome.failed.isEmpty {
                Section {
                    ForEach(outcome.failed) { row in
                        SpokenTranscriptImportRowView(row: row)
                    }
                } header: {
                    Text("transcript_import_failed_header")
                } footer: {
                    Text("transcript_import_failed_hint")
                }
            }
        }
    }

    private var introSection: some View {
        Section {
            Text(verbatim: title)
                .font(.headline)
            Text("transcript_import_intro")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("transcript_import_choose", action: onChoose)
        } footer: {
            Text("transcript_import_footer")
        }
    }
}

/// 对上的几份和对不上的几份。
private struct SpokenTranscriptImportReview: View {
    let plan: SpokenTranscriptImportPlan
    let onChoose: () -> Void

    var body: some View {
        if plan.rows.isEmpty {
            Section {
                Text("transcript_import_no_match")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section {
                ForEach(plan.rows) { row in
                    SpokenTranscriptImportRowView(row: row)
                }
            } header: {
                Text(verbatim: String(format: String(localized: "transcript_import_matched_header %lld"), Int64(plan.rows.count)))
            } footer: {
                Text("transcript_import_footer")
            }
        }
        if !plan.skipped.isEmpty {
            Section {
                ForEach(plan.skipped) { skipped in
                    SpokenTranscriptImportSkippedRow(skipped: skipped)
                }
            } header: {
                Text("transcript_import_skipped_header")
            }
        }
        Section {
            Button("transcript_import_choose_again", action: onChoose)
        }
    }
}

private struct SpokenTranscriptImportRowView: View {
    let row: SpokenTranscriptImportPlan.Row

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: row.song.title)
                .lineLimit(2)
            Text(verbatim: detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if row.replacesUserTranscript {
                Text("transcript_import_replaces_edit")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        let summary = LyricsDocumentSummary(lines: row.lines)
        let key: String.LocalizationValue = summary.isWordLevel
            ? "lyrics_sources_summary_word %lld"
            : (summary.isSynchronized
                ? "lyrics_sources_summary_line %lld"
                : "lyrics_sources_summary_plain %lld")
        return row.fileName + " · " + String(format: String(localized: key), Int64(summary.lineCount))
    }
}

private struct SpokenTranscriptImportSkippedRow: View {
    let skipped: SpokenTranscriptImportPlan.Skipped

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: skipped.fileName)
                .lineLimit(2)
            Text(reasonKey)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var reasonKey: LocalizedStringKey {
        switch skipped.reason {
        case .unreadable where skipped.isGarbled: "transcript_import_reason_garbled"
        case .unreadable: "transcript_import_reason_unreadable"
        case .noTrack: "transcript_import_reason_no_track"
        case .duplicate: "transcript_import_reason_duplicate"
        }
    }
}

/// 读选中的文件、取各章的音频文件名。
enum SpokenTranscriptImportReader {
    struct LoadedFile: Sendable {
        let name: String
        /// 读不出能用的文字稿时为 nil。
        let lines: [LyricLine]?
        /// 认得出一行行文字,但大半是乱码,没法用。
        var isGarbled = false

        var level: LyricsTimingLevel? { lines.map(LyricsTimingLevel.init(lines:)) }
    }

    /// 解码和解析放到后台:一章的逐词稿上万行。和别处读有声内容的文字稿一样,单个文件最大 32 MB。
    static func read(_ urls: [URL]) async -> [LoadedFile] {
        let limit = LyricsSidecarTargetPolicy.maximumSpokenWordReadByteCount
        return await Task.detached(priority: .userInitiated) {
            urls.map { url -> LoadedFile in
                let name = url.lastPathComponent
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = readBytes(from: url, limit: limit),
                      let text = SpokenTranscriptImportPolicy.decodeTranscriptText(data) else {
                    return LoadedFile(name: name, lines: nil)
                }
                let parsed = LyricsContentParser.parseText(text)
                let lines = LossyDecodedLyricsRepair.usableImportedDocument(parsed)
                return LoadedFile(name: name, lines: lines?.isEmpty == false ? lines : nil, isGarbled: lines == nil)
            }
        }.value
    }

    private nonisolated static func readBytes(from url: URL, limit: Int) -> Data? {
        if let data = try? Data(contentsOf: url) {
            return data.count <= limit ? data : nil
        }
        var coordinated: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { resolved in
            if let data = try? Data(contentsOf: resolved), data.count <= limit {
                coordinated = data
            }
        }
        return error == nil ? coordinated : nil
    }

    /// 各章按什么名字对:音频文件名(服务端的歌曲路径是合成的,问音乐源要真名)和标题。
    @MainActor
    static func tracks(for songs: [Song]) async -> [SpokenTranscriptImportMatcher.Track] {
        let sourceManager = AppServices.shared.sourceManager
        var connectors: [String: (any ServerTranscriptFileConnector)?] = [:]
        var tracks: [SpokenTranscriptImportMatcher.Track] = []
        for song in songs {
            if connectors[song.sourceID] == nil {
                let connector = try? await sourceManager.auxiliaryConnector(for: song)
                connectors[song.sourceID] = .some(connector as? any ServerTranscriptFileConnector)
            }
            var fileName: String?
            if let files = connectors[song.sourceID] ?? nil {
                fileName = await files.serverAudioFileName(for: song.filePath)
            } else if !song.isCueTrack, !song.isStreamDescriptor {
                fileName = song.filePath.contains("://")
                    ? (URL(string: song.filePath)?.lastPathComponent ?? (song.filePath as NSString).lastPathComponent)
                    : (song.filePath as NSString).lastPathComponent
            }
            tracks.append(SpokenTranscriptImportMatcher.Track(
                id: song.id,
                fileName: fileName,
                title: song.title,
                trackNumber: song.trackNumber
            ))
        }
        return tracks
    }
}
