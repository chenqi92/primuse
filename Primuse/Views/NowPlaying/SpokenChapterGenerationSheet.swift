import PrimuseKit
import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

struct SpokenChapterGenerationSheet: View {
    let song: Song
    var bookSongs: [Song] = [] // crash-pattern: allow library-array-property bounded chapters of the single audiobook in chapter generation sheet
    let library: MusicLibrary
    let loadTranscript: @MainActor (Song) async -> [LyricLine]
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(\.dismiss) private var dismiss
    @State private var wholeBook = false
    @State private var confirmsUpload = false
    @State private var confirmsDelete = false
    @State private var consent: BuiltInAIConsentRequest?
    @State private var error: String?
    @State private var editingIndex: Int?
    @State private var editingSongID = ""
    @State private var editingTitle = ""
    @State private var editingPreview = false
    @State private var resumingJobID: String?
    @State private var discardingJobID: String?
    @State private var showsImporter = false
    @State private var importPreview: SpokenChapterImportPreview?
    @State private var importTask: Task<Void, Never>?
    @State private var isImporting = false
    @State private var isApplyingImport = false
    @State private var confirmsImport = false

    var generator: SpokenChapterGenerator = .shared
    private var record: SpokenChapterRecord? {
        library.generatedChapterRecord(id: song.id).flatMap { $0.isDeleted ? nil : $0 }
    }

    var body: some View {
        NavigationStack {
            Form {
                #if !os(tvOS)
                importSection
                #endif
                Section {
                    Text(song.title).font(.headline)
                    if bookSongs.count > 1 {
                        Toggle("chapter_generation_whole_book", isOn: $wholeBook).disabled(generator.isRunning)
                    }
                    if generator.isRunning {
                        Text(generator.currentTitle).lineLimit(2)
                        ProgressView(value: (Double(generator.completedItems) + generator.progress) / Double(max(1, generator.totalItems)))
                        Button("chapter_generation_pause") { generator.cancel() }
                    } else {
                        Button("chapter_generation_start") { requestStart() }
                            .disabled(generator.isApplying || isApplyingImport)
                    }
                    if let failure = error ?? generator.failure { Text(failure).foregroundStyle(.secondary) }
                }
                if !generator.isRunning, !generator.jobs(for: song.id).isEmpty {
                    Section("chapter_generation_saved_jobs") {
                        ForEach(generator.jobs(for: song.id)) { job in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(job.title)
                                ProgressView(value: job.progress)
                                if let date = job.retryAt, date > Date() {
                                    Text(date, style: .relative).foregroundStyle(.secondary)
                                }
                                HStack {
                                    Button("chapter_generation_resume") { requestStart(resuming: job.id) }
                                        .disabled(generator.isApplying)
                                        .accessibilityIdentifier("chapters.job.resume")
                                    Spacer()
                                    Button("delete", role: .destructive) { discardingJobID = job.id }
                                        .disabled(generator.isApplying)
                                        .accessibilityIdentifier("chapters.job.delete")
                                }
                                #if !os(tvOS)
                                .buttonStyle(.borderless)
                                #endif
                            }
                        }
                    }
                }
                if !generator.previews.isEmpty {
                    ForEach(generator.previews) { preview in
                        Section(preview.song.title) {
                            chapterRows(preview.record.chapters, songID: preview.id, isPreview: true)
                        }
                    }
                    if !generator.isRunning, generator.completedItems == generator.totalItems {
                        Button("chapter_generation_apply") {
                            Task {
                                do { try await generator.apply(to: library); error = nil }
                                catch let failure as SpokenChapterGeneration.Failure { error = SpokenChapterGenerator.message(failure) }
                                catch { self.error = String(localized: "chapter_generation_failed") }
                            }
                        }
                        .disabled(generator.isApplying)
                    }
                }
                if let record {
                    Section {
                        Toggle(LocalizedStringKey(record.origin == .imported ? "chapter_import_use" : "chapter_generation_use"), isOn: Binding(get: { record.isEnabled }, set: { enabled in
                            updateRecord { $0.isEnabled = enabled }
                        }))
                        .accessibilityIdentifier("chapters.saved.enabled")
                        chapterRows(record.chapters, songID: song.id, isPreview: false)
                        Button("delete", role: .destructive) { confirmsDelete = true }
                    }
                }
            }
            #if os(macOS)
            // Mac 弹框: 标题行(写着是哪一本 / 哪一集) + 表单 + 底栏「完成」。
            .formStyle(.grouped)
            .macFormSheet(
                title: Text("spoken_chapters_manage"),
                subtitle: Text(verbatim: song.title),
                systemImage: "list.bullet.rectangle"
            ) {
                Button("done") { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
            #endif
            #if os(tvOS)
            .safeAreaInset(edge: .top) {
                HStack {
                    Text("spoken_chapters_manage").font(.title).foregroundStyle(.white)
                    Spacer()
                    Button("done") { dismiss() }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 24)
                .background(.black)
            }
            #elseif os(iOS)
            .navigationTitle(Text("spoken_chapters_manage"))
            #endif
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(iOS)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("done") { dismiss() } } }
            #endif
            .alert(Text("chapter_generation_title"), isPresented: $confirmsUpload) {
                Button("cancel", role: .cancel) {}
                Button("chapter_generation_start") {
                    do {
                        try intelligence.grantRemoteConsent()
                        if intelligence.needsBuiltInConsent(for: .spokenChapters) {
                            consent = BuiltInAIConsentRequest(onAgree: start)
                        } else { start() }
                    } catch { self.error = String(localized: "chapter_generation_failed") }
                }
            } message: { Text("chapter_generation_upload") }
            .alert(Text("chapter_generation_discard_job"), isPresented: Binding(
                get: { discardingJobID != nil }, set: { if !$0 { discardingJobID = nil } }
            )) {
                Button("cancel", role: .cancel) { discardingJobID = nil }
                Button("delete", role: .destructive) {
                    if let id = discardingJobID {
                        do { try generator.discard(id) }
                        catch { self.error = String(localized: "chapter_generation_save_failed") }
                    }
                    discardingJobID = nil
                }
            }
            .alert(Text("delete"), isPresented: $confirmsDelete) {
                Button("cancel", role: .cancel) {}
                Button("delete", role: .destructive) { updateRecord { $0.isDeleted = true; $0.chapters = [] } }
            }
            .alert(Text("chapter_generation_rename"), isPresented: Binding(get: { editingIndex != nil }, set: { if !$0 { editingIndex = nil } })) {
                TextField("chapter_generation_name", text: $editingTitle)
                Button("cancel", role: .cancel) { editingIndex = nil }
                Button("done") {
                    if let index = editingIndex {
                        if editingPreview { generator.rename(songID: editingSongID, index: index, title: editingTitle) }
                        else {
                            let title = String(editingTitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
                            if !title.isEmpty { updateRecord { if $0.chapters.indices.contains(index) { $0.chapters[index].title = title } } }
                        }
                    }
                    editingIndex = nil
                }
            }
        }
        #if !os(tvOS)
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.plainText, .json]) { result in
            switch result {
            case .success(let url): readImport(url)
            case .failure: error = String(localized: "chapter_import_read_failed")
            }
        }
        #endif
        .alert(Text("chapter_import_replace"), isPresented: $confirmsImport) {
            Button("cancel", role: .cancel) {}
            Button("chapter_generation_apply") { applyImport() }
        }
        .onDisappear { importTask?.cancel() }
        .builtInAIConsentSheet($consent)
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 540, minHeight: 540, idealHeight: 640)
        #elseif os(tvOS)
        .preferredColorScheme(.dark)
        .environment(\.colorScheme, .dark)
        .background(Color.black.ignoresSafeArea())
        #endif
    }

    #if !os(tvOS)
    private var importSection: some View {
        Section {
            Button("chapter_import_file") { showsImporter = true }
                .disabled(isImporting || isApplyingImport || generator.isApplying)
                .accessibilityIdentifier("chapters.import")
            if isImporting { ProgressView() }
            if let preview = importPreview {
                ForEach(preview.chapters) { chapter in
                    HStack {
                        Text(ChapterTimeFormatter.string(from: chapter.startTime)).monospacedDigit().foregroundStyle(.secondary)
                        Text(chapter.title)
                    }
                }
                HStack {
                    Button("cancel") { importPreview = nil }
                        .accessibilityIdentifier("chapters.import.cancel")
                    Spacer()
                    Button("chapter_generation_apply") {
                        if record != nil { confirmsImport = true } else { applyImport() }
                    }
                    .accessibilityIdentifier("chapters.import.apply")
                }
                .buttonStyle(.borderless)
                .disabled(isApplyingImport || generator.isApplying)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("chapter_import_formats")
                Text(verbatim: "00:00 Opening\n12:30 Next chapter")
                    .font(.caption.monospaced())
                Text(verbatim: "{\"version\":\"1.2.0\",\"chapters\":[{\"startTime\":0,\"title\":\"Opening\"}]}")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
    }

    private func readImport(_ url: URL) {
        importTask?.cancel()
        importPreview = nil
        error = nil
        isImporting = true
        let id = song.id
        let duration = song.duration
        let revision = library.generatedChapterRecord(id: id)?.revision
        importTask = Task {
            defer { isImporting = false }
            do {
                let preview = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let file = try FileHandle(forReadingFrom: url)
                    defer { try? file.close() }
                    let data = try file.read(upToCount: SpokenChapterImport.maximumBytes + 1) ?? Data()
                    return try SpokenChapterImportPreview(songID: id, data: data, duration: duration, previousRevision: revision)
                }.value
                try Task.checkCancellation()
                importPreview = preview
            } catch is CancellationError {
            } catch let failure as SpokenChapterImport.Failure {
                self.error = Self.importMessage(failure)
            } catch {
                self.error = String(localized: "chapter_import_read_failed")
            }
        }
    }
    #endif

    private static func importMessage(_ failure: SpokenChapterImport.Failure) -> String {
        switch failure {
        case .tooLarge: String(localized: "chapter_import_too_large")
        case .invalidTimeline: String(localized: "chapter_import_invalid_timeline")
        case .invalidFormat, .empty: String(localized: "chapter_import_invalid_format")
        }
    }

    private func applyImport() {
        guard let preview = importPreview, !isApplyingImport, !generator.isApplying else { return }
        do {
            let record = try preview.record(replacing: library.generatedChapterRecord(id: song.id))
            library.saveGeneratedChapterRecord(record)
            isApplyingImport = true
            Task {
                defer { isApplyingImport = false }
                if case .success = await library.persistNowAndWait() {
                    importPreview = nil
                    error = nil
                } else { error = String(localized: "chapter_generation_save_failed") }
            }
        } catch { self.error = String(localized: "chapter_import_changed") }
    }

    private func requestStart(resuming id: String? = nil) {
        resumingJobID = id
        if intelligence.spokenChaptersNeedsRemoteConsent {
            confirmsUpload = true
        } else if intelligence.needsBuiltInConsent(for: .spokenChapters) {
            consent = BuiltInAIConsentRequest(onAgree: start)
        } else { start() }
    }

    private func start() {
        error = nil
        let songs: [Song]
        if let id = resumingJobID, let job = generator.savedJobs.first(where: { $0.id == id }) {
            let available = Dictionary(([song] + bookSongs).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            songs = job.songIDs.compactMap { available[$0] ?? library.song(id: $0) }
            guard songs.count == job.songIDs.count else {
                error = String(localized: "chapter_generation_missing_items")
                return
            }
        } else { songs = wholeBook ? bookSongs : [song] }
        generator.start(songs: songs, library: library, intelligence: intelligence,
                        loadTranscript: loadTranscript, resuming: resumingJobID)
    }

    private func updateRecord(_ change: (inout SpokenChapterRecord) -> Void) {
        guard var value = record else { return }
        change(&value)
        value.updatedAt = Date(); value.revision = UUID().uuidString
        library.saveGeneratedChapterRecord(value)
    }

    private func chapterRows(_ chapters: [MediaChapter], songID: String, isPreview: Bool) -> some View {
        ForEach(Array(chapters.enumerated()), id: \.offset) { index, chapter in
            Button {
                editingSongID = songID; editingPreview = isPreview
                editingTitle = chapter.title; editingIndex = index
            } label: {
                HStack {
                    Text(ChapterTimeFormatter.string(from: chapter.startTime)).monospacedDigit().foregroundStyle(.secondary)
                    Text(chapter.title).foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            #if !os(tvOS)
            .buttonStyle(.plain)
            #endif
            .contextMenu {
                Button("chapter_generation_rename") {
                    editingSongID = songID; editingPreview = isPreview
                    editingTitle = chapter.title; editingIndex = index
                }
                if chapters.count > 1 {
                    Button("delete", role: .destructive) {
                        if isPreview { generator.remove(songID: songID, index: index) }
                        else { updateRecord { if $0.chapters.indices.contains(index) { $0.chapters.remove(at: index) } } }
                    }
                }
            }
        }
    }
}

#if DEBUG && os(iOS)
private extension SpokenChapterGenerationSheet {
    func withTestImport(_ preview: SpokenChapterImportPreview?) -> Self {
        var view = self
        view._importPreview = State(initialValue: preview)
        return view
    }
}

struct SpokenChapterManagementTestHost: View {
    @StateObject private var fixture = Fixture()
    private var library: MusicLibrary { fixture.library }
    private var intelligence: MusicIntelligenceService { fixture.intelligence }
    private let song = Song(id: "chapter-test", title: "Chapter test book", duration: 50_000,
                            fileFormat: .mp3, filePath: "chapter-test.mp3", sourceID: "test")
    @State private var generator = SpokenChapterGenerator(usesDefaultStorage: false)
    @State private var prepared = false
    @State private var showsChapters = false

    @MainActor
    private final class Fixture: ObservableObject {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ChapterManagementUITests")
        let defaults = UserDefaults(suiteName: "ChapterManagementUITests")!
        let intelligence: MusicIntelligenceService
        let library: MusicLibrary

        init() {
            let settings = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
            settings.recordBuiltInAIConsent()
            intelligence = MusicIntelligenceService(settingsStore: settings, recommendationReuseDefaults: defaults)
            try? intelligence.grantRemoteConsent()
            library = MusicLibrary(storageDirectory: directory)
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: "ChapterManagementUITests")
            try? FileManager.default.removeItem(at: directory)
        }
    }

    var body: some View {
        Button("spoken_chapters_manage") { showsChapters = true }
            .accessibilityIdentifier("chapters.test.open")
            .disabled(!prepared)
            .sheet(isPresented: $showsChapters, onDismiss: { generator.cancel() }) {
                SpokenChapterGenerationSheet(song: song, library: library, loadTranscript: { _ in
                    // Suspend before any provider request if a tap accidentally resumes the job.
                    try? await Task.sleep(for: .seconds(60))
                    return []
                }, generator: generator)
                .withTestImport(importPreview)
                .environment(intelligence)
            }
            .task {
                guard !prepared else { return }
                if ProcessInfo.processInfo.environment["PRIMUSE_CHAPTER_TEST_MODE"] == "job" {
                    generator.start(songs: [song], library: library,
                        loadTranscript: { _ in [.init(timestamp: 0, text: "Opening", isSynchronized: true)] },
                        limits: intelligence.spokenChapterLimits,
                        checkpointNamespace: intelligence.spokenChapterCheckpointNamespace,
                        request: { _ in throw SpokenChapterGeneration.Failure.invalidResponse })
                    await generator.waitForCompletion()
                }
                prepared = true
            }
            .onDisappear {
                generator.cancel()
                fixture.cleanUp()
            }
    }

    private var importPreview: SpokenChapterImportPreview? {
        guard let text = ProcessInfo.processInfo.environment["PRIMUSE_CHAPTER_TEST_IMPORT"] else { return nil }
        return try? SpokenChapterImportPreview(songID: song.id, data: Data(text.utf8), duration: song.duration,
                                               previousRevision: library.generatedChapterRecord(id: song.id)?.revision)
    }
}
#endif
