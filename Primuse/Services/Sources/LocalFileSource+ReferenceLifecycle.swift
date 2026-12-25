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
    var wasReleasedForUnmount = false
    var observedVolumeGeneration: UInt64 = 0
    var lastUnavailableUptime: UInt64?
    var lastUnreachableAttemptUptime: UInt64?
    var unreachableObservedVolumeGeneration: UInt64?
    var lastForcedRetryUptime: UInt64?
    var forcedRetryObservedVolumeGeneration: UInt64?
    var unavailableRetryCooldownNanoseconds: UInt64 = defaultUnavailableRetryCooldownNanoseconds
    var uptimeProvider: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    var resolutionCount = 0
    var resolveReferencesOverride: (@Sendable (String) -> [LocalBookmarkStore.ResolvedReference]?)?
}

extension LocalFileSource {
    var referenceResolutionCount: Int { referenceState.resolutionCount }
    var activeReferenceRootCountForTesting: Int { referenceRoots.count }

    func setUnavailableRetryCooldownForTesting(_ nanoseconds: UInt64) {
        referenceState.unavailableRetryCooldownNanoseconds = nanoseconds
    }

    func setUptimeProviderForTesting(_ provider: (@Sendable () -> UInt64)?) {
        referenceState.uptimeProvider = provider ?? { DispatchTime.now().uptimeNanoseconds }
    }

    func setReferenceResolverForTesting(
        _ resolver: (@Sendable (String) -> [LocalBookmarkStore.ResolvedReference]?)?
    ) {
        referenceState.resolveReferencesOverride = resolver
    }

    func resolveReferenceRootsIfNeeded(
        checkReachability: Bool = false,
        forceRetryUnavailable: Bool = false
    ) {
        #if os(iOS) || os(macOS)
        let currentGeneration = LocalVolumeEventLog.shared.currentGeneration
        let nowUptime = referenceState.uptimeProvider()
        let canForceRetry: Bool = {
            guard forceRetryUnavailable else { return false }
            guard let lastForced = referenceState.lastForcedRetryUptime else { return true }
            if let lastGeneration = referenceState.forcedRetryObservedVolumeGeneration,
               currentGeneration != lastGeneration {
                return true
            }
            return nowUptime &- lastForced >= referenceState.unavailableRetryCooldownNanoseconds
        }()
        var volumeAffected = false
        var shouldRetryUnavailable = false

        if referenceState.hasResolved {
            if referenceState.bookmarksUnavailable {
                let generationChanged = currentGeneration != referenceState.observedVolumeGeneration
                let cooldownElapsed: Bool = {
                    guard let lastUptime = referenceState.lastUnavailableUptime else { return true }
                    return nowUptime &- lastUptime >= referenceState.unavailableRetryCooldownNanoseconds
                }()
                shouldRetryUnavailable = canForceRetry || generationChanged || cooldownElapsed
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

        let recoveredFromUnreachable = !referenceState.bookmarksUnavailable
            && checkReachability
            && !referenceRoots.isEmpty
            && !rootUnreachable
            && referenceState.lastUnreachableAttemptUptime != nil

        let shouldRetryUnreachable: Bool = {
            guard rootUnreachable else { return false }
            if canForceRetry { return true }
            guard let lastAttempt = referenceState.lastUnreachableAttemptUptime else { return true }
            if let lastGeneration = referenceState.unreachableObservedVolumeGeneration,
               currentGeneration != lastGeneration {
                return true
            }
            return nowUptime &- lastAttempt >= referenceState.unavailableRetryCooldownNanoseconds
        }()

        guard !referenceState.hasResolved
                || shouldRetryUnavailable
                || volumeAffected
                || shouldRetryUnreachable
                || recoveredFromUnreachable else { return }

        let wasUnavailable = referenceState.bookmarksUnavailable
        let wasReleasedForUnmount = referenceState.wasReleasedForUnmount
        let previousPaths = referenceRoots.map { $0.url.standardizedFileURL.path }
        referenceState.hasResolved = true
        let resolvedGeneration = LocalVolumeEventLog.shared.currentGeneration
        referenceState.observedVolumeGeneration = resolvedGeneration
        referenceState.resolutionCount += 1

        // Actor-isolated I/O: constructing a connector on the UI thread never
        // waits for ScopedBookmarkAgent or an unavailable network volume.
        let references: [LocalBookmarkStore.ResolvedReference]?
        if let override = referenceState.resolveReferencesOverride {
            references = override(sourceID)
        } else {
            references = LocalBookmarkStore.resolveReferences(sourceID: sourceID)
        }
        guard let references else {
            releaseReferenceRoots()
            referenceState.bookmarksUnavailable = false
            referenceState.lastUnavailableUptime = nil
            referenceState.lastUnreachableAttemptUptime = nil
            referenceState.unreachableObservedVolumeGeneration = nil
            referenceState.lastForcedRetryUptime = nil
            referenceState.forcedRetryObservedVolumeGeneration = nil
            return
        }

        releaseReferenceRoots()

        if references.isEmpty {
            let afterUptime = referenceState.uptimeProvider()
            referenceState.bookmarksUnavailable = true
            referenceState.lastUnavailableUptime = afterUptime
            referenceState.lastUnreachableAttemptUptime = nil
            referenceState.unreachableObservedVolumeGeneration = nil
            if forceRetryUnavailable {
                referenceState.lastForcedRetryUptime = afterUptime
                referenceState.forcedRetryObservedVolumeGeneration = resolvedGeneration
            }
            hasCheckedPendingRewrites = false
            return
        }

        referenceState.bookmarksUnavailable = false
        referenceState.wasReleasedForUnmount = false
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
        LocalFileSourceVolumeRegistry.shared.register(self)
        if referenceRoots.count == 1, referenceRoots[0].virtualPathComponent == nil {
            basePath = referenceRoots[0].url
        }

        let allRootsReachable = !referenceRoots.contains(where: { !referenceRootIsReachable($0) })
        if allRootsReachable {
            referenceState.lastUnreachableAttemptUptime = nil
            referenceState.unreachableObservedVolumeGeneration = nil
            referenceState.lastForcedRetryUptime = nil
            referenceState.forcedRetryObservedVolumeGeneration = nil
        } else {
            let afterUptime = referenceState.uptimeProvider()
            referenceState.lastUnreachableAttemptUptime = afterUptime
            referenceState.unreachableObservedVolumeGeneration = resolvedGeneration
            if forceRetryUnavailable {
                referenceState.lastForcedRetryUptime = afterUptime
                referenceState.forcedRetryObservedVolumeGeneration = resolvedGeneration
            }
        }

        let currentPaths = referenceRoots.map { $0.url.standardizedFileURL.path }
        if wasUnavailable
            || wasReleasedForUnmount
            || (!previousPaths.isEmpty && previousPaths != currentPaths)
            || volumeAffected
            || (recoveredFromUnreachable && allRootsReachable) {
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

    #if os(iOS) || os(macOS)
    /// Releases held security-scoped reference roots residing on `volumePath`
    /// (or all roots when `volumePath` is `nil`/empty) so Finder can safely
    /// eject an external drive without seeing Primuse hold open scopes.
    @discardableResult
    func releaseReferenceRootsIfAffected(byVolumePath volumePath: String?) -> Bool {
        guard !referenceRoots.isEmpty else { return false }
        let affected: Bool
        if let volumePath, !volumePath.isEmpty {
            affected = referenceRoots.contains { root in
                if LocalVolumeEventLog.path(
                    LocalVolumeEventLog.normalizedPath(for: root.url),
                    isInsideVolume: volumePath
                ) {
                    return true
                }
                if let folderURL = root.folderURL,
                   LocalVolumeEventLog.path(
                    LocalVolumeEventLog.normalizedPath(for: folderURL),
                    isInsideVolume: volumePath
                   ) {
                    return true
                }
                return false
            }
        } else {
            affected = true
        }
        guard affected else { return false }
        releaseReferenceRoots()
        referenceState.hasResolved = false
        referenceState.bookmarksUnavailable = false
        referenceState.wasReleasedForUnmount = true
        referenceState.lastUnavailableUptime = nil
        referenceState.lastUnreachableAttemptUptime = nil
        referenceState.unreachableObservedVolumeGeneration = nil
        referenceState.lastForcedRetryUptime = nil
        referenceState.forcedRetryObservedVolumeGeneration = nil
        hasCheckedPendingRewrites = false
        return true
    }
    #endif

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
