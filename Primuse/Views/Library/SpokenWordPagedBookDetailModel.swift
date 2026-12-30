import Foundation
import Observation
import PrimuseKit
import SwiftUI

/// 按需分页加载远程有声书或播客节目单集（Audiobookshelf、Ting Reader）的详情页状态模型。
@MainActor
@Observable
final class SpokenWordPagedBookDetailModel {
    private(set) var activeReference: ServerPagedBookReference?
    @ObservationIgnored private var catalogChapterCount: Int?
    private(set) var windowStartOffset: Int = 0
    private(set) var nextOffset: Int?
    private(set) var totalCount: Int = 0
    private(set) var totalDuration: TimeInterval = 0
    // crash-pattern: allow library-array-property bounded paged chapters for the single opened audiobook
    private(set) var loadedSongs: [Song] = []
    private(set) var embeddedChapters: [MediaChapter] = []
    @ObservationIgnored private var requestedOffset: Int?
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

    func prepareIfNeeded(
        for reference: ServerPagedBookReference, catalogChapterCount: Int? = nil, sourceManager: SourceManager
    ) {
        if activeReference == reference, self.catalogChapterCount == catalogChapterCount,
           hasLoadedChapters || isLoadingInitial {
            return
        }
        loadTask?.cancel()
        moreTask?.cancel()
        activeReference = reference
        self.catalogChapterCount = catalogChapterCount
        loadedSongs = []
        embeddedChapters = []
        nextOffset = nil
        loadErrorMessage = nil
        totalCount = 0
        totalDuration = 0
        windowStartOffset = 0
        loadPage(offset: nil, sourceManager: sourceManager)
    }

    func selectRange(_ range: ServerBookChapterPage.PageRange, sourceManager: SourceManager) {
        guard activeReference != nil else { return }
        if isLoadingInitial, requestedOffset == range.offset { return }
        if windowStartOffset == range.offset, hasLoadedChapters {
            keepLoadedRange()
            return
        }
        loadPage(offset: range.offset, sourceManager: sourceManager)
    }

    func keepLoadedRange() {
        guard hasLoadedChapters, isLoadingInitial || loadErrorMessage != nil else { return }
        requestGeneration &+= 1
        loadTask?.cancel()
        isLoadingInitial = false
        loadErrorMessage = nil
        requestedOffset = nil
    }

    func retry(sourceManager: SourceManager) {
        guard activeReference != nil else { return }
        loadPage(offset: requestedOffset, sourceManager: sourceManager)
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
            } catch {
                if !(error is CancellationError) {
                    plog("⚠️ Failed to load next spoken-word chapter page: \(error.localizedDescription)")
                }
            }
        }
    }

    private func loadPage(offset: Int?, sourceManager: SourceManager) {
        guard let reference = activeReference else { return }
        loadTask?.cancel()
        moreTask?.cancel()
        if reference.isPodcast { loadedSongs = [] }
        isLoadingMore = false
        isLoadingInitial = true
        loadErrorMessage = nil
        requestGeneration &+= 1
        let generation = requestGeneration
        requestedOffset = offset
        loadTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.requestGeneration == generation {
                    self.isLoadingInitial = false
                }
            }
            guard let self else { return }
            do {
                let page: ServerBookChapterPage
                if let offset {
                    page = try await sourceManager.fetchBookChapterPage(reference: reference, offset: offset, limit: Self.pageSize)
                } else {
                    page = try await sourceManager.resolveInitialBookPlaybackPage(for: reference, pageSize: Self.pageSize).page
                }
                guard !Task.isCancelled, self.requestGeneration == generation, self.activeReference == reference else {
                    return
                }
                self.windowStartOffset = page.offset
                self.loadedSongs = page.songs
                self.embeddedChapters = page.embeddedChapters
                self.nextOffset = page.nextOffset
                self.totalCount = page.totalCount
                self.totalDuration = page.totalDuration
            } catch {
                guard !Task.isCancelled, self.requestGeneration == generation else { return }
                self.loadErrorMessage = error.localizedDescription
            }
        }
    }

    func projectedBook(catalogBook: SpokenWordBook, progressRevision: Int) -> SpokenWordBook {
        _ = progressRevision
        guard !loadedSongs.isEmpty else { return catalogBook }
        let store = SpokenWordStore.shared
        let items = loadedSongs.map { SpokenWordBookSupport.item(for: $0, store: store) }
        guard let window = SpokenWordBookGrouping.books(from: items).first, let activeReference else { return catalogBook }
        return PagedSpokenWordProgress.forBook(activeReference).project(
            window, offset: windowStartOffset, totalCount: totalCount,
            totalDuration: totalDuration > 0 ? totalDuration : catalogBook.totalDuration
        )
    }
}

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

struct SpokenWordBookRangePicker: View {
    typealias Range = ServerBookChapterPage.PageRange

    let ranges: [Range]
    let active: Range
    let listeningIndex: Int?
    let onSelect: (Range) -> Void
    let onLocate: (Int) -> Void

    private var tint: Color { ListeningSpace.spokenWord.tint }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                navigation.fixedSize()
                Spacer(minLength: 0)
                locate.fixedSize()
            }
            VStack(alignment: .leading, spacing: 0) {
                navigation
                locate
            }
        }
        .font(.subheadline.monospacedDigit())
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("spokenWord.chapterRanges")
    }

    private var navigation: some View {
        let index = ranges.firstIndex(of: active) ?? 0
        return HStack(spacing: 10) {
            Menu {
                ForEach(ranges) { range in
                    Button { onSelect(range) } label: {
                        if range == active {
                            Label(range.chapterTitle, systemImage: "checkmark")
                        } else if let listeningIndex, range.contains(index: listeningIndex) {
                            Label(range.chapterTitle, systemImage: "headphones")
                        } else {
                            Text(verbatim: range.chapterTitle)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(verbatim: active.chapterTitle)
                        .fontWeight(.semibold)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }
                .frame(minHeight: controlSide)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .fixedSize()
            #endif
            .accessibilityIdentifier("spokenWord.chapterRange")
            HStack(spacing: 0) {
                stepButton(index - 1, direction: "chevron.backward")
                Divider().frame(height: 14)
                stepButton(index + 1, direction: "chevron.forward")
            }
            .background(.quaternary.opacity(0.5), in: Capsule())
        }
    }

    private var controlSide: CGFloat {
        #if os(macOS)
        32
        #else
        44
        #endif
    }

    private func stepButton(_ index: Int, direction: String) -> some View {
        let target = ranges.indices.contains(index) ? ranges[index] : nil
        return Button {
            if let target { onSelect(target) }
        } label: {
            Image(systemName: direction)
                .font(.subheadline.weight(.semibold))
                .frame(width: controlSide, height: controlSide)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .accessibilityLabel(Text(verbatim: target?.chapterTitle ?? ""))
        .accessibilityHidden(target == nil)
    }

    @ViewBuilder
    private var locate: some View {
        if let listeningIndex {
            let title = PMString("spoken_word_listening_at_format", listeningIndex + 1)
            Button { onLocate(listeningIndex) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "headphones")
                    Text(verbatim: title)
                }
                .fontWeight(.medium)
                .foregroundStyle(tint)
                .frame(minHeight: controlSide)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("spokenWord.locateChapter")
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
    @State private var pendingJump: Jump?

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
            for: model.totalCount == 1 ? projected : catalogBook,
            songs: catalogSongs.isEmpty ? activeSongs : catalogSongs,
            metadata: activeMetadata
        )
        let presentedChapters = model.loadedSongs.isEmpty
            ? []
            : SpokenWordChapterPresentation.present(
                names: SpokenWordBookSupport.chapterNames(in: projected, metadata: activeMetadata, player: player, library: library)
            )
        let songsByID = Dictionary(model.loadedSongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ranges = model.pageRanges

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
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            header(projected, model.loadedSongs, headerInfo)
                                .padding(.horizontal, inset)
                                .padding(.vertical, 16)
                            if model.hasLoadedChapters {
                                if ranges.isEmpty {
                                    chapters(projected, indices: projected.items.indices, songs: songsByID, titles: presentedChapters)
                                } else {
                                    let visible = model.windowStartOffset..<(model.windowStartOffset + projected.items.count)
                                    ForEach(ranges.filter { visible.contains($0.offset) }) { range in
                                        let first = range.offset - visible.lowerBound
                                        let end = min(projected.items.count, first + range.count)
                                        Section {
                                            chapters(projected, indices: first..<end, songs: songsByID, titles: presentedChapters)
                                        } header: {
                                            SpokenWordBookRangePicker(
                                                ranges: ranges, active: range, listeningIndex: projected.pagedProgress?.resumeIndex,
                                                onSelect: { jump(.range($0.offset), in: projected, proxy: proxy) },
                                                onLocate: { jump(.chapter($0), in: projected, proxy: proxy) }
                                            )
                                            .padding(.horizontal, inset)
                                            .padding(.vertical, 4)
                                            .background(.background)
                                            .overlay(alignment: .bottom) { Divider() }
                                            .id(Jump.range(range.offset))
                                        }
                                    }
                                }
                                if model.isLoadingMore {
                                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 16)
                                }
                            } else {
                                loadStatus.frame(maxWidth: .infinity, minHeight: 140)
                            }
                        }
                    }
                    .overlay(alignment: .top) {
                        if model.hasLoadedChapters && (model.isLoadingInitial || model.loadErrorMessage != nil) {
                            loadStatus.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .onChange(of: model.windowStartOffset) {
                        guard let target = pendingJump else { return }
                        pendingJump = nil
                        scroll(to: target, in: projected, proxy: proxy)
                    }
                }
                .accessibilityIdentifier("spokenWord.chapters")
                .pmExtendsUnderVerticalBar()
            }
        }
        .task(id: CatalogKey(reference: reference, count: catalogBook.catalogChapterCount)) {
            pendingJump = nil
            model.prepareIfNeeded(for: reference, catalogChapterCount: catalogBook.catalogChapterCount,
                                  sourceManager: sourceManager)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseSpokenWordDidChange)) { _ in
            progressRevision &+= 1
        }
    }

    private struct CatalogKey: Equatable {
        let reference: ServerPagedBookReference
        let count: Int?
    }

    private enum Jump: Hashable {
        case range(Int)
        case chapter(Int)

        var index: Int {
            switch self {
            case .range(let offset), .chapter(let offset): offset
            }
        }
    }

    private func jump(_ target: Jump, in book: SpokenWordBook, proxy: ScrollViewProxy) {
        if book.items.indices.contains(target.index - model.windowStartOffset) {
            pendingJump = nil
            model.keepLoadedRange()
            scroll(to: target, in: book, proxy: proxy)
        } else if let range = model.pageRanges.first(where: { $0.contains(index: target.index) }) {
            pendingJump = target
            model.selectRange(range, sourceManager: sourceManager)
        }
    }

    private func scroll(to target: Jump, in book: SpokenWordBook, proxy: ScrollViewProxy) {
        switch target {
        case .range:
            proxy.scrollTo(target, anchor: .top)
        case .chapter(let index):
            let local = index - model.windowStartOffset
            if book.items.indices.contains(local) { proxy.scrollTo(book.items[local].id, anchor: .center) }
        }
    }

    @ViewBuilder
    private var loadStatus: some View {
        if let message = model.loadErrorMessage {
            VStack(spacing: 12) {
                Text(verbatim: message).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("retry") { model.retry(sourceManager: sourceManager) }
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, inset)
        } else if model.isLoadingInitial {
            ProgressView()
        }
    }

    private func chapters(
        _ book: SpokenWordBook, indices: Range<Int>, songs: [String: Song], titles: [SpokenWordChapterPresentation.Chapter]
    ) -> some View {
        ForEach(indices, id: \.self) { index in
            let item = book.items[index]
            SpokenWordBookChapterRowButton(
                book: book, songs: model.loadedSongs, song: songs[item.id], index: index, item: item,
                presentedChapter: titles.indices.contains(index) ? titles[index] : nil,
                displayNumber: model.windowStartOffset + index + 1
            )
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .padding(.horizontal, inset)
            .overlay(alignment: .bottom) {
                Divider().padding(.leading, inset + 40).padding(.trailing, inset)
            }
            .id(item.id)
            .onAppear { model.loadNextPageIfNeeded(appearingIndex: index, sourceManager: sourceManager) }
        }
    }
}
