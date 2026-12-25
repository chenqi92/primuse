import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 「始终保持离线」的歌在源上换了更大的文件:新的下完之前,旧的那份照样能放。
extension AutomaticOfflineSafetyTests {
    /// 宿主 App 自己的「始终保持离线」也在这一份缓存管理器里对账:曲库、下载目录一变就推进一次代次,比它小的一律当成过时的。
    /// 用例的代次往后留出一大截,宿主途中再对几次也不会改到这里的文件;收尾还回去,宿主接着对它自己的。
    @MainActor
    private func generationAheadOfTheHostApp() async -> Int {
        let cache = AudioCacheManager.shared
        let current = await cache.automaticPlaylistReconciliationGeneration
        addTeardownBlock { await cache.continueAutomaticPlaylistReconciliation(from: current) }
        return current + 1_000
    }

    @MainActor
    func testLargerSamePathReplacementKeepsPinnedCacheUsableDuringReconciliation() async throws {
        let sourceID = "offline-content-growth-\(UUID().uuidString)"
        let source = MusicSource(
            id: sourceID, name: "QA", type: .webdav,
            host: "offline-cache.invalid", authType: .none
        )
        let manager = SourceManager(sourcesProvider: { [source] in [source] })
        var original = Song(
            id: "song", title: "Track", fileFormat: .flac,
            filePath: "/album/track.flac", sourceID: sourceID, fileSize: 100
        )
        original.revision = "first"
        var replacement = original
        replacement.fileSize = 200
        replacement.revision = "second"

        let originalDesired = try XCTUnwrap(AlwaysDownloadCoordinator.makeDesiredSongs(
            selectedPlaylists: [("playlist", [original])], sources: [source]
        ).first)
        let replacementDesired = try XCTUnwrap(AlwaysDownloadCoordinator.makeDesiredSongs(
            selectedPlaylists: [("playlist", [replacement])], sources: [source]
        ).first)
        XCTAssertEqual(originalDesired.artifactPath, replacementDesired.artifactPath)
        XCTAssertNotEqual(originalDesired.artifactSignature, replacementDesired.artifactSignature)

        let verifiedSourceIDs = await manager.automaticOfflineVerifiedSourceIDs([sourceID])
        XCTAssertTrue(verifiedSourceIDs.contains(sourceID))
        let relativePath = originalDesired.artifactPath
        let cacheURL = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("primuse_audio_cache", isDirectory: true)
            .appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let oldBytes = Data(repeating: 0x5A, count: 100)
        try oldBytes.write(to: cacheURL)

        let generation = await generationAheadOfTheHostApp()
        let initialMissing = await manager.reconcileAutomaticPlaylistPins(
            [originalDesired], generation: generation
        )
        XCTAssertEqual(initialMissing, Set<String>())
        XCTAssertNotNil(manager.cachedURL(for: original))

        let disposition = AutomaticOfflineArtifactPolicy.refreshDisposition(
            fileExists: true,
            recordedArtifactSignature: originalDesired.artifactSignature,
            desiredArtifactSignature: replacementDesired.artifactSignature,
            recordedSourceIdentitySignature: originalDesired.sourceIdentitySignature,
            desiredSourceIdentitySignature: replacementDesired.sourceIdentitySignature,
            sourceScopeIsVerified: true
        )
        XCTAssertEqual(disposition, .preserveExisting)
        _ = await manager.reconcileAutomaticOfflineProvenance(
            [relativePath: disposition], generation: generation + 1
        )
        let missingAfterGrowth = await manager.reconcileAutomaticPlaylistPins(
            [replacementDesired], generation: generation + 1
        )
        XCTAssertEqual(missingAfterGrowth, Set<String>(), "The pinned old artifact must stay available while the larger replacement downloads")
        XCTAssertEqual(try? Data(contentsOf: cacheURL), oldBytes)
        XCTAssertNotNil(manager.cachedURL(for: replacement))
        // 歌曲行的缓存标记同样要把保留中的旧版本算作已离线。
        await manager.refreshOfflineAudioSnapshot(for: replacement)
        XCTAssertTrue(manager.offlineAudioSnapshot(for: replacement).isDownloaded)
        XCTAssertEqual(try? Data(contentsOf: cacheURL), oldBytes)

        _ = await manager.reconcileAutomaticPlaylistPins([], generation: generation + 2)
        await AudioCacheManager.shared.removeEntry(path: relativePath)
        try? FileManager.default.removeItem(at: cacheURL)
    }
}

private extension AudioCacheManager {
    func continueAutomaticPlaylistReconciliation(from generation: Int) {
        automaticPlaylistReconciliationGeneration = generation
    }
}
