import Foundation
import PrimuseKit

struct LocalReferenceResolutionState: Sendable {
    #if os(macOS)
    static let defaultUnavailableRetryCooldownNanoseconds: UInt64 = 5_000_000_000
    #else
    static let defaultUnavailableRetryCooldownNanoseconds: UInt64 = 3_000_000_000
    #endif

    var hasResolved = false
    var bookmarksUnavailable = false
    var observedVolumeGeneration: UInt64 = 0
    var lastUnavailableUptime: UInt64?
    var unavailableRetryCooldownNanoseconds: UInt64 = defaultUnavailableRetryCooldownNanoseconds
    var resolutionCount = 0
}

extension LocalFileSource {
    var referenceResolutionCount: Int { referenceState.resolutionCount }

    func setUnavailableRetryCooldownForTesting(_ nanoseconds: UInt64) {
        referenceState.unavailableRetryCooldownNanoseconds = nanoseconds
    }

    func resolveReferenceRootsIfNeeded(
        checkReachability: Bool = false,
        forceRetryUnavailable: Bool = false
    ) {
        #if os(iOS) || os(macOS)
        let currentGeneration = LocalVolumeEventLog.shared.currentGeneration
        var volumeAffected = false
        var shouldRetryUnavailable = false

        if referenceState.hasResolved {
            if referenceState.bookmarksUnavailable {
                let generationChanged = currentGeneration != referenceState.observedVolumeGeneration
                let cooldownElapsed: Bool = {
                    guard let lastUptime = referenceState.lastUnavailableUptime else { return true }
                    return DispatchTime.now().uptimeNanoseconds &- lastUptime
                        >= referenceState.unavailableRetryCooldownNanoseconds
                }()
                shouldRetryUnavailable = forceRetryUnavailable || generationChanged || cooldownElapsed
                guard shouldRetryUnavailable else { return }
            } else if !referenceRoots.isEmpty {
                #if os(macOS)
                let check = LocalVolumeEventLog.shared.checkForAffectedVolume(
                    since: referenceState.observedVolumeGeneration,
                    rootPaths: referenceRoots.map { $0.url.path }
                )
                referenceState.observedVolumeGeneration = check.generation
                volumeAffected = check.affected
                #else
                referenceState.observedVolumeGeneration = currentGeneration
                #endif
            }
        }

        let rootUnreachable = !referenceState.bookmarksUnavailable
            && checkReachability
            && !referenceRoots.isEmpty
            && referenceRoots.contains { !referenceRootIsReachable($0) }

        guard !referenceState.hasResolved
                || shouldRetryUnavailable
                || volumeAffected
                || rootUnreachable else { return }

        let wasUnavailable = referenceState.bookmarksUnavailable
        let previousPaths = referenceRoots.map { $0.url.standardizedFileURL.path }
        referenceState.hasResolved = true
        referenceState.observedVolumeGeneration = LocalVolumeEventLog.shared.currentGeneration
        referenceState.resolutionCount += 1

        // Actor-isolated I/O: constructing a connector on the UI thread never
        // waits for ScopedBookmarkAgent or an unavailable network volume.
        guard let references = LocalBookmarkStore.resolveReferences(sourceID: sourceID) else {
            releaseReferenceRoots()
            referenceState.bookmarksUnavailable = false
            referenceState.lastUnavailableUptime = nil
            return
        }

        releaseReferenceRoots()

        if references.isEmpty {
            referenceState.bookmarksUnavailable = true
            referenceState.lastUnavailableUptime = DispatchTime.now().uptimeNanoseconds
            hasCheckedPendingRewrites = false
            return
        }

        referenceState.bookmarksUnavailable = false
        referenceState.lastUnavailableUptime = nil
        referenceRoots = references.map { reference in
            let folderURL = reference.isDirectory ? nil : reference.folderURL
            return LocalReferenceRoot(
                virtualPathComponent: reference.virtualPathComponent,
                url: reference.url,
                isDirectory: reference.isDirectory,
                usesSecurityScope: reference.url.startAccessingSecurityScopedResource(),
                folderURL: folderURL,
                folderUsesSecurityScope: folderURL?.startAccessingSecurityScopedResource() ?? false
            )
        }
        if referenceRoots.count == 1, referenceRoots[0].virtualPathComponent == nil {
            basePath = referenceRoots[0].url
        }

        let currentPaths = referenceRoots.map { $0.url.standardizedFileURL.path }
        if wasUnavailable || (!previousPaths.isEmpty && previousPaths != currentPaths) || volumeAffected {
            hasCheckedPendingRewrites = false
            NotificationCenter.default.post(
                name: .primuseLocalReferenceDidRecover,
                object: nil,
                userInfo: ["sourceID": sourceID]
            )
        }
        #else
        guard !referenceState.hasResolved else { return }
        referenceState.hasResolved = true
        #endif
    }

    func releaseReferenceRoots() {
        for root in referenceRoots where root.usesSecurityScope {
            root.url.stopAccessingSecurityScopedResource()
        }
        for root in referenceRoots where root.folderUsesSecurityScope {
            root.folderURL?.stopAccessingSecurityScopedResource()
        }
        referenceRoots.removeAll()
        cachedPathResolver = nil
    }

    func referenceRootIsReachable(_ root: LocalReferenceRoot) -> Bool {
        if FileManager.default.fileExists(atPath: root.url.path) { return true }
        if !root.isDirectory && UbiquitousPlaybackFile.isEvictedPlaceholder(root.url) { return true }
        return false
    }

    func restorePendingRewritesIfNeeded() async {
        guard !hasCheckedPendingRewrites else { return }
        // 上次原地改写失败、放回也没成的文件:这个源一被用到就先试着放回。
        hasCheckedPendingRewrites = true
        await Self.restorePendingRewrites(sourceID: sourceID)
    }

    func localURLResolvingRemountIfNeeded(for path: String) async throws -> URL {
        var fileURL = try resolvedURL(for: path, allowRoot: true)
        if !FileManager.default.fileExists(atPath: fileURL.path),
           !UbiquitousPlaybackFile.isEvictedPlaceholder(fileURL),
           !referenceRoots.isEmpty,
           referenceRoots.contains(where: { !referenceRootIsReachable($0) }) {
            resolveReferenceRootsIfNeeded(checkReachability: true)
            fileURL = try resolvedURL(for: path, allowRoot: true)
        }
        // 被系统腾出空间的 iCloud 云盘文件在原路径上可能不存在(只剩 `.名字.icloud`
        // 占位),照样交出原路径,由播放层先把它下载回来。
        guard FileManager.default.fileExists(atPath: fileURL.path)
                || UbiquitousPlaybackFile.isEvictedPlaceholder(fileURL) else {
            throw SourceError.fileNotFound(path)
        }
        if await UbiquitousPlaybackFile.isCloudBacked(fileURL) {
            CloudBackedLocalSourceRegistry.shared.setCloudBacked(true, for: sourceID)
        }
        return fileURL
    }
}
