import Foundation
import Testing
@testable import PrimuseKit

@Suite("ConnectorCatalogSyncStatePolicy")
struct ConnectorCatalogSyncStatePolicyTests {
    @Test("Non-pruning server walk persists discovered hierarchy so launch topology rebuild does not loop")
    func nonPruningWalkPersistsHierarchy() {
        let rootPath = "server-root:abs-lib"
        let folderPath = "server-folder:book-1"
        let walked = SourceSyncIndex([
            "hierarchy-root:\(rootPath)": SourceSyncIndexedItem(
                stableKey: "hierarchy-root:\(rootPath)",
                path: rootPath,
                displayName: "有声书",
                parentPath: nil,
                isDirectory: true,
                size: 0,
                modifiedDate: nil,
                revision: nil
            ),
            "hierarchy-folder:\(folderPath)": SourceSyncIndexedItem(
                stableKey: "hierarchy-folder:\(folderPath)",
                path: folderPath,
                displayName: "雾港",
                parentPath: rootPath,
                isDirectory: true,
                size: 0,
                modifiedDate: nil,
                revision: nil
            ),
            "hierarchy-song:ch-1": SourceSyncIndexedItem(
                stableKey: "hierarchy-song:ch-1",
                path: "/items/book-1/tracks/1.m4b",
                displayName: "第一章.m4b",
                parentPath: folderPath,
                isDirectory: false,
                songIDs: ["ch-1"],
                size: 1_024,
                modifiedDate: nil,
                revision: "rev-1"
            ),
        ])
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let state = ConnectorCatalogSyncStatePolicy.candidateSyncState(
            sourceID: "abs-source",
            scopeFingerprint: "scope-v2",
            identityScopeFingerprint: "identity-v2",
            allowsAuthoritativeCatalogPrune: false,
            baselineCursors: ["/": "unverified-cursor"],
            scanIndex: walked,
            nextScanEpoch: 1,
            supportsStatefulRefresh: true,
            rootIdentities: [],
            scanReconciliation: nil,
            heldDisappearance: nil,
            scanMissingStableKeys: [:],
            deletionPlan: nil,
            previousState: nil,
            retainsExistingSongID: { _ in false },
            now: now
        )

        #expect(!SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: .audiobookshelf, state: state))
        #expect(state.requiresDeepScan)
        #expect(state.cursors.isEmpty)
        #expect(state.lastFullScanAt == nil)
        #expect(state.lastSuccessfulSyncAt == now)
        #expect(state.index["hierarchy-song:ch-1"]?.songIDs == ["ch-1"])
    }

    @Test("Non-pruning walk preserves folder nodes and deletion witnesses of temporarily skipped books")
    func nonPruningWalkCarriesSkippedBookFoldersAndWitnesses() {
        let rootPath = "server-root:abs-lib"
        let authorPath = "server-folder:author-1"
        let skippedBookPath = "server-folder:book-skipped"
        let walkedBookPath = "server-folder:book-walked"

        let rootItem = SourceSyncIndexedItem(
            stableKey: "hierarchy-root:\(rootPath)",
            path: rootPath,
            displayName: "有声书",
            parentPath: nil,
            isDirectory: true,
            size: 0,
            modifiedDate: nil,
            revision: nil
        )
        let authorItem = SourceSyncIndexedItem(
            stableKey: "hierarchy-folder:\(authorPath)",
            path: authorPath,
            displayName: "刘试欣",
            parentPath: rootPath,
            isDirectory: true,
            size: 0,
            modifiedDate: nil,
            revision: nil
        )
        let skippedFolderItem = SourceSyncIndexedItem(
            stableKey: "hierarchy-folder:\(skippedBookPath)",
            path: skippedBookPath,
            displayName: "环形雷雨",
            parentPath: authorPath,
            isDirectory: true,
            size: 0,
            modifiedDate: nil,
            revision: nil
        )
        let skippedSongItem = SourceSyncIndexedItem(
            stableKey: "hierarchy-song:skipped-ch1",
            path: "/items/skipped/1.m4b",
            displayName: "01.m4b",
            parentPath: skippedBookPath,
            isDirectory: false,
            songIDs: ["skipped-ch1"],
            size: 2_048,
            modifiedDate: nil,
            revision: "r1"
        )
        let deletedSongItem = SourceSyncIndexedItem(
            stableKey: "hierarchy-song:gone-ch1",
            path: "/items/gone/1.m4b",
            displayName: "gone.m4b",
            parentPath: skippedBookPath,
            isDirectory: false,
            songIDs: ["gone-ch1"],
            size: 512,
            modifiedDate: nil,
            revision: "r0"
        )

        let previousFullScanAt = Date(timeIntervalSince1970: 1_690_000_000)
        let witness = SourceSyncReconciliation(
            kind: .serverCatalogMassDisappearance,
            unresolvedStableKeys: ["witness-song"],
            detectedAt: previousFullScanAt
        )
        let previousState = SourceSyncState(
            sourceID: "abs-source",
            scopeFingerprint: "scope-v1",
            identityScopeFingerprint: "identity-v1",
            cursors: ["/": "committed-cursor"],
            index: SourceSyncIndex([
                rootItem.stableKey: rootItem,
                authorItem.stableKey: authorItem,
                skippedFolderItem.stableKey: skippedFolderItem,
                skippedSongItem.stableKey: skippedSongItem,
                deletedSongItem.stableKey: deletedSongItem,
            ]),
            scanEpoch: 3,
            requiresDeepScan: false,
            lastFullScanAt: previousFullScanAt,
            lastSuccessfulSyncAt: previousFullScanAt,
            reconciliation: witness,
            missingCatalogSongIDs: ["witness-song": 1],
            deletionEvidenceRevision: "evidence-v1"
        )

        let walkedFolderItem = SourceSyncIndexedItem(
            stableKey: "hierarchy-folder:\(walkedBookPath)",
            path: walkedBookPath,
            displayName: "雾港",
            parentPath: rootPath,
            isDirectory: true,
            size: 0,
            modifiedDate: nil,
            revision: nil
        )
        let walkedSongItem = SourceSyncIndexedItem(
            stableKey: "hierarchy-song:walked-ch1",
            path: "/items/walked/1.m4b",
            displayName: "01.m4b",
            parentPath: walkedBookPath,
            isDirectory: false,
            songIDs: ["walked-ch1"],
            size: 4_096,
            modifiedDate: nil,
            revision: "r2"
        )
        let walkedIndex = SourceSyncIndex([
            rootItem.stableKey: rootItem,
            walkedFolderItem.stableKey: walkedFolderItem,
            walkedSongItem.stableKey: walkedSongItem,
        ])

        let librarySongIDs: Set<String> = ["skipped-ch1", "walked-ch1"]
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let state = ConnectorCatalogSyncStatePolicy.candidateSyncState(
            sourceID: "abs-source",
            scopeFingerprint: "scope-v2",
            identityScopeFingerprint: "identity-v1",
            allowsAuthoritativeCatalogPrune: false,
            baselineCursors: ["/": "new-uncommitted-cursor"],
            scanIndex: walkedIndex,
            nextScanEpoch: 4,
            supportsStatefulRefresh: true,
            rootIdentities: [],
            scanReconciliation: nil,
            heldDisappearance: nil,
            scanMissingStableKeys: [:],
            deletionPlan: nil,
            previousState: previousState,
            retainsExistingSongID: { librarySongIDs.contains($0) },
            now: now
        )

        #expect(!SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: .audiobookshelf, state: state))
        #expect(state.index["hierarchy-song:walked-ch1"] != nil)
        #expect(state.index["hierarchy-song:skipped-ch1"] != nil)
        #expect(state.index["hierarchy-folder:\(skippedBookPath)"]?.displayName == "环形雷雨")
        #expect(state.index["hierarchy-folder:\(authorPath)"]?.displayName == "刘试欣")
        #expect(state.index["hierarchy-song:gone-ch1"] == nil)
        #expect(state.cursors == ["/": "committed-cursor"])
        #expect(state.lastFullScanAt == previousFullScanAt)
        #expect(state.reconciliation == witness)
        #expect(state.missingCatalogSongIDs == ["witness-song": 1])
        #expect(state.deletionEvidenceRevision == "evidence-v1")
        #expect(state.requiresDeepScan)
    }

    @Test("Automatic retry failure count survives non-resumable checkpoint replacement and resets on user scan")
    func automaticRetryFailureCountCarry() {
        let start = Date(timeIntervalSince1970: 50_000)
        let failedTwice = ScanCheckpoint(
            phase: .initial,
            intent: .automatic,
            directories: ["/"],
            songs: [],
            totalCount: 0,
            currentFile: "",
            updatedAt: start,
            scopeFingerprint: "scope-a",
            automaticResumeFailureCount: 2,
            automaticResumeAfter: start.addingTimeInterval(600)
        )

        let automaticCarried = ConnectorCatalogSyncStatePolicy.automaticRetryFailureCountToCarry(
            contextIsUserInitiated: false,
            resumedCheckpoint: nil,
            matchingScopeCheckpoint: failedTwice
        )
        #expect(automaticCarried == 2)

        let preparedAutomatic = ScanCheckpointPreparationPolicy.preparingCheckpoint(
            existing: nil,
            directories: ["/"],
            mode: .automatic,
            scopeFingerprint: "scope-a",
            priorAutomaticResumeFailureCount: automaticCarried,
            now: start.addingTimeInterval(601)
        )
        #expect(preparedAutomatic.automaticResumeFailureCount == 2)
        let thirdFailure = preparedAutomatic.recordingAutomaticResumeFailure(at: start.addingTimeInterval(602))
        #expect(thirdFailure.automaticResumeFailureCount == 3)

        let userCarried = ConnectorCatalogSyncStatePolicy.automaticRetryFailureCountToCarry(
            contextIsUserInitiated: true,
            resumedCheckpoint: nil,
            matchingScopeCheckpoint: failedTwice
        )
        #expect(userCarried == 0)
    }

    /// 飞牛一时答了个空曲库：第一轮按大批消失留着歌，写下的状态没有根目录。自动重建若照跑，
    /// 每次启动都投一票，三票就把整库歌删了。
    @Test("A held mass disappearance is never confirmed by an automatic topology rebuild")
    func heldMassDisappearanceDoesNotRebuildTopology() {
        let songs = Set((0..<100).map { "song-\($0)" })
        let plan = ServerCatalogDeletionConfirmationPolicy.plan(
            existingSongIDs: songs, authoritativeSongIDs: [], previousMissingCounts: [:],
            previousEvidenceRevision: nil, currentRevision: "walk-1", authority: .authoritative
        )
        #expect(plan.holdsMassDisappearance)
        let held = SourceSyncReconciliation(
            kind: .serverCatalogMassDisappearance, unresolvedStableKeys: Array(plan.pendingSongIDs),
            detectedAt: Date(timeIntervalSince1970: 100_000)
        )
        func state(_ held: SourceSyncReconciliation?) -> SourceSyncState {
            ConnectorCatalogSyncStatePolicy.candidateSyncState(
                sourceID: "fn", scopeFingerprint: "scope", identityScopeFingerprint: "scope",
                allowsAuthoritativeCatalogPrune: true, baselineCursors: [:], scanIndex: .init(), nextScanEpoch: 2,
                supportsStatefulRefresh: false, rootIdentities: [], scanReconciliation: nil,
                heldDisappearance: held, scanMissingStableKeys: [:], deletionPlan: plan, previousState: nil,
                retainsExistingSongID: { songs.contains($0) }
            )
        }
        #expect(state(held).missingCatalogSongIDs.count == 100)
        #expect(!SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: .fnMusic, state: state(held)))
        #expect(SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: .fnMusic, state: state(nil)))
        #expect(SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: .fnMusic, state: nil))
    }
}
