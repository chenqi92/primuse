import Foundation
import PrimuseKit

/// Reference-counted security-scope token for active local file / folder roots.
/// Normal connector retirement (`refreshConnector(force: true)`) drops the
/// connector's reference while any in-flight `streamData` reader retains its
/// lease until the `FileHandle` closes; `willUnmount` revokes immediately so
/// Finder can eject external drives without `EBUSY`.
final class LocalSecurityScopeLease: @unchecked Sendable {
    let sourceID: String
    let url: URL
    private let lock = NSLock()
    private var usesPrimaryScope: Bool
    private var currentFolderURL: URL?
    private var usesFolderScope: Bool
    private var isRevoked = false

    init(
        sourceID: String,
        url: URL,
        usesPrimaryScope: Bool,
        folderURL: URL? = nil,
        usesFolderScope: Bool = false
    ) {
        self.sourceID = sourceID
        self.url = url
        self.usesPrimaryScope = usesPrimaryScope
        self.currentFolderURL = folderURL
        self.usesFolderScope = usesFolderScope
    }

    func attachFolder(_ folderURL: URL, usesScope: Bool) {
        let previousToStop: URL? = lock.withLock {
            guard !isRevoked else { return usesScope ? folderURL : nil }
            let old = usesFolderScope ? currentFolderURL : nil
            currentFolderURL = folderURL
            usesFolderScope = usesScope
            return old
        }
        previousToStop?.stopAccessingSecurityScopedResource()
    }

    #if os(iOS) || os(macOS)
    func matchesVolumePath(_ volumePath: String?) -> Bool {
        guard let volumePath, !volumePath.isEmpty else { return true }
        let (primaryURL, folderURL) = lock.withLock { (url, currentFolderURL) }
        if LocalVolumeEventLog.path(
            LocalVolumeEventLog.normalizedPath(for: primaryURL),
            isInsideVolume: volumePath
        ) {
            return true
        }
        if let folderURL,
           LocalVolumeEventLog.path(
            LocalVolumeEventLog.normalizedPath(for: folderURL),
            isInsideVolume: volumePath
           ) {
            return true
        }
        return false
    }
    #endif

    /// 还没被还掉(推出硬盘时会提前还)。
    var isActive: Bool { lock.withLock { !isRevoked } }

    @discardableResult
    func revokeImmediately() -> Bool {
        let actions: (stopPrimary: Bool, folderToStop: URL?) = lock.withLock {
            guard !isRevoked else { return (false, nil) }
            isRevoked = true
            let stopPrimary = usesPrimaryScope
            let folder = usesFolderScope ? currentFolderURL : nil
            usesPrimaryScope = false
            usesFolderScope = false
            return (stopPrimary, folder)
        }
        if actions.stopPrimary {
            url.stopAccessingSecurityScopedResource()
        }
        actions.folderToStop?.stopAccessingSecurityScopedResource()
        return actions.stopPrimary || actions.folderToStop != nil
    }

    deinit {
        _ = revokeImmediately()
    }
}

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
        #if os(macOS)
        let candidateUnmountPaths = referenceRoots.isEmpty
            ? [basePath.path]
            : referenceRoots.map(\.url.path)
        if LocalVolumeEventLog.shared.isVolumeUnmounting(
            forRootPaths: candidateUnmountPaths,
            nowUptime: nowUptime
        ) {
            for root in referenceRoots {
                root.scopeLease?.revokeImmediately()
            }
            releaseReferenceRoots()
            referenceState.hasResolved = false
            referenceState.wasReleasedForUnmount = true
            return
        }
        #endif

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
            referenceState.wasReleasedForUnmount = false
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

        #if os(macOS)
        if !references.isEmpty,
           LocalVolumeEventLog.shared.isVolumeUnmounting(
               forRootPaths: references.map(\.url.path) + references.compactMap { $0.folderURL?.path },
               nowUptime: nowUptime
           ) {
            releaseReferenceRoots()
            referenceState.hasResolved = false
            referenceState.wasReleasedForUnmount = true
            return
        }
        #endif

        referenceState.bookmarksUnavailable = false
        referenceState.wasReleasedForUnmount = false
        referenceState.lastUnavailableUptime = nil
        referenceRoots = references.map { reference in
            let folderURL = reference.isDirectory ? nil : reference.folderURL
            let usesPrimaryScope = reference.url.startAccessingSecurityScopedResource()
            let usesFolderScope = folderURL?.startAccessingSecurityScopedResource() ?? false
            let lease = LocalSecurityScopeLease(
                sourceID: sourceID,
                url: reference.url,
                usesPrimaryScope: usesPrimaryScope,
                folderURL: folderURL,
                usesFolderScope: usesFolderScope
            )
            LocalFileSourceVolumeRegistry.shared.registerLease(lease)
            return LocalReferenceRoot(
                virtualPathComponent: reference.virtualPathComponent,
                url: reference.url,
                isDirectory: reference.isDirectory,
                usesSecurityScope: usesPrimaryScope,
                folderURL: folderURL,
                folderUsesSecurityScope: usesFolderScope,
                scopeLease: lease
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
        for root in referenceRoots {
            root.scopeLease?.revokeImmediately()
        }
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
        for root in referenceRoots where root.scopeLease == nil {
            if root.usesSecurityScope {
                root.url.stopAccessingSecurityScopedResource()
            }
            if root.folderUsesSecurityScope {
                root.folderURL?.stopAccessingSecurityScopedResource()
            }
        }
        referenceRoots.removeAll()
        cachedPathResolver = nil
    }

    func referenceRootIsReachable(_ root: LocalReferenceRoot) -> Bool {
        if FileManager.default.fileExists(atPath: root.url.path) { return true }
        if !root.isDirectory && UbiquitousPlaybackFile.isEvictedPlaceholder(root.url) { return true }
        return false
    }

    /// 磁盘正在推出,授权已经放掉,还不知道推不推得出去。这时不能退回去读 `basePath`:
    /// 由几个文件夹并成的源会读到别处去,扫描会以为歌都没了。
    var isReleasedForUnmount: Bool {
        referenceState.wasReleasedForUnmount && !referenceState.hasResolved && referenceRoots.isEmpty
    }

    /// 推出被拒绝时系统不发通知。等到有结果(盘没了,或者过了那段时间盘还在)再往下走:
    /// 盘还在,下一首照样放得出来;盘没了,和平常一样报「连不上」。
    func waitForUnmountOutcome() async throws {
        while isReleasedForUnmount {
            try await Task.sleep(for: .milliseconds(200))
            resolveReferenceRootsIfNeeded(checkReachability: true)
        }
    }

    func restorePendingRewritesIfNeeded() async {
        guard !hasCheckedPendingRewrites else { return }
        // 上次原地改写失败、放回也没成的文件:这个源一被用到就先试着放回。
        hasCheckedPendingRewrites = true
        await Self.restorePendingRewrites(sourceID: sourceID, candidateRoots: rewriteCandidateRoots)
    }

    func localURLResolvingRemountIfNeeded(for path: String) async throws -> URL {
        resolveReferenceRootsIfNeeded()
        try await waitForUnmountOutcome()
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
