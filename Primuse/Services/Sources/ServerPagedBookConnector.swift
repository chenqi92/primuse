import Foundation
import PrimuseKit

/// 支持按「一本书 / 一档节目」入库、在打开详情或起播时才分页查询章节 / 单集的连接器。
protocol ServerPagedBookConnector: MusicSourceConnector {
    func fetchBookChapterPage(
        reference: ServerPagedBookReference,
        offset: Int,
        limit: Int
    ) async throws -> ServerBookChapterPage
}

extension RoutedAudiobookshelfConnector: ServerPagedBookConnector {
    func fetchBookChapterPage(
        reference: ServerPagedBookReference,
        offset: Int,
        limit: Int
    ) async throws -> ServerBookChapterPage {
        try await routing.withRead { connector in
            guard let paged = connector as? any ServerPagedBookConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await paged.fetchBookChapterPage(reference: reference, offset: offset, limit: limit)
        }
    }
}

extension RoutedTingReaderConnector: ServerPagedBookConnector {
    func fetchBookChapterPage(
        reference: ServerPagedBookReference,
        offset: Int,
        limit: Int
    ) async throws -> ServerBookChapterPage {
        try await routing.withRead { connector in
            guard let paged = connector as? any ServerPagedBookConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await paged.fetchBookChapterPage(reference: reference, offset: offset, limit: limit)
        }
    }
}

extension SourceManager {
    func fetchBookChapterPage(
        reference: ServerPagedBookReference,
        offset: Int,
        limit: Int = ServerBookChapterPage.defaultPageSize
    ) async throws -> ServerBookChapterPage {
        guard let source = await source(withID: reference.sourceID),
              source.isEnabled, !source.isDeleted,
              let paged = connector(for: source) as? any ServerPagedBookConnector else {
            throw PagedSongCatalogError.unavailable
        }
        let page = try await paged.fetchBookChapterPage(reference: reference, offset: offset, limit: limit)
        adoptPagedBookProgress(from: page, reference: reference)
        return page
    }

    /// 书架、搜索或 CarPlay 直接点播放一本尚未展开章节的远程有声书时，按需定位续播页并返回该页队列。
    @MainActor
    func resolveInitialBookPlaybackPage(
        for reference: ServerPagedBookReference,
        requestedItemID: String? = nil,
        pageSize: Int = ServerBookChapterPage.defaultPageSize
    ) async throws -> (page: ServerBookChapterPage, startSongID: String?) {
        let anchor = ServerPagedBookResumeStore.anchor(forBookKey: reference.serverBookKey)
        let targetID = requestedItemID != reference.catalogEntrySongID ? requestedItemID : nil
        let initialOffset = anchor?.chapterIndex.map {
            ServerBookChapterPage.pageOffset(containingIndex: $0, pageSize: pageSize)
        } ?? 0
        var page = try await fetchBookChapterPage(reference: reference, offset: initialOffset, limit: pageSize)
        let wantedID = targetID ?? page.resumeSongID ?? anchor?.chapterSongID
        if let wantedID, !page.songs.contains(where: { $0.id == wantedID }),
           let resumeIndex = page.resumeChapterIndex {
            let resumePageOffset = ServerBookChapterPage.pageOffset(containingIndex: resumeIndex, pageSize: pageSize)
            if resumePageOffset != page.offset {
                page = try await fetchBookChapterPage(reference: reference, offset: resumePageOffset, limit: pageSize)
            }
        }
        let resolvedStartID = wantedID.flatMap { id in page.songs.contains(where: { $0.id == id }) ? id : nil }
            ?? page.songs.first?.id
        return (page, resolvedStartID)
    }

    @MainActor
    private func adoptPagedBookProgress(
        from page: ServerBookChapterPage,
        reference: ServerPagedBookReference
    ) {
        if !page.progressRecords.isEmpty {
            let entries: [SpokenWordStore.ServerProgress] = page.progressRecords.map {
                ($0.songID, $0.position, $0.duration, $0.isFinished, $0.updatedAt)
            }
            let adopted = SpokenWordStore.shared.adoptServerProgress(
                entries[...],
                audiobookshelf: reference.provider == .audiobookshelf
            )
            if adopted > 0 {
                SpokenWordStore.shared.persistLocally(waitForWrite: false)
            }
        }
        if let resumeID = page.resumeSongID {
            ServerPagedBookResumeStore.record(
                bookKey: reference.serverBookKey,
                chapterSongID: resumeID,
                chapterIndex: page.resumeChapterIndex
            )
        }
    }
}
