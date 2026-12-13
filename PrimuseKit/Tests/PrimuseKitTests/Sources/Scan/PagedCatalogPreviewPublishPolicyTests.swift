import Foundation
import Testing
@testable import PrimuseKit

@Suite("Paged catalogue preview publishing")
struct PagedCatalogPreviewPublishPolicyTests {
    private func due(
        pending: Int,
        published: Bool = true,
        since: TimeInterval = 0,
        library: Int
    ) -> Bool {
        PagedCatalogPreviewPublishPolicy.isPublishDue(
            pendingRows: pending, hasPublished: published, sinceLastPublish: since, librarySongCount: library
        )
    }

    @Test("Nothing pending is never due")
    func emptyIsNeverDue() {
        #expect(!due(pending: 0, published: false, since: 3_600, library: 500_000))
        #expect(!due(pending: 0, since: 3_600, library: 100))
    }

    @Test("A small library keeps publishing every page")
    func smallLibraryPublishesEveryPage() {
        #expect(due(pending: 1, since: 0, library: 0))
        #expect(due(pending: 120, since: 0.4, library: 9_999))
    }

    @Test("The first page of a walk is published at once even on a large library")
    func firstPublishIsImmediate() {
        #expect(due(pending: 1, published: false, since: 0, library: 300_000))
    }

    @Test("A large library waits for a full batch or the spacing of its size")
    func largeLibraryCoalesces() {
        // 29 万首:间隔 60 秒(补读同一条规则),一批两千行。
        #expect(!due(pending: 130, since: 0.4, library: 290_000))
        #expect(!due(pending: 1_999, since: 59, library: 290_000))
        #expect(due(pending: PagedCatalogPreviewPublishPolicy.maximumPendingRows, since: 1, library: 290_000))
        #expect(due(pending: 1, since: 60, library: 290_000))
        // 2 万首:间隔 20 秒。
        #expect(!due(pending: 500, since: 19, library: 20_000))
        #expect(due(pending: 500, since: 20, library: 20_000))
    }

    @Test("The batch cap matches the terminal commit batch")
    func batchCapMatchesTheTerminalCommit() {
        #expect(PagedCatalogPreviewPublishPolicy.maximumPendingRows == LibraryScale.importBatchSize)
        #expect(PagedCatalogPreviewPublishPolicy.coalescingLibrarySongCount
            == LibraryPublishTimingPolicy.largeLibrarySongCount)
    }

    @Test("An initial scan of a large server coalesces after the first immediate page even when the local library starts empty")
    func initialLargeScanCoalescesAfterFirstPage() {
        let initialKnownLarge = PagedCatalogPreviewPublishPolicy.effectiveLibrarySongCount(
            currentLibrarySongs: 0,
            expectedCatalogSongs: 200_000,
            stagedSongs: 500
        )
        #expect(initialKnownLarge == 200_000)
        // 第一页立刻展示，不让新加的大曲库一直空白。
        #expect(due(pending: 500, published: false, since: 0, library: initialKnownLarge))
        // 后续 500 首小页不再每页触发整库写事务，而是攒到 2,000 首或到达时间间隔再交付。
        #expect(!due(pending: 500, published: true, since: 1, library: initialKnownLarge))
        #expect(due(pending: PagedCatalogPreviewPublishPolicy.maximumPendingRows, published: true, since: 1, library: initialKnownLarge))

        // 服务端没给预报总数时，一旦已暂存或已入库歌数跨过大曲库阈值也自动开始合并。
        let grownWithoutExpected = PagedCatalogPreviewPublishPolicy.effectiveLibrarySongCount(
            currentLibrarySongs: 4_000,
            expectedCatalogSongs: 0,
            stagedSongs: 12_000
        )
        #expect(grownWithoutExpected == 12_000)
        #expect(!due(pending: 500, published: true, since: 1, library: grownWithoutExpected))
    }
}
