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
        try Task.checkCancellation()
        PagedSpokenWordProgress.forBook(reference).receive(page)
        return page
    }

    /// 书架、搜索或 CarPlay 直接点播放一本尚未展开章节的远程有声书时，按需定位续播页并返回该页队列。
    @MainActor
    func resolveInitialBookPlaybackPage(
        for reference: ServerPagedBookReference,
        requestedItemID: String? = nil,
        requestedIndex: Int? = nil,
        pageSize: Int = ServerBookChapterPage.defaultPageSize
    ) async throws -> (page: ServerBookChapterPage, startSongID: String?) {
        try await PagedSpokenWordProgress.forBook(reference).startPage(
            requestedID: requestedItemID != reference.catalogEntrySongID ? requestedItemID : nil,
            requestedIndex: requestedIndex, pageSize: pageSize
        ) { offset in
            try await fetchBookChapterPage(reference: reference, offset: offset, limit: pageSize)
        }
    }
}
