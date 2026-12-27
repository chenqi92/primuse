#if os(iOS) || os(macOS)
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension Notification.Name {
    static let primuseLocalReferenceDidRecover = Notification.Name("primuseLocalReferenceDidRecover")
}

enum LocalVolumeNotificationKind: Sendable, Equatable {
    case mounted
    case willUnmount
    case unmounted
    case woke
}

/// Tracks active `LocalFileSource` actors weakly so macOS `willUnmountNotification`
/// and `didUnmountNotification` can immediately release held security-scoped
/// reference roots and let Finder safely eject external volumes.
final class LocalFileSourceVolumeRegistry: @unchecked Sendable {
    static let shared = LocalFileSourceVolumeRegistry()

    private struct WeakBox {
        weak var source: LocalFileSource?
    }

    private struct WeakLeaseBox {
        weak var lease: LocalSecurityScopeLease?
    }

    private let lock = NSLock()
    private var entries: [WeakBox] = []
    private var leases: [WeakLeaseBox] = []

    init() {}

    func register(_ source: LocalFileSource) {
        let targetID = ObjectIdentifier(source)
        lock.withLock {
            entries.removeAll { $0.source == nil }
            guard !entries.contains(where: { $0.source.map(ObjectIdentifier.init) == targetID }) else { return }
            entries.append(WeakBox(source: source))
        }
    }

    func registerLease(_ lease: LocalSecurityScopeLease) {
        let targetID = ObjectIdentifier(lease)
        lock.withLock {
            leases.removeAll { $0.lease == nil }
            guard !leases.contains(where: { $0.lease.map(ObjectIdentifier.init) == targetID }) else { return }
            leases.append(WeakLeaseBox(lease: lease))
        }
    }

    func activeSourceIDsMatchingVolume(_ volumePath: String?) -> Set<String> {
        let activeLeases: [LocalSecurityScopeLease] = lock.withLock {
            leases.removeAll { $0.lease == nil }
            return leases.compactMap(\.lease)
        }
        var matched: Set<String> = []
        for lease in activeLeases where lease.matchesVolumePath(volumePath) {
            matched.insert(lease.sourceID)
        }
        return matched
    }

    @discardableResult
    func releaseAffectedSourcesSynchronously(forVolumeURL volumeURL: URL?) -> Int {
        let volumePath = volumeURL.map(LocalVolumeEventLog.normalizedPath(for:))
        let activeLeases: [LocalSecurityScopeLease] = lock.withLock {
            leases.removeAll { $0.lease == nil }
            return leases.compactMap(\.lease)
        }
        var revoked = 0
        for lease in activeLeases where lease.matchesVolumePath(volumePath) {
            if lease.revokeImmediately() {
                revoked += 1
            }
        }
        return revoked
    }

    @discardableResult
    func releaseAffectedSources(forVolumeURL volumeURL: URL?) -> Task<Void, Never> {
        _ = releaseAffectedSourcesSynchronously(forVolumeURL: volumeURL)
        return Task(priority: .userInitiated) { [self] in
            _ = await self.releaseAffectedSourcesAndWait(forVolumeURL: volumeURL)
        }
    }

    @discardableResult
    func releaseAffectedSourcesAndWait(forVolumeURL volumeURL: URL?) async -> Int {
        let volumePath = volumeURL.map(LocalVolumeEventLog.normalizedPath(for:))
        let snapshot: [LocalFileSource] = lock.withLock {
            entries.removeAll { $0.source == nil }
            return entries.compactMap(\.source)
        }
        var released = 0
        for source in snapshot {
            if await source.releaseReferenceRootsIfAffected(byVolumePath: volumePath) {
                released += 1
            }
        }
        return released
    }
}

/// Tracks volume mount/unmount events on macOS and foreground returns on iOS so
/// cached `LocalFileSource` connectors invalidate negative bookmark caches when
/// an external drive may have appeared while leaving unrelated healthy drives
/// untouched.
final class LocalVolumeEventLog: @unchecked Sendable {
    static let shared = LocalVolumeEventLog()

    private struct Entry {
        let generation: UInt64
        let volumePath: String
    }

    static let unmountSuppressionWindowNanoseconds: UInt64 = 15_000_000_000
    private static let maximumRetainedEntries = 64

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var entries: [Entry] = []
    private var unmountingVolumes: [String: UInt64] = [:]
    private var observers: [NSObjectProtocol] = []

    init(observeSystemEvents: Bool = true) {
        guard observeSystemEvents else { return }
        #if os(macOS)
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let mountObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            self?.endVolumeUnmount(volumeURL: volumeURL)
            self?.recordVolumeEvent(volumeURL: volumeURL)
        }
        let willUnmountObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willUnmountNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            self?.beginVolumeUnmount(volumeURL: volumeURL)
            LocalFileSourceVolumeRegistry.shared.releaseAffectedSources(forVolumeURL: volumeURL)
        }
        let didUnmountObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            self?.endVolumeUnmount(volumeURL: volumeURL)
            self?.recordVolumeEvent(volumeURL: volumeURL)
            LocalFileSourceVolumeRegistry.shared.releaseAffectedSources(forVolumeURL: volumeURL)
        }
        let wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.recordSystemWake()
        }
        observers = [mountObserver, willUnmountObserver, didUnmountObserver, wakeObserver]
        #elseif os(iOS)
        let defaultCenter = NotificationCenter.default
        observers = [
            defaultCenter.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.recordForegroundReturn()
            },
        ]
        #endif
    }

    deinit {
        #if os(macOS)
        let center = NSWorkspace.shared.notificationCenter
        #else
        let center = NotificationCenter.default
        #endif
        for observer in observers {
            center.removeObserver(observer)
        }
    }

    var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    func recordForegroundReturn() {
        recordVolumeEvent(volumeURL: nil)
    }

    func recordSystemWake() {
        lock.withLock {
            unmountingVolumes.removeAll()
        }
        recordVolumeEvent(volumeURL: nil)
    }

    func beginVolumeUnmount(
        volumeURL: URL?,
        nowUptime: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let normalized = volumeURL.map(Self.normalizedPath(for:)) ?? ""
        lock.withLock {
            generation &+= 1
            entries.append(Entry(generation: generation, volumePath: normalized))
            if entries.count > Self.maximumRetainedEntries {
                entries.removeFirst(entries.count - Self.maximumRetainedEntries)
            }
            if !normalized.isEmpty {
                unmountingVolumes[normalized] = nowUptime
            }
        }
    }

    func endVolumeUnmount(volumeURL: URL?) {
        let normalized = volumeURL.map(Self.normalizedPath(for:)) ?? ""
        lock.withLock {
            if normalized.isEmpty {
                unmountingVolumes.removeAll()
            } else {
                unmountingVolumes.removeValue(forKey: normalized)
            }
        }
    }

    func isVolumeUnmounting(
        forRootPaths rootPaths: [String],
        nowUptime: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        guard !rootPaths.isEmpty else { return false }
        let activeVolumes: [String] = lock.withLock {
            guard !unmountingVolumes.isEmpty else { return [] }
            unmountingVolumes = unmountingVolumes.filter { _, started in
                nowUptime < started || (nowUptime &- started) < Self.unmountSuppressionWindowNanoseconds
            }
            return Array(unmountingVolumes.keys)
        }
        guard !activeVolumes.isEmpty else { return false }
        let normalizedRoots = rootPaths.map { Self.normalizedPath(for: URL(fileURLWithPath: $0)) }
        return activeVolumes.contains { volumePath in
            normalizedRoots.contains { Self.path($0, isInsideVolume: volumePath) }
        }
    }

    func recordVolumeEvent(volumeURL: URL?) {
        let normalized = volumeURL.map(Self.normalizedPath(for:)) ?? ""
        lock.withLock {
            generation &+= 1
            entries.append(Entry(generation: generation, volumePath: normalized))
            if entries.count > Self.maximumRetainedEntries {
                entries.removeFirst(entries.count - Self.maximumRetainedEntries)
            }
        }
    }

    func checkForAffectedVolume(
        since previousGeneration: UInt64,
        rootPaths: [String]
    ) -> (generation: UInt64, affected: Bool) {
        let snapshot: (generation: UInt64, missedHistory: Bool, recent: [Entry]) = lock.withLock {
            guard generation != previousGeneration else {
                return (generation, false, [])
            }
            let recent = entries.filter { $0.generation > previousGeneration }
            let delta = generation &- previousGeneration
            if delta > UInt64(entries.count) && !entries.isEmpty {
                return (generation, true, [])
            }
            return (generation, false, recent)
        }
        guard snapshot.generation != previousGeneration else {
            return (previousGeneration, false)
        }
        if snapshot.missedHistory {
            return (snapshot.generation, true)
        }
        guard !snapshot.recent.isEmpty else {
            return (snapshot.generation, false)
        }
        let normalizedRoots = rootPaths.map { Self.normalizedPath(for: URL(fileURLWithPath: $0)) }
        let affected = snapshot.recent.contains { entry in
            guard !entry.volumePath.isEmpty else { return true }
            return normalizedRoots.contains { Self.path($0, isInsideVolume: entry.volumePath) }
        }
        return (snapshot.generation, affected)
    }

    /// Pure lexical normalization without filesystem syscalls so volume
    /// notification handlers can match paths on the main actor even when a
    /// target volume has just unmounted or stalled.
    static func normalizedPath(for url: URL) -> String {
        var resolved = url.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        if resolved.count > 1, resolved.hasSuffix("/") {
            resolved.removeLast()
        }
        #if os(macOS) || os(iOS)
        for prefix in ["/private/var", "/private/tmp", "/private/etc"] {
            if resolved == prefix {
                resolved = String(resolved.dropFirst("/private".count))
                break
            }
            if resolved.hasPrefix(prefix + "/") {
                resolved = String(resolved.dropFirst("/private".count))
                break
            }
        }
        #endif
        return resolved
    }

    static func path(_ candidate: String, isInsideVolume volumePath: String) -> Bool {
        if volumePath == "/" { return candidate.hasPrefix("/") }
        return candidate == volumePath || candidate.hasPrefix(volumePath + "/")
    }
}

/// Bridges volume mount/unmount and late local-reference recovery notifications
/// into `LocalReferenceRefreshService`, ensuring each token is removed from the
/// exact notification center it was registered on.
final class LocalReferenceVolumeObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var defaultTokens: [NSObjectProtocol] = []
    #if os(macOS)
    private var workspaceTokens: [NSObjectProtocol] = []
    #endif

    init(
        onVolumeChange: @escaping @MainActor (LocalVolumeNotificationKind, URL?) -> Void,
        onReferenceRecovered: @escaping @MainActor (String) -> Void
    ) {
        let defaultCenter = NotificationCenter.default
        let recoverToken = defaultCenter.addObserver(
            forName: .primuseLocalReferenceDidRecover,
            object: nil,
            queue: .main
        ) { note in
            guard let sourceID = note.userInfo?["sourceID"] as? String else { return }
            Task { @MainActor in onReferenceRecovered(sourceID) }
        }
        defaultTokens = [recoverToken]

        #if os(macOS)
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let mountToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { note in
            let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            Task { @MainActor in onVolumeChange(.mounted, volumeURL) }
        }
        let willUnmountToken = workspaceCenter.addObserver(
            forName: NSWorkspace.willUnmountNotification,
            object: nil,
            queue: .main
        ) { note in
            let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            MainActor.assumeIsolated { onVolumeChange(.willUnmount, volumeURL) }
        }
        let unmountToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { note in
            let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            Task { @MainActor in onVolumeChange(.unmounted, volumeURL) }
        }
        let wakeToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in onVolumeChange(.woke, nil) }
        }
        workspaceTokens = [mountToken, willUnmountToken, unmountToken, wakeToken]
        #else
        _ = onVolumeChange
        #endif
    }

    func stop() {
        let (defaultSnapshot, workspaceSnapshot): ([NSObjectProtocol], [NSObjectProtocol]) = lock.withLock {
            let d = defaultTokens
            defaultTokens.removeAll()
            #if os(macOS)
            let w = workspaceTokens
            workspaceTokens.removeAll()
            return (d, w)
            #else
            return (d, [])
            #endif
        }
        let defaultCenter = NotificationCenter.default
        for token in defaultSnapshot {
            defaultCenter.removeObserver(token)
        }
        #if os(macOS)
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceSnapshot {
            workspaceCenter.removeObserver(token)
        }
        #else
        _ = workspaceSnapshot
        #endif
    }

    deinit {
        stop()
    }
}

actor LocalReferenceResolutionWorker {
    func resolve(_ sourceIDs: Set<String>, fallbackRoots: [String: URL]) -> [String: [LocalBookmarkStore.ResolvedReference]] {
        var result: [String: [LocalBookmarkStore.ResolvedReference]] = [:]
        for sourceID in sourceIDs.sorted() {
            if let references = LocalBookmarkStore.resolveReferences(sourceID: sourceID, refreshStaleBookmarks: false),
               !references.isEmpty {
                result[sourceID] = references
            } else if !LocalBookmarkStore.hasReferences(sourceID: sourceID), let root = fallbackRoots[sourceID] {
                result[sourceID] = [.init(virtualPathComponent: nil, url: root, isDirectory: true)]
            }
        }
        return result
    }
}

/// 一块正在推出的磁盘让哪些源停了下来。推出被拒绝,或者盘又插回来时,照着接回去。
struct LocalUnmountPause {
    var sourceIDs: Set<String> = []
    /// 停下时正在扫描的源。
    var scanIDs: Set<String> = []
    var check: Task<Void, Never>?
}

extension LocalReferenceResolutionWorker {
    struct PresenterProbe: Sendable {
        let sourceID: String
        let url: URL
        let isDirectory: Bool
    }

    nonisolated static func hasUnreachableProbe(
        _ probes: [PresenterProbe],
        isReachable: (PresenterProbe) -> Bool = defaultProbeReachable
    ) -> Bool {
        probes.contains { !isReachable($0) }
    }

    nonisolated static func defaultProbeReachable(_ probe: PresenterProbe) -> Bool {
        let fileManager = FileManager()
        if fileManager.fileExists(atPath: probe.url.path) { return true }
        return !probe.isDirectory && UbiquitousPlaybackFile.isEvictedPlaceholder(probe.url)
    }
}

extension LocalReferenceRefreshService {
    private struct PresenterSignature: Equatable {
        let virtualPathComponent: String?
        let standardizedPath: String
        let isDirectory: Bool
    }

    func handleVolumeChange(kind: LocalVolumeNotificationKind, volumeURL: URL?) {
        let volumePath = volumeURL.map(LocalVolumeEventLog.normalizedPath(for:))
        if kind == .willUnmount {
            LocalVolumeEventLog.shared.beginVolumeUnmount(volumeURL: volumeURL)
            let allAffectedLocalIDs = allLocalSourceIDsMatchingVolume(volumePath)
            // 停下来是为了让磁盘推得出去,不是用户按了暂停:进度照常留着,盘还在或者插回来就接着扫。
            let scanning = allAffectedLocalIDs.filter { scanService.activeTasks[$0] != nil }
            for sourceID in scanning { scanService.cancelScan(for: sourceID) }
            if isPresenting {
                let matchedVolume = sourceIDsMatchingVolume(volumePath).union(allAffectedLocalIDs)
                pauseForUnmount(volumePath ?? "", volumeURL: volumeURL, sourceIDs: matchedVolume, scanIDs: scanning)
                if !matchedVolume.isEmpty {
                    presenterRevision &+= 1
                    pendingReconcileSourceIDs.subtract(matchedVolume)
                    pendingForceReplaceSourceIDs.subtract(matchedVolume)
                    for sourceID in matchedVolume {
                        refreshTasks.removeValue(forKey: sourceID)?.cancel()
                        let unfinished = processingChanges.removeValue(forKey: sourceID)
                        unregisterPresenters(for: sourceID)
                        // 处理到一半的变动先记着,监听接回来时再处理。
                        if let unfinished { enqueue(unfinished, sourceID: sourceID, via: .retry) }
                    }
                }
            }
            LocalFileSourceVolumeRegistry.shared.releaseAffectedSources(forVolumeURL: volumeURL)
            return
        }
        if kind == .woke {
            LocalVolumeEventLog.shared.recordSystemWake()
        }
        guard isPresenting else { return }
        switch kind {
        case .mounted:
            LocalVolumeEventLog.shared.endVolumeUnmount(volumeURL: volumeURL)
            if let pause = unmountPauses.removeValue(forKey: volumePath ?? "") {
                pause.check?.cancel()
                resumeScans(pause.scanIDs)
            }
            var missing: Set<String> = []
            var remounted: Set<String> = []
            var probes: [LocalReferenceResolutionWorker.PresenterProbe] = []
            for sourceID in pendingPresenterSourceIDs {
                if !hasRegisteredPresenters(for: sourceID) {
                    missing.insert(sourceID)
                } else if let volumePath, !volumePath.isEmpty {
                    if sourceResidesOnVolume(sourceID, volumePath: volumePath) {
                        remounted.insert(sourceID)
                    } else {
                        appendPresenterProbes(for: sourceID, into: &probes)
                    }
                } else {
                    remounted.insert(sourceID)
                }
            }
            let targets = missing.union(remounted)
            if !targets.isEmpty {
                reconcileSpecificSources(targets, forceReplace: remounted)
            }
            if !probes.isEmpty {
                probeUnreachablePresentersOffMain(probes, teardownBeforeReconcile: false)
            }

        case .willUnmount:
            break

        case .unmounted:
            LocalVolumeEventLog.shared.endVolumeUnmount(volumeURL: volumeURL)
            unmountPauses[volumePath ?? ""]?.check?.cancel()
            LocalFileSourceVolumeRegistry.shared.releaseAffectedSources(forVolumeURL: volumeURL)
            var matchedVolume: Set<String> = []
            var probes: [LocalReferenceResolutionWorker.PresenterProbe] = []
            for (sourceID, presenters) in presentersBySourceID {
                let matchesVolume: Bool = {
                    guard let volumePath, !volumePath.isEmpty else { return true }
                    return presenters.contains { presenter in
                        guard let url = presenter.presentedItemURL else { return true }
                        return LocalVolumeEventLog.path(
                            LocalVolumeEventLog.normalizedPath(for: url),
                            isInsideVolume: volumePath
                        )
                    }
                }()
                if matchesVolume {
                    matchedVolume.insert(sourceID)
                } else {
                    appendPresenterProbes(for: sourceID, into: &probes)
                }
            }
            if !matchedVolume.isEmpty {
                tearDownAndReconcileUnmounted(matchedVolume)
            }
            if !probes.isEmpty {
                probeUnreachablePresentersOffMain(probes, teardownBeforeReconcile: true)
            }

        case .woke:
            var missing: Set<String> = []
            var probes: [LocalReferenceResolutionWorker.PresenterProbe] = []
            for sourceID in pendingPresenterSourceIDs {
                if !hasRegisteredPresenters(for: sourceID) {
                    missing.insert(sourceID)
                } else {
                    appendPresenterProbes(for: sourceID, into: &probes)
                }
            }
            if !missing.isEmpty {
                reconcileSpecificSources(missing, forceReplace: [])
            }
            if !probes.isEmpty {
                probeUnreachablePresentersOffMain(probes, teardownBeforeReconcile: true)
            }
        }
    }

    /// 推出被拒绝(还有 App 开着盘上的文件)时系统不再发任何通知:盘还在,监听和扫描却已经停了。
    /// 过了这段时间盘还在,就都接回来;真的推出了,等它插回来(`.mounted`)再接。
    private func pauseForUnmount(_ volumePath: String, volumeURL: URL?, sourceIDs: Set<String>, scanIDs: Set<String>) {
        var pause = unmountPauses[volumePath] ?? LocalUnmountPause()
        pause.sourceIDs.formUnion(sourceIDs)
        pause.scanIDs.formUnion(scanIDs)
        pause.check?.cancel()
        let delay = refusedUnmountCheckDelay
        pause.check = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let isStillMounted = await Task.detached(priority: .utility) {
                volumePath.isEmpty || FileManager.default.fileExists(atPath: volumePath)
            }.value
            guard !Task.isCancelled, isStillMounted, let self,
                  let pause = unmountPauses.removeValue(forKey: volumePath) else { return }
            plog("LocalFileWatch volume still mounted after an unmount request, watching again sources=\(pause.sourceIDs.count)")
            LocalVolumeEventLog.shared.endVolumeUnmount(volumeURL: volumeURL)
            reconcileSpecificSources(pause.sourceIDs.filter { !self.hasRegisteredPresenters(for: $0) }, forceReplace: [])
            resumeScans(pause.scanIDs)
        }
        unmountPauses[volumePath] = pause
    }

    private func resumeScans(_ sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        scanService.resumePendingScans(
            of: sourceIDs, sourceManager: sourceManager, library: library, sourceStore: sourcesStore, scraperService: scraperService
        )
    }

    private func allLocalSourceIDsMatchingVolume(_ volumePath: String?) -> Set<String> {
        var matched = LocalFileSourceVolumeRegistry.shared.activeSourceIDsMatchingVolume(volumePath)
        for source in sourcesStore.sources where source.type == .local {
            guard let volumePath, !volumePath.isEmpty else {
                matched.insert(source.id)
                continue
            }
            if sourceResidesOnVolume(source.id, volumePath: volumePath) {
                matched.insert(source.id)
                continue
            }
            let storedPaths = LocalBookmarkStore.lastKnownReferencePaths(sourceID: source.id)
            if storedPaths.contains(where: {
                LocalVolumeEventLog.path(
                    LocalVolumeEventLog.normalizedPath(for: URL(fileURLWithPath: $0)),
                    isInsideVolume: volumePath
                )
            }) {
                matched.insert(source.id)
            }
        }
        return matched
    }

    private func sourceIDsMatchingVolume(_ volumePath: String?) -> Set<String> {
        var matched: Set<String> = []
        for (sourceID, presenters) in presentersBySourceID {
            let matches: Bool = {
                guard let volumePath, !volumePath.isEmpty else { return true }
                return presenters.contains { presenter in
                    guard let url = presenter.presentedItemURL else { return true }
                    return LocalVolumeEventLog.path(
                        LocalVolumeEventLog.normalizedPath(for: url),
                        isInsideVolume: volumePath
                    )
                }
            }()
            if matches { matched.insert(sourceID) }
        }
        return matched
    }

    private func tearDownAndReconcileUnmounted(_ affected: Set<String>) {
        for sourceID in affected {
            unregisterPresenters(for: sourceID)
        }
        let stillMonitored = affected.intersection(pendingPresenterSourceIDs)
        if !stillMonitored.isEmpty {
            reconcileSpecificSources(stillMonitored, forceReplace: [])
        }
    }

    private func appendPresenterProbes(
        for sourceID: String,
        into probes: inout [LocalReferenceResolutionWorker.PresenterProbe]
    ) {
        guard let presenters = presentersBySourceID[sourceID] else { return }
        for presenter in presenters {
            guard let url = presenter.presentedItemURL else { continue }
            probes.append(.init(
                sourceID: sourceID,
                url: url,
                isDirectory: presenter.reference.isDirectory
            ))
        }
    }

    private func probeUnreachablePresentersOffMain(
        _ probes: [LocalReferenceResolutionWorker.PresenterProbe],
        teardownBeforeReconcile: Bool
    ) {
        let probesBySource = Dictionary(grouping: probes, by: \.sourceID)
        for (sourceID, sourceProbes) in probesBySource {
            Task { @MainActor [weak self] in
                let unreachable = await Task.detached(priority: .utility) {
                    LocalReferenceResolutionWorker.hasUnreachableProbe(sourceProbes)
                }.value
                guard unreachable, let self, self.isPresenting else { return }
                if teardownBeforeReconcile {
                    self.tearDownAndReconcileUnmounted([sourceID])
                } else if self.pendingPresenterSourceIDs.contains(sourceID) {
                    self.reconcileSpecificSources([sourceID], forceReplace: [])
                }
            }
        }
    }

    func reconcileAfterReferenceRecovery(sourceID: String) {
        guard isPresenting, pendingPresenterSourceIDs.contains(sourceID) else { return }
        reconcileSpecificSources([sourceID], forceReplace: hasRegisteredPresenters(for: sourceID) ? [sourceID] : [])
    }

    func reconcileSpecificSources(_ sourceIDs: Set<String>, forceReplace: Set<String>) {
        guard isPresenting, !sourceIDs.isEmpty else { return }
        presenterRevision &+= 1
        pendingReconcileSourceIDs.formUnion(sourceIDs)
        pendingForceReplaceSourceIDs.formUnion(forceReplace)
        startPresenterReconciliationIfNeeded()
    }

    func startPresenterReconciliationIfNeeded() {
        guard presenterReconciliationTask == nil else { return }
        presenterReconciliationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { presenterReconciliationTask = nil }
            // Coalesce changes while a single off-main resolution is in flight.
            // Healthy sources outside the targeted set keep their presenters
            // and FSEventStreams intact without a drop window.
            while isPresenting {
                let revision = presenterRevision
                let isFull = pendingReconcileAll
                let targets: Set<String> = isFull
                    ? pendingPresenterSourceIDs
                    : pendingReconcileSourceIDs.intersection(pendingPresenterSourceIDs)
                let forceReplace = pendingForceReplaceSourceIDs.intersection(targets)
                pendingReconcileAll = false
                pendingReconcileSourceIDs.removeAll()
                pendingForceReplaceSourceIDs.removeAll()

                if isFull {
                    for staleID in Set(presentersBySourceID.keys).subtracting(pendingPresenterSourceIDs) {
                        unregisterPresenters(for: staleID)
                    }
                }
                guard !targets.isEmpty else {
                    if checksIndividualFilesAfterRegistration {
                        checksIndividualFilesAfterRegistration = false
                        checkIndividuallyAddedFiles(force: true)
                    }
                    return
                }
                let referencesBySource = await resolutionWorker.resolve(targets, fallbackRoots: fallbackRoots)
                guard isPresenting else { return }
                if revision != presenterRevision {
                    if isFull { pendingReconcileAll = true } else { pendingReconcileSourceIDs.formUnion(targets) }
                    pendingForceReplaceSourceIDs.formUnion(forceReplace)
                    continue
                }
                for sourceID in targets {
                    let references = referencesBySource[sourceID] ?? []
                    installPresenters(
                        for: sourceID,
                        references: references,
                        forceReplace: forceReplace.contains(sourceID)
                    )
                }
                if checksIndividualFilesAfterRegistration {
                    checksIndividualFilesAfterRegistration = false
                    checkIndividuallyAddedFiles(force: true)
                }
                return
            }
        }
    }

    func unregisterPresenters(for sourceID: String) {
        #if os(macOS)
        eventStreams[sourceID] = nil
        #endif
        for presenter in presentersBySourceID.removeValue(forKey: sourceID) ?? [] {
            presenter.releaseSecurityScope()
            NSFileCoordinator.removeFilePresenter(presenter)
        }
        individualFilePaths[sourceID] = nil
    }

    func installPresenters(
        for sourceID: String,
        references: [LocalBookmarkStore.ResolvedReference],
        forceReplace: Bool = false
    ) {
        if !forceReplace,
           !references.isEmpty,
           hasRegisteredPresenters(for: sourceID),
           presenterSignature(for: sourceID) == Self.referenceSignature(references) {
            schedulePending(sourceID)
            return
        }
        unregisterPresenters(for: sourceID)
        guard !references.isEmpty else { return }
        let changed: @Sendable (LocalReferenceChange) -> Void = { [weak self] change in
            Task { @MainActor in self?.enqueue([change], sourceID: sourceID, via: .presenter) }
        }
        presentersBySourceID[sourceID] = references.map { reference in
            let presenter = LocalReferenceFilePresenter(reference: reference, onChange: changed)
            NSFileCoordinator.addFilePresenter(presenter)
            return presenter
        }
        individualFilePaths[sourceID] = references.filter { !$0.isDirectory }
            .compactMap { $0.sourcePath(forRelative: "") }
        #if os(macOS)
        let label = "source=\(sourceID.prefix(8))"
        let stream = MacLocalReferenceEvents(references: references, label: label) { [weak self] changes in
            Task { @MainActor in self?.enqueue(changes, sourceID: sourceID, via: .fileEvents) }
        }
        eventStreams[sourceID] = stream
        let folders = references.filter(\.isDirectory).count
        plog("LocalFileWatch stream \(label) folders=\(folders) files=\(references.count - folders) started=\(stream != nil)")
        #endif
        schedulePending(sourceID)
    }

    func hasRegisteredPresenters(for sourceID: String) -> Bool {
        guard let presenters = presentersBySourceID[sourceID], !presenters.isEmpty else { return false }
        #if os(macOS)
        guard eventStreams[sourceID] != nil else { return false }
        #endif
        return true
    }

    private func sourceResidesOnVolume(_ sourceID: String, volumePath: String) -> Bool {
        if let presenters = presentersBySourceID[sourceID],
           presenters.contains(where: { presenter in
               guard let url = presenter.presentedItemURL else { return false }
               return LocalVolumeEventLog.path(
                   LocalVolumeEventLog.normalizedPath(for: url),
                   isInsideVolume: volumePath
               )
           }) {
            return true
        }
        if let basePath = sourcesStore.sources.first(where: { $0.id == sourceID })?.basePath,
           basePath.hasPrefix("/") {
            return LocalVolumeEventLog.path(
                LocalVolumeEventLog.normalizedPath(for: URL(fileURLWithPath: basePath)),
                isInsideVolume: volumePath
            )
        }
        return false
    }

    private func presenterSignature(for sourceID: String) -> [PresenterSignature] {
        (presentersBySourceID[sourceID] ?? []).map { presenter in
            PresenterSignature(
                virtualPathComponent: presenter.reference.virtualPathComponent,
                standardizedPath: presenter.presentedItemURL?.standardizedFileURL.path ?? "",
                isDirectory: presenter.reference.isDirectory
            )
        }
    }

    private static func referenceSignature(
        _ references: [LocalBookmarkStore.ResolvedReference]
    ) -> [PresenterSignature] {
        references.map { ref in
            PresenterSignature(
                virtualPathComponent: ref.virtualPathComponent,
                standardizedPath: ref.url.standardizedFileURL.path,
                isDirectory: ref.isDirectory
            )
        }
    }
}
#endif
