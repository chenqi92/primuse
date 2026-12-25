#if os(macOS)
import AppKit
import Foundation
import PrimuseKit

/// Observes `NSWorkspace.willUnmountNotification` and `didUnmountNotification` on
/// `NSWorkspace.shared.notificationCenter` and runs teardown synchronously on the
/// main actor when posted on the main thread so open audio file descriptors are
/// closed before `diskarbitrationd` / `unmount(2)` checks the target volume.
final class MacPlaybackVolumeUnmountObserver: @unchecked Sendable {
    private let tokens: [NSObjectProtocol]

    init(onUnmount: @escaping @MainActor (URL?, Bool) -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        let deliver: @Sendable (Notification, Bool) -> Void = { note, isDidUnmount in
            let volumeURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    onUnmount(volumeURL, isDidUnmount)
                }
            } else {
                Task { @MainActor in
                    onUnmount(volumeURL, isDidUnmount)
                }
            }
        }
        let willToken = center.addObserver(
            forName: NSWorkspace.willUnmountNotification,
            object: nil,
            queue: nil
        ) { note in
            deliver(note, false)
        }
        let didToken = center.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: nil
        ) { note in
            deliver(note, true)
        }
        tokens = [willToken, didToken]
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for token in tokens {
            center.removeObserver(token)
        }
    }
}

extension AudioPlayerService {
    func configureMacVolumeUnmountObserver() {
        macVolumeUnmountObserver = MacPlaybackVolumeUnmountObserver { [weak self] volumeURL, isDidUnmount in
            self?.handleMacVolumeUnmount(volumeURL: volumeURL, isDidUnmount: isDidUnmount)
        }
    }

    /// Immediately tears down any prepared-start, gapless, crossfade, paused, or
    /// active playback pipeline holding open POSIX file descriptors on `volumeURL`.
    func handleMacVolumeUnmount(volumeURL: URL?, isDidUnmount: Bool) {
        guard let volumeURL else { return }
        let volumePath = Self.normalizedMacVolumePath(for: volumeURL)
        guard !volumePath.isEmpty, volumePath != "/" else { return }
        let reason = isDidUnmount ? "volume-did-unmount" : "volume-will-unmount"

        if let prepared = preparedStart,
           Self.songOrURLResidesOnMacVolume(song: prepared.song, url: prepared.url, volumePath: volumePath) {
            discardPreparedStart(reason: reason)
        } else if preparedStartTask != nil,
                  Self.songOrURLResidesOnMacVolume(
                      song: nextQueueEntryInQueue()?.song,
                      url: nil,
                      volumePath: volumePath
                  ) {
            discardPreparedStart(reason: reason)
        }

        let gaplessPrepared = gaplessPreparationTransition?.prepared
        let gaplessMatches = (gaplessPrepared != nil && Self.songOrURLResidesOnMacVolume(
            song: gaplessPrepared?.song,
            url: gaplessPrepared?.url,
            volumePath: volumePath
        )) || (gaplessPreparationTask != nil && Self.songOrURLResidesOnMacVolume(
            song: nextQueueEntryInQueue()?.song,
            url: nil,
            volumePath: volumePath
        ))
        if gaplessMatches {
            gaplessPreparationTransition?.shouldCancelPreparation = true
            cancelGaplessTasks()
        }

        let currentMatches = Self.songOrURLResidesOnMacVolume(
            song: currentSong,
            url: activePlaybackURL,
            volumePath: volumePath
        )
        let committedCrossfadeMatches = committedCrossfade.map {
            Self.songOrURLResidesOnMacVolume(song: $0.song, url: $0.url, volumePath: volumePath)
        } == true
        let outgoingCrossfadeMatches = transitionBoundary.outgoingCrossfadeSong.map {
            Self.songOrURLResidesOnMacVolume(song: $0.song, url: nil, volumePath: volumePath)
        } == true
        let pendingCrossfadeMatches = crossfadeStartupTask != nil && Self.songOrURLResidesOnMacVolume(
            song: nextQueueEntryInQueue()?.song,
            url: nil,
            volumePath: volumePath
        )

        if currentMatches || committedCrossfadeMatches {
            plog("⏏️ Releasing playback pipeline for unmounting volume \(volumePath) (\(reason))")
            cancelPausedPipelineExpiration()
            pausedLocalPipeline = nil
            activePlayStartup?.task.cancel()
            activePlayStartup = nil
            activeLocalDecoderCloseHandler?()
            activeLocalDecoderCloseHandler = nil
            if currentSong != nil {
                let preservedTime = currentTime
                suspendPlaybackPreservingSelection(
                    reason: reason,
                    resumeTime: preservedTime
                )
            } else {
                decodingTask?.cancel()
                decodingTask = nil
                cancelCrossfadeAttempt()
                stopMusicVideoPlayback(clearPlayer: true)
                audioEngine.stopPlayback()
            }
            activePlaybackURL = nil
            audioEngine.releaseIdleGraphIfStopped()
        } else if outgoingCrossfadeMatches || pendingCrossfadeMatches {
            cancelCrossfadeAttempt()
        }
    }

    nonisolated static func normalizedMacVolumePath(for url: URL) -> String {
        normalizedMacVolumePath(forPath: url.path)
    }

    nonisolated static func normalizedMacVolumePath(forPath rawPath: String) -> String {
        guard !rawPath.isEmpty else { return "" }
        var normalized = LocalVolumeEventLog.normalizedPath(for: URL(fileURLWithPath: rawPath))
        if normalized == "/private/Volumes" {
            normalized = "/Volumes"
        } else if normalized.hasPrefix("/private/Volumes/") {
            normalized = String(normalized.dropFirst("/private".count))
        }
        return normalized
    }

    nonisolated static func externalMountRootPath(forPath rawPath: String) -> String? {
        let normalized = normalizedMacVolumePath(forPath: rawPath)
        let prefix = "/Volumes/"
        guard normalized.hasPrefix(prefix) else { return nil }
        let remainder = normalized.dropFirst(prefix.count)
        guard let mountName = remainder.split(separator: "/", maxSplits: 1).first,
              !mountName.isEmpty else {
            return nil
        }
        return prefix + String(mountName)
    }

    private nonisolated static let localBookmarksReferencesKeyPrefix = "primuse.localBookmarks.v1."

    private struct StoredLocalReferencePath: Decodable {
        let lastKnownPath: String?
    }

    nonisolated static func storedLocalReferencePaths(
        sourceID: String,
        defaults: UserDefaults = .standard
    ) -> [String] {
        guard !sourceID.isEmpty,
              let data = defaults.data(forKey: localBookmarksReferencesKeyPrefix + sourceID),
              let stored = try? JSONDecoder().decode([StoredLocalReferencePath].self, from: data) else {
            return []
        }
        return stored.compactMap { ref in
            guard let known = ref.lastKnownPath, !known.isEmpty else { return nil }
            return normalizedMacVolumePath(forPath: known)
        }
    }

    nonisolated static func songOrURLResidesOnMacVolume(
        song: Song?,
        url: URL?,
        volumePath: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard !volumePath.isEmpty, volumePath != "/" else { return false }
        if let url, url.isFileURL {
            let candidate = normalizedMacVolumePath(for: url)
            if LocalVolumeEventLog.path(candidate, isInsideVolume: volumePath) {
                return true
            }
        }
        guard let song else { return false }
        if song.filePath.hasPrefix("/") {
            let candidate = normalizedMacVolumePath(forPath: song.filePath)
            if LocalVolumeEventLog.path(candidate, isInsideVolume: volumePath) {
                return true
            }
        }
        if let mvPath = song.mvPath, mvPath.hasPrefix("/") {
            let candidate = normalizedMacVolumePath(forPath: mvPath)
            if LocalVolumeEventLog.path(candidate, isInsideVolume: volumePath) {
                return true
            }
        }
        for rootPath in storedLocalReferencePaths(sourceID: song.sourceID, defaults: defaults) {
            if LocalVolumeEventLog.path(rootPath, isInsideVolume: volumePath) {
                return true
            }
        }
        return false
    }

    nonisolated static func unmountedExternalVolumeRoot(
        for error: Error,
        sourceID: String,
        song: Song? = nil,
        mountedVolumeURLs: [URL]? = nil,
        defaults: UserDefaults = .standard
    ) -> String? {
        guard isMissingLocalVolumeError(error) else { return nil }
        var candidatePaths: [String] = []
        collectErrorPaths(from: error, into: &candidatePaths)
        if let song {
            if song.filePath.hasPrefix("/") {
                candidatePaths.append(song.filePath)
            }
            if let mvPath = song.mvPath, mvPath.hasPrefix("/") {
                candidatePaths.append(mvPath)
            }
        }
        candidatePaths.append(contentsOf: storedLocalReferencePaths(sourceID: sourceID, defaults: defaults))

        let mountRoots = Set(candidatePaths.compactMap(externalMountRootPath(forPath:)))
        guard !mountRoots.isEmpty else { return nil }

        let activeMounts: Set<String>
        if let mountedVolumeURLs {
            activeMounts = Set(mountedVolumeURLs.map(normalizedMacVolumePath(for:)))
        } else {
            let urls = FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: nil,
                options: []
            ) ?? []
            activeMounts = Set(urls.map(normalizedMacVolumePath(for:)))
        }
        for root in mountRoots.sorted() where !activeMounts.contains(root) {
            return root
        }
        return nil
    }

    private nonisolated static func isMissingLocalVolumeError(_ error: Error) -> Bool {
        if let sourceError = error as? SourceError {
            switch sourceError {
            case .fileNotFound, .pathNotFound:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == ENOENT || nsError.code == ENXIO || nsError.code == EIO {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMissingLocalVolumeError(underlying)
        }
        return false
    }

    private nonisolated static func collectErrorPaths(from error: Error, into paths: inout [String]) {
        if let sourceError = error as? SourceError {
            switch sourceError {
            case .fileNotFound(let detail), .pathNotFound(let detail):
                if detail.hasPrefix("/") {
                    paths.append(detail)
                }
            default:
                break
            }
        }
        let nsError = error as NSError
        if let path = nsError.userInfo[NSFilePathErrorKey] as? String, path.hasPrefix("/") {
            paths.append(path)
        }
        if let url = nsError.userInfo[NSURLErrorKey] as? URL, url.isFileURL {
            paths.append(url.path)
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            collectErrorPaths(from: underlying, into: &paths)
        }
    }
}
#endif
