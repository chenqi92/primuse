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
    case unmounted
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

    private static let maximumRetainedEntries = 64

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var entries: [Entry] = []
    private var observers: [NSObjectProtocol] = []

    init(observeSystemEvents: Bool = true) {
        guard observeSystemEvents else { return }
        #if os(macOS)
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
        ]
        observers = names.map { name in
            workspaceCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                self?.recordVolumeEvent(volumeURL: volumeURL)
            }
        }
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
        lock.withLock {
            generation &+= 1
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
        let unmountToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { note in
            let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            Task { @MainActor in onVolumeChange(.unmounted, volumeURL) }
        }
        workspaceTokens = [mountToken, unmountToken]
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
        guard isPresenting else { return }
        let volumePath = volumeURL.map(LocalVolumeEventLog.normalizedPath(for:))
        switch kind {
        case .mounted:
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

        case .unmounted:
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
        }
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
