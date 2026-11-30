#if os(iOS) || os(macOS)
import Foundation
#if os(macOS)
import AppKit
#endif

extension Notification.Name {
    static let primuseLocalReferenceDidRecover = Notification.Name("primuseLocalReferenceDidRecover")
}

#if os(macOS)
/// Tracks macOS volume mount and unmount events so cached `LocalFileSource`
/// connectors re-resolve security-scoped bookmarks only when a volume event
/// could affect their own roots, leaving unrelated mounted drives untouched.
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

    init(observeWorkspace: Bool = true) {
        guard observeWorkspace else { return }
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
    }

    deinit {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in observers {
            workspaceCenter.removeObserver(observer)
        }
    }

    var currentGeneration: UInt64 {
        lock.withLock { generation }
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
            let delta = generation &- previousGeneration
            if delta > UInt64(entries.count) {
                return (generation, true, [])
            }
            let recent = entries.filter { $0.generation > previousGeneration }
            return (generation, false, recent)
        }
        guard snapshot.generation != previousGeneration else {
            return (previousGeneration, false)
        }
        if snapshot.missedHistory {
            return (snapshot.generation, true)
        }
        let normalizedRoots = rootPaths.map { Self.normalizedPath(for: URL(fileURLWithPath: $0)) }
        let affected = snapshot.recent.contains { entry in
            guard !entry.volumePath.isEmpty else { return true }
            return normalizedRoots.contains { Self.path($0, isInsideVolume: entry.volumePath) }
        }
        return (snapshot.generation, affected)
    }

    static func normalizedPath(for url: URL) -> String {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
            .precomposedStringWithCanonicalMapping
        if resolved.count > 1, resolved.hasSuffix("/") {
            return String(resolved.dropLast())
        }
        return resolved
    }

    static func path(_ candidate: String, isInsideVolume volumePath: String) -> Bool {
        if volumePath == "/" { return candidate.hasPrefix("/") }
        return candidate == volumePath || candidate.hasPrefix(volumePath + "/")
    }
}
#endif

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
        onVolumeChange: @escaping @MainActor () -> Void,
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
        let names: [Notification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
        ]
        workspaceTokens = names.map { name in
            workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in onVolumeChange() }
            }
        }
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

extension LocalReferenceRefreshService {
    func reconcileAfterReferenceRecovery(sourceID: String) {
        guard isPresenting, pendingPresenterSourceIDs.contains(sourceID) else { return }
        reconcilePresenters()
    }
}
#endif
