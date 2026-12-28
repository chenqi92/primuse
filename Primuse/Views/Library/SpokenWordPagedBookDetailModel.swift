import Foundation
import Observation
import PrimuseKit
import SwiftUI

/// 按需分页加载远程有声书或播客节目单集（Audiobookshelf、Ting Reader）的详情页状态模型。
@MainActor
@Observable
final class SpokenWordPagedBookDetailModel {
    private(set) var activeReference: ServerPagedBookReference?
    private(set) var windowStartOffset: Int = 0
    private(set) var nextOffset: Int?
    private(set) var totalCount: Int = 0
    private(set) var totalDuration: TimeInterval = 0
    // crash-pattern: allow library-array-property bounded paged chapters for the single opened audiobook
    private(set) var loadedSongs: [Song] = []
    private(set) var embeddedChapters: [MediaChapter] = []
    private(set) var resumeSongID: String?
    private(set) var isLoadingInitial = false
    private(set) var isLoadingMore = false
    private(set) var loadErrorMessage: String?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var moreTask: Task<Void, Never>?
    @ObservationIgnored private var requestGeneration: UInt = 0

    init() {}
}

extension SpokenWordPagedBookDetailModel {
    static let pageSize = ServerBookChapterPage.defaultPageSize
    private static let maxWindowRetainedSongs = 600

    var pageRanges: [ServerBookChapterPage.PageRange] {
        ServerBookChapterPage.pageRanges(totalCount: totalCount, pageSize: Self.pageSize)
    }

    var hasLoadedChapters: Bool { !loadedSongs.isEmpty }

    func prepareIfNeeded(for reference: ServerPagedBookReference, sourceManager: SourceManager) {
        if activeReference == reference, (hasLoadedChapters || isLoadingInitial) {
            return
        }
        loadTask?.cancel()
        moreTask?.cancel()
        activeReference = reference
        loadedSongs = []
        embeddedChapters = []
        nextOffset = nil
        loadErrorMessage = nil
        let anchor = ServerPagedBookResumeStore.anchor(forBookKey: reference.serverBookKey)
        let startOffset = anchor?.chapterIndex.map {
            ServerBookChapterPage.pageOffset(containingIndex: $0, pageSize: Self.pageSize)
        } ?? 0
        loadPage(offset: startOffset, replacingWindow: true, sourceManager: sourceManager)
    }

    func selectRange(_ range: ServerBookChapterPage.PageRange, sourceManager: SourceManager) {
        guard activeReference != nil else { return }
        if windowStartOffset == range.offset, !loadedSongs.isEmpty, !isLoadingInitial {
            return
        }
        loadPage(offset: range.offset, replacingWindow: true, sourceManager: sourceManager)
    }

    func retry(sourceManager: SourceManager) {
        guard activeReference != nil else { return }
        loadPage(offset: windowStartOffset, replacingWindow: true, sourceManager: sourceManager)
    }

    func loadNextPageIfNeeded(appearingIndex: Int, sourceManager: SourceManager) {
        guard !isLoadingInitial, !isLoadingMore,
              let reference = activeReference,
              let targetNext = nextOffset,
              loadedSongs.count < Self.maxWindowRetainedSongs,
              appearingIndex >= max(0, loadedSongs.count - 12) else {
            return
        }
        isLoadingMore = true
        let generation = requestGeneration
        moreTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.requestGeneration == generation {
                    self.isLoadingMore = false
                }
            }
            guard let self else { return }
            do {
                let page = try await sourceManager.fetchBookChapterPage(
                    reference: reference,
                    offset: targetNext,
                    limit: Self.pageSize
                )
                guard !Task.isCancelled, self.requestGeneration == generation, self.activeReference == reference else {
                    return
                }
                var seen = Set(self.loadedSongs.lazy.map(\.id))
                let appended = page.songs.filter { seen.insert($0.id).inserted }
                self.loadedSongs.append(contentsOf: appended)
                self.nextOffset = page.nextOffset
                self.totalCount = max(self.totalCount, page.totalCount)
                if page.totalDuration > 0 { self.totalDuration = page.totalDuration }
                if let resume = page.resumeSongID { self.resumeSongID = resume }
            } catch {
                if !(error is CancellationError) {
                    plog("⚠️ Failed to load next spoken-word chapter page: \(error.localizedDescription)")
                }
            }
        }
    }

    private func loadPage(offset: Int, replacingWindow: Bool, sourceManager: SourceManager) {
        guard let reference = activeReference else { return }
        loadTask?.cancel()
        moreTask?.cancel()
        isLoadingMore = false
        isLoadingInitial = true
        loadErrorMessage = nil
        requestGeneration &+= 1
        let generation = requestGeneration
        if replacingWindow {
            windowStartOffset = max(0, offset)
            loadedSongs = []
            nextOffset = nil
        }
        loadTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.requestGeneration == generation {
                    self.isLoadingInitial = false
                }
            }
            guard let self else { return }
            do {
                let page = try await sourceManager.fetchBookChapterPage(
                    reference: reference,
                    offset: offset,
                    limit: Self.pageSize
                )
                guard !Task.isCancelled, self.requestGeneration == generation, self.activeReference == reference else {
                    return
                }
                self.windowStartOffset = page.offset
                self.loadedSongs = page.songs
                self.embeddedChapters = page.embeddedChapters
                self.nextOffset = page.nextOffset
                self.totalCount = page.totalCount
                self.totalDuration = page.totalDuration
                self.resumeSongID = page.resumeSongID
            } catch {
                guard !Task.isCancelled, self.requestGeneration == generation else { return }
                self.loadErrorMessage = error.localizedDescription
            }
        }
    }

    /// 用已加载的当前页章节与目录代表行的书籍信息拼成用于展示与起播的 `SpokenWordBook`。
    func projectedBook(catalogBook: SpokenWordBook, progressRevision: Int) -> SpokenWordBook {
        _ = progressRevision
        guard !loadedSongs.isEmpty else { return catalogBook }
        let store = SpokenWordStore.shared
        let items = loadedSongs.map { SpokenWordBookSupport.item(for: $0, store: store) }
        return SpokenWordBookGrouping.books(from: items).first ?? catalogBook
    }

    func summaryOverride(for catalogBook: SpokenWordBook, projected: SpokenWordBook) -> String {
        let count = totalCount > 0 ? totalCount : max(catalogBook.chapterCount, projected.chapterCount)
        let dur = totalDuration > 0 ? totalDuration : max(catalogBook.totalDuration, projected.totalDuration)
        var parts: [String] = []
        if count > 1 {
            parts.append(
                String(
                    format: String(localized: "spoken_word_book_progress_format"),
                    projected.finishedCount,
                    count
                )
            )
        }
        if dur > 0 {
            parts.append(ChapterTimeFormatter.string(from: dur))
        }
        return parts.joined(separator: " · ")
    }

    func playFromLoadedWindow(
        catalogBook: SpokenWordBook,
        projectedBook: SpokenWordBook,
        startingAt itemID: String?,
        player: AudioPlayerService
    ) {
        guard let reference = activeReference else { return }
        guard !loadedSongs.isEmpty else {
            SpokenWordBookSupport.play(catalogBook, songs: [], from: itemID, player: player)
            return
        }
        player.installPagedSpokenWordSession(
            reference: reference,
            windowStartOffset: windowStartOffset,
            nextOffset: nextOffset,
            totalCount: totalCount,
            totalDuration: totalDuration
        )
        let startID = itemID ?? resumeSongID ?? projectedBook.resumeItemID
        SpokenWordBookSupport.play(projectedBook, songs: loadedSongs, from: startID, player: player)
    }
}

/// 超过一页章节时显示的横向区间选集胶囊条（如 `1–100`、`101–200`）。
struct SpokenWordChapterPageRangeBar: View {
    let ranges: [ServerBookChapterPage.PageRange]
    let activeOffset: Int
    let loadedEndExclusive: Int
    let tint: Color
    let onSelect: (ServerBookChapterPage.PageRange) -> Void

    var body: some View {
        if !ranges.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ranges) { range in
                            let isSelected = range.offset >= activeOffset && range.offset < max(activeOffset + 1, loadedEndExclusive)
                            Button {
                                onSelect(range)
                            } label: {
                                Text(verbatim: range.label)
                                    .font(.caption.weight(isSelected ? .semibold : .medium).monospacedDigit())
                                    .foregroundStyle(isSelected ? .white : .primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        isSelected ? AnyShapeStyle(tint) : AnyShapeStyle(.quaternary.opacity(0.6)),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .id(range.id)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onAppear {
                    proxy.scrollTo(activeOffset, anchor: .center)
                }
                .onChange(of: activeOffset) { _, newValue in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newValue, anchor: .center)
                    }
                }
            }
        }
    }
}

/// 远程分页有声书的详情页主体视图：页头当场显示，章节按需分页查询并支持区间跳页与底部续载。
struct SpokenWordPagedBookDetailSection<Header: View>: View {
    let reference: ServerPagedBookReference
    let catalogBook: SpokenWordBook
    let catalogSongs: [Song] // crash-pattern: allow library-array-property single catalog representative row
    let activeMetadata: SpokenWordBookMetadata?
    @ViewBuilder var header: (SpokenWordBook, [Song], SpokenWordBookHeaderPresentation) -> Header

    @Environment(SourceManager.self) private var sourceManager
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @State private var model = SpokenWordPagedBookDetailModel()
    @State private var progressRevision = 0

    private var inset: CGFloat {
        #if os(macOS)
        PMSpace.xxxl
        #else
        16
        #endif
    }

    var body: some View {
        let projected = model.projectedBook(catalogBook: catalogBook, progressRevision: progressRevision)
        let activeSongs = model.loadedSongs.isEmpty ? catalogSongs : model.loadedSongs
        let headerInfo = SpokenWordBookPresentationResolver.header(
            for: projected,
            songs: catalogSongs.isEmpty ? activeSongs : catalogSongs,
            metadata: activeMetadata
        )
        let presentedChapters = model.loadedSongs.isEmpty
            ? []
            : SpokenWordChapterPresentation.present(
                names: SpokenWordBookSupport.chapterNames(in: projected, metadata: activeMetadata, player: player, library: library)
            )
        let songsByID = Dictionary(model.loadedSongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let tint = ListeningSpace.spokenWord.tint

        Group {
            if model.totalCount == 1,
               model.loadedSongs.count == 1,
               let singleItem = projected.items.first,
               let singleSong = model.loadedSongs.first {
                SpokenWordSingleFileDetailBody(
                    book: projected,
                    item: singleItem,
                    song: singleSong,
                    serverChapters: model.embeddedChapters
                ) {
                    header(projected, model.loadedSongs, headerInfo)
                } fallbackRow: {
                    SpokenWordBookChapterRowButton(
                        book: projected,
                        songs: model.loadedSongs,
                        song: singleSong,
                        index: 0,
                        item: singleItem,
                        presentedChapter: presentedChapters.first
                    )
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        header(projected, model.loadedSongs, headerInfo)
                            .padding(.horizontal, inset)
                            .padding(.vertical, 16)

                        if !model.pageRanges.isEmpty {
                            SpokenWordChapterPageRangeBar(
                                ranges: model.pageRanges,
                                activeOffset: model.windowStartOffset,
                                loadedEndExclusive: model.windowStartOffset + model.loadedSongs.count,
                                tint: tint
                            ) { range in
                                model.selectRange(range, sourceManager: sourceManager)
                            }
                            .padding(.horizontal, inset)
                            .padding(.bottom, 8)
                        }

                        if model.isLoadingInitial && model.loadedSongs.isEmpty {
                            ProgressView()
                                .frame(maxWidth: .infinity, minHeight: 140)
                        } else if let errorMessage = model.loadErrorMessage, model.loadedSongs.isEmpty {
                            VStack(spacing: 12) {
                                Text(verbatim: errorMessage)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                Button("retry") {
                                    model.retry(sourceManager: sourceManager)
                                }
                                .buttonStyle(.bordered)
                            }
                            .frame(maxWidth: .infinity, minHeight: 140)
                            .padding(.horizontal, inset)
                        } else {
                            ForEach(Array(projected.items.enumerated()), id: \.element.id) { index, item in
                                let song = songsByID[item.id]
                                let chapterNumber = song?.trackNumber ?? (model.windowStartOffset + index + 1)
                                SpokenWordBookChapterRowButton(
                                    book: projected,
                                    songs: model.loadedSongs,
                                    song: song,
                                    index: index,
                                    item: item,
                                    presentedChapter: index < presentedChapters.count ? presentedChapters[index] : nil,
                                    displayNumber: chapterNumber
                                )
                                .simultaneousGesture(TapGesture().onEnded {
                                    player.installPagedSpokenWordSession(
                                        reference: reference,
                                        windowStartOffset: model.windowStartOffset,
                                        nextOffset: model.nextOffset,
                                        totalCount: model.totalCount,
                                        totalDuration: model.totalDuration
                                    )
                                })
                                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                                .padding(.horizontal, inset)
                                .overlay(alignment: .bottom) {
                                    Divider()
                                        .padding(.leading, inset + 40)
                                        .padding(.trailing, inset)
                                }
                                .onAppear {
                                    model.loadNextPageIfNeeded(appearingIndex: index, sourceManager: sourceManager)
                                }
                            }

                            if model.isLoadingMore {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 16)
                            }
                        }
                    }
                }
                .accessibilityIdentifier("spokenWord.chapters")
                .pmExtendsUnderVerticalBar()
            }
        }
        .task(id: reference) {
            model.prepareIfNeeded(for: reference, sourceManager: sourceManager)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseSpokenWordDidChange)) { _ in
            progressRevision &+= 1
        }
    }
}
