import Foundation
import os
import Testing
@testable import PrimuseKit

/// 整库分组重建的取消:每个检查点(含按标题多核分片里那几次)问到「取消」就停,之后不再回调,
/// 接着重建得到的结果与参照实现逐项一致。
@Suite("Library grouping rebuild cancellation")
struct LibraryCatalogGroupingRebuildTests {
    typealias Differential = LibraryGroupingDifferentialTests

    @Test("Cancelling at any checkpoint stops the rebuild, latches, and resumes to the reference result")
    func cancellationAtEveryCheckpointResumes() throws {
        var rng = CatalogTestRandom(seed: 7_331)
        var model = Differential.Model()
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(model.configuration)
        var serial = 0
        for _ in 0..<60 { _ = try Differential.randomStep(&rng, model: &model, catalog: catalog, serial: &serial) }
        let expected = Differential.referenceSnapshot(model)

        let questions = OSAllocatedUnfairLock(initialState: 0)
        try catalog.rebuildGrouping(isCancelled: {
            questions.withLock { $0 += 1 }
            return false
        })
        let checkpoints = questions.withLock { $0 }
        #expect(checkpoints >= 3, "rows, titles and the later phases each ask")
        let uninterrupted = try Differential.catalogSnapshot(catalog)
        #expect(uninterrupted == expected, "\(Differential.describeDifference(uninterrupted, expected))")

        for stop in 1...checkpoints {
            let asked = OSAllocatedUnfairLock(initialState: 0)
            #expect(throws: LibraryCatalogError.cancelled) {
                try catalog.rebuildGrouping(isCancelled: {
                    asked.withLock { count in
                        count += 1
                        return count >= stop
                    }
                })
            }
            #expect(asked.withLock { $0 } == stop, "after the first cancel nothing asks again (checkpoint \(stop))")
            try catalog.rebuildGrouping()
            let resumed = try Differential.catalogSnapshot(catalog)
            #expect(resumed == expected, "checkpoint \(stop):\n\(Differential.describeDifference(resumed, expected))")
        }
    }
}
