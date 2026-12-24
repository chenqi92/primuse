import Darwin
import Foundation

/// Downloads owns the files; cache paths are disposable compatibility links.
/// The private index uses an identity stored on each file so Files/Finder renames
/// and moves within Downloads do not change the corresponding library item.
public final class OfflineDownloadFileStore: NSObject, NSFilePresenter, @unchecked Sendable {
    public enum Kind: String, Codable, Sendable { case original, compact }

    private struct Artifact: Codable, Equatable, Sendable {
        var id: String
        var relativePath: String
        var hasDisplayName: Bool
    }

    private struct Index: Codable, Sendable {
        var artifacts: [String: [String: Artifact]] = [:]
        var externallyRemoved: Set<String> = []
    }

    private struct Mutation: Codable, Sendable {
        let path: String
        let artifacts: [String: Artifact]?
        let externallyRemoved: Bool
    }

    private struct FileCacheKey: Hashable, Sendable {
        let path: String
        let kind: Kind
    }

    private struct FileLookupSnapshot: Sendable {
        let loaded: Bool
        let avoidDirectoryProbe: Bool
        let artifact: Artifact?
        let cachedURL: URL?
    }

    public let directory: URL
    private let indexURL: URL
    // Only protects pure in-memory index/state fields; never held across disk or coordinator syscalls.
    private let lock = NSLock()
    private let indexLoadLock = NSLock()
    private let mutationLock = NSLock()
    private var index = Index()
    private var loaded = false
    private var journalChanges = 0
    private var preparingDirectoryCount = 0
    private var directoryPrepared = false
    private var directoryPreparationFailed = false
    private var verifiedFileURLs: [FileCacheKey: URL] = [:]
    private var journalURL: URL { indexURL.appendingPathExtension("journal") }
    private var observer: (@Sendable () -> Void)?
    private var observing = false
    private let prepareDirectoryHandler: (@Sendable (URL, @Sendable (URL) throws -> Void) throws -> Void)?
    private static let identityAttribute = "com.welape.primuse.download-id"

    public var presentedItemURL: URL? { directory }
    public let presentedItemOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        return queue
    }()

    public convenience init(directory: URL, indexURL: URL) {
        self.init(directory: directory, indexURL: indexURL, prepareDirectoryHandler: nil)
    }

    init(
        directory: URL,
        indexURL: URL,
        prepareDirectoryHandler: (@Sendable (URL, @Sendable (URL) throws -> Void) throws -> Void)?
    ) {
        self.directory = directory
        self.indexURL = indexURL
        self.prepareDirectoryHandler = prepareDirectoryHandler
        super.init()
    }

    deinit {
        if observing { NSFileCoordinator.removeFilePresenter(self) }
    }

    public func startObserving(_ onChange: @escaping @Sendable () -> Void) {
        let shouldStart = locked {
            observer = onChange
            let first = !observing
            observing = true
            return first
        }
        if shouldStart { NSFileCoordinator.addFilePresenter(self) }
    }

    public func presentedSubitemDidChange(at url: URL) { notifyChange() }
    public func presentedItemDidChange() { notifyChange() }
    public func presentedItemDidMove(to newURL: URL) { notifyChange() }
    public func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { notifyChange() }
    public func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        completionHandler(nil)
        notifyChange()
    }
    public func accommodatePresentedSubitemDeletion(
        at url: URL, completionHandler: @escaping (Error?) -> Void
    ) {
        completionHandler(nil)
        notifyChange()
    }

    private func notifyChange() {
        let callback = locked {
            if preparingDirectoryCount == 0 {
                verifiedFileURLs.removeAll()
            }
            return observer
        }
        callback?()
    }

    public func prepareDirectory() throws {
        locked {
            preparingDirectoryCount += 1
            directoryPreparationFailed = false
        }
        var succeeded = false
        defer {
            locked {
                preparingDirectoryCount = max(0, preparingDirectoryCount - 1)
                if succeeded {
                    directoryPrepared = true
                    directoryPreparationFailed = false
                } else if preparingDirectoryCount == 0 && !directoryPrepared {
                    directoryPreparationFailed = true
                }
            }
        }
        try withMutationLock {
            try ensureIndexLoaded()
            try runPrepareDirectory(directory)
            succeeded = true
        }
    }

    public func fileURL(for path: String, kind: Kind) -> URL? {
        let key = FileCacheKey(path: path, kind: kind)
        let initial = locked {
            FileLookupSnapshot(
                loaded: loaded,
                avoidDirectoryProbe: preparingDirectoryCount > 0 || directoryPreparationFailed,
                artifact: index.artifacts[path]?[kind.rawValue],
                cachedURL: verifiedFileURLs[key]
            )
        }
        if initial.avoidDirectoryProbe { return initial.cachedURL }

        let snapshot: FileLookupSnapshot
        if initial.loaded {
            snapshot = initial
        } else {
            guard (try? ensureIndexLoaded()) != nil else { return nil }
            snapshot = locked {
                FileLookupSnapshot(
                    loaded: loaded,
                    avoidDirectoryProbe: preparingDirectoryCount > 0 || directoryPreparationFailed,
                    artifact: index.artifacts[path]?[kind.rawValue],
                    cachedURL: verifiedFileURLs[key]
                )
            }
            if snapshot.avoidDirectoryProbe { return snapshot.cachedURL }
        }

        guard let artifact = snapshot.artifact,
              let url = safeURL(artifact.relativePath),
              Self.isRegularFile(url) else {
            locked { _ = verifiedFileURLs.removeValue(forKey: key) }
            return nil
        }
        locked {
            if index.artifacts[path]?[kind.rawValue] == artifact {
                verifiedFileURLs[key] = url
            }
        }
        return url
    }

    /// A missing managed file must not fall back to a stale cache link.
    public func manages(_ path: String) -> Bool {
        if !locked({ loaded }) {
            guard (try? ensureIndexLoaded()) != nil else { return true }
        }
        return locked { index.artifacts[path] != nil }
    }

    public func wasExternallyRemoved(_ path: String) -> Bool {
        if !locked({ loaded }) {
            guard (try? ensureIndexLoaded()) != nil else { return true }
        }
        return locked { index.externallyRemoved.contains(path) }
    }

    public func allowDownloadAgain(_ paths: [String]) throws {
        try withMutationLock {
            try ensureIndexLoaded()
            let plan: (snapshot: Index, removed: Set<String>, changes: Int)? = locked {
                let previous = index.externallyRemoved
                var next = index
                next.externallyRemoved.subtract(paths)
                let removed = previous.subtracting(next.externallyRemoved)
                guard !removed.isEmpty else { return nil }
                return (next, removed, journalChanges)
            }
            guard let plan else { return }
            let nextChanges = try persist(
                indexSnapshot: plan.snapshot,
                paths: plan.removed,
                currentJournalChanges: plan.changes
            )
            locked {
                index = plan.snapshot
                journalChanges = nextChanges
            }
        }
    }

    /// Install a completed transfer or a legacy offline file without downloading
    /// it again. Hard links avoid a second allocation on the same volume.
    @discardableResult
    public func publish(
        _ source: URL, for path: String, kind: Kind, displayName: String? = nil
    ) throws -> URL {
        try withMutationLock {
            try ensureIndexLoaded()
            guard Self.isRegularFile(source) else { throw CocoaError(.fileReadNoSuchFile) }
            try runPrepareDirectory(directory)
            let existingArtifact = locked { index.artifacts[path]?[kind.rawValue] }
            let format = Self.compactFormat(at: source)
            var artifact = existingArtifact ?? Artifact(
                id: UUID().uuidString,
                relativePath: preferredPath(path, kind: kind, displayName: displayName, compactFormat: format),
                hasDisplayName: displayName != nil
            )
            guard var destination = safeURL(artifact.relativePath) else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            var supersededURL: URL?
            let existingFile = Self.isRegularFile(destination)
            if kind == .compact,
               (existingFile && Self.compactFormat(at: destination) != format
                || !existingFile && destination.pathExtension != format.offlineFileExtension) {
                supersededURL = destination
                artifact.relativePath = (artifact.relativePath as NSString).deletingPathExtension
                    + "." + format.offlineFileExtension
                guard let replacement = safeURL(artifact.relativePath) else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                destination = replacement
            }
            // Never replace an unrelated file placed in Downloads by the user.
            if FileManager.default.fileExists(atPath: destination.path),
               Self.identity(destination) != artifact.id,
               !Self.sameFile(source, destination) {
                artifact.relativePath = preferredPath(
                    path, kind: kind, displayName: displayName,
                    disambiguator: artifact.id, compactFormat: format
                )
                guard let alternative = safeURL(artifact.relativePath) else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                destination = alternative
                guard !FileManager.default.fileExists(atPath: destination.path) else {
                    throw CocoaError(.fileWriteFileExists)
                }
            }
            if !Self.sameFile(source, destination) {
                try Self.defaultPrepare(destination.deletingLastPathComponent())
                let staging = destination.deletingLastPathComponent()
                    .appendingPathComponent(".download-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: staging) }
                do { try FileManager.default.linkItem(at: source, to: staging) }
                catch { try FileManager.default.copyItem(at: source, to: staging) }
                try Self.setIdentity(artifact.id, on: staging)
                try coordinateWrite(destination) { coordinated in
                    guard Darwin.rename(staging.path, coordinated.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            } else {
                try Self.setIdentity(artifact.id, on: destination)
            }
            let (nextIndex, currentChanges) = locked { () -> (Index, Int) in
                var next = index
                next.artifacts[path, default: [:]][kind.rawValue] = artifact
                next.externallyRemoved.remove(path)
                return (next, journalChanges)
            }
            let nextChanges = try persist(
                indexSnapshot: nextIndex,
                paths: [path],
                currentJournalChanges: currentChanges
            )
            locked {
                index = nextIndex
                journalChanges = nextChanges
                verifiedFileURLs[FileCacheKey(path: path, kind: kind)] = destination
            }
            if let supersededURL, supersededURL != destination,
               Self.identity(supersededURL) == artifact.id {
                try? coordinateWrite(supersededURL, options: .forDeleting) { coordinated in
                    try FileManager.default.removeItem(at: coordinated)
                }
            }
            return destination
        }
    }

    /// Name legacy files when the library metadata becomes available. Preserve
    /// names the user has already changed in Files/Finder.
    public func setDisplayName(_ name: String, for path: String) throws {
        try withMutationLock {
            try ensureIndexLoaded()
            let existingByKind = locked { index.artifacts[path] } ?? [:]
            var updated: [Kind: (Artifact, URL)] = [:]
            for kind in [Kind.original, .compact] {
                guard var artifact = existingByKind[kind.rawValue], !artifact.hasDisplayName,
                      let source = safeURL(artifact.relativePath), Self.isRegularFile(source),
                      let destination = safeURL(preferredPath(
                        path, kind: kind, displayName: name, compactFormat: Self.compactFormat(at: source)
                      )),
                      !FileManager.default.fileExists(atPath: destination.path),
                      let renamedRelative = relativePath(destination) else { continue }
                try Self.defaultPrepare(destination.deletingLastPathComponent())
                try coordinateWrite(source, options: .forMoving) { coordinated in
                    try FileManager.default.moveItem(at: coordinated, to: destination)
                }
                artifact.relativePath = renamedRelative
                artifact.hasDisplayName = true
                updated[kind] = (artifact, destination)
            }
            guard !updated.isEmpty else { return }
            let (nextIndex, currentChanges) = locked { () -> (Index, Int) in
                var next = index
                for (kind, entry) in updated {
                    next.artifacts[path]?[kind.rawValue] = entry.0
                }
                return (next, journalChanges)
            }
            let nextChanges = try persist(
                indexSnapshot: nextIndex,
                paths: [path],
                currentJournalChanges: currentChanges
            )
            locked {
                index = nextIndex
                journalChanges = nextChanges
                for (kind, entry) in updated {
                    verifiedFileURLs[FileCacheKey(path: path, kind: kind)] = entry.1
                }
            }
        }
    }

    /// Reconcile only when an indexed path disappeared. A rename is found by
    /// file identity; a deletion is retained as an explicit download exclusion.
    /// Returns paths whose cache aliases must be discarded or rebuilt.
    public func reconcile() throws -> Set<String> {
        try withMutationLock {
            try ensureIndexLoaded()
            let artifactsSnapshot = locked { index.artifacts }
            var missing: [(String, String, Artifact)] = []
            for (path, artifacts) in artifactsSnapshot {
                for (kind, artifact) in artifacts {
                    guard let url = safeURL(artifact.relativePath) else {
                        throw CocoaError(.fileReadInvalidFileName)
                    }
                    if try !Self.regularFileIfPresent(url) {
                        missing.append((path, kind, artifact))
                    }
                }
            }
            guard !missing.isEmpty else { return [] }
            let wantedIDs = Set(missing.map { $0.2.id })
            var relocated: [String: String] = [:]
            var enumerationError: Error?
            if let files = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles], errorHandler: { _, error in
                    if !Self.isMissingFile(error) { enumerationError = error }
                    return false
                }
            ) {
                for case let file as URL in files where Self.isRegularFile(file) {
                    guard let id = Self.identity(file), wantedIDs.contains(id),
                          let relative = relativePath(file) else { continue }
                    relocated[id] = relative
                }
            }
            if let enumerationError { throw enumerationError }
            let (nextIndex, changed, currentChanges) = locked { () -> (Index, Set<String>, Int) in
                var next = index
                var changed = Set<String>()
                for (path, kind, previous) in missing {
                    changed.insert(path)
                    if let relative = relocated[previous.id] {
                        var artifact = previous
                        artifact.relativePath = relative
                        artifact.hasDisplayName = true
                        next.artifacts[path]?[kind] = artifact
                    } else {
                        next.artifacts[path]?[kind] = nil
                        if next.artifacts[path]?.isEmpty == true {
                            next.artifacts[path] = nil
                            next.externallyRemoved.insert(path)
                        }
                    }
                }
                return (next, changed, journalChanges)
            }
            let nextChanges = try persist(
                indexSnapshot: nextIndex,
                paths: changed,
                currentJournalChanges: currentChanges
            )
            locked {
                index = nextIndex
                journalChanges = nextChanges
                for path in changed {
                    verifiedFileURLs.removeValue(forKey: FileCacheKey(path: path, kind: .original))
                    verifiedFileURLs.removeValue(forKey: FileCacheKey(path: path, kind: .compact))
                }
            }
            return changed
        }
    }

    public func remove(_ path: String, kind: Kind? = nil, recordRemoval: Bool = false) throws {
        try remove(paths: [path], kind: kind, recordRemoval: recordRemoval)
    }

    /// 每批只同步一次日志。缺失的缓存不产生下载记录，也不抹掉已有的手动移除标记。
    public func remove(paths: Set<String>, kind: Kind? = nil, recordRemoval: Bool = false) throws {
        guard !paths.isEmpty else { return }
        try withMutationLock {
            try ensureIndexLoaded()
            let artifactsSnapshot = locked { index.artifacts }
            var removedKeysByPath: [String: [String]] = [:]
            var failure: Error?
            for path in paths {
                let keys = kind.map { [$0.rawValue] } ?? artifactsSnapshot[path].map { Array($0.keys) } ?? []
                for key in keys {
                    guard let artifact = artifactsSnapshot[path]?[key] else { continue }
                    do {
                        if let url = safeURL(artifact.relativePath), FileManager.default.fileExists(atPath: url.path) {
                            try coordinateWrite(url, options: .forDeleting) { coordinated in
                                try FileManager.default.removeItem(at: coordinated)
                            }
                        }
                        removedKeysByPath[path, default: []].append(key)
                    } catch { failure = error }
                }
            }
            let (nextIndex, changed, currentChanges) = locked { () -> (Index, Set<String>, Int) in
                var next = index
                var changed = Set<String>()
                for path in paths {
                    for key in removedKeysByPath[path] ?? [] {
                        next.artifacts[path]?[key] = nil
                        changed.insert(path)
                    }
                    if next.artifacts[path]?.isEmpty == true { next.artifacts[path] = nil }
                    guard kind == nil else { continue }
                    if recordRemoval {
                        if changed.contains(path), next.artifacts[path] == nil { next.externallyRemoved.insert(path) }
                    } else if next.externallyRemoved.remove(path) != nil {
                        changed.insert(path)
                    }
                }
                return (next, changed, journalChanges)
            }
            let nextChanges = try persist(
                indexSnapshot: nextIndex,
                paths: changed,
                currentJournalChanges: currentChanges
            )
            locked {
                index = nextIndex
                journalChanges = nextChanges
                for path in changed {
                    if let kind {
                        verifiedFileURLs.removeValue(forKey: FileCacheKey(path: path, kind: kind))
                    } else {
                        verifiedFileURLs.removeValue(forKey: FileCacheKey(path: path, kind: .original))
                        verifiedFileURLs.removeValue(forKey: FileCacheKey(path: path, kind: .compact))
                    }
                }
            }
            if let failure { throw failure }
        }
    }

    /// 同一个文件在曲库里换了路径时只改登记，用户在「文件」里看到的那份原地不动。新路径已经有下载时不动。
    @discardableResult
    public func reassign(_ oldPath: String, to newPath: String) throws -> Bool {
        guard oldPath != newPath else { return false }
        return try withMutationLock {
            try ensureIndexLoaded()
            let (artifacts, occupied) = locked { (index.artifacts[oldPath], index.artifacts[newPath] != nil) }
            guard let artifacts, !occupied else { return false }
            // 先记上新的再去掉旧的：写到一半中断时两边都指着这份文件，不会变成没人认领。
            for (path, value) in [(newPath, artifacts), (oldPath, nil)] as [(String, [String: Artifact]?)] {
                let (next, changes) = locked { () -> (Index, Int) in
                    var next = index
                    next.artifacts[path] = value
                    next.externallyRemoved.remove(path)
                    return (next, journalChanges)
                }
                let written = try persist(indexSnapshot: next, paths: [path], currentJournalChanges: changes)
                locked {
                    index = next
                    journalChanges = written
                    for kind in [Kind.original, .compact] {
                        verifiedFileURLs.removeValue(forKey: FileCacheKey(path: path, kind: kind))
                    }
                }
            }
            return true
        }
    }

    public func paths() throws -> Set<String> {
        try ensureIndexLoaded()
        return locked { Set(index.artifacts.keys) }
    }

    public func byteCount(for path: String) -> Int64 {
        [Kind.original, .compact].reduce(0) { total, kind in
            guard let url = fileURL(for: path, kind: kind),
                  let size = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
            else { return total }
            return total + Int64(size)
        }
    }

    private func locked<T>(_ operation: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }

    private func withMutationLock<T>(_ operation: () throws -> T) rethrows -> T {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        return try operation()
    }

    private func ensureIndexLoaded() throws {
        if locked({ loaded }) { return }
        indexLoadLock.lock()
        defer { indexLoadLock.unlock() }
        if locked({ loaded }) { return }
        var restored = Index()
        var restoredChanges = 0
        if let data = try Self.dataIfPresent(indexURL) {
            restored = try JSONDecoder().decode(Index.self, from: data)
        }
        if let data = try Self.dataIfPresent(journalURL) {
            var validBytes = 0
            for line in data.split(separator: 10, omittingEmptySubsequences: false) {
                guard validBytes + line.count < data.count else { break }
                if !line.isEmpty {
                    let mutation = try JSONDecoder().decode(Mutation.self, from: Data(line))
                    restored.artifacts[mutation.path] = mutation.artifacts
                    if mutation.externallyRemoved { restored.externallyRemoved.insert(mutation.path) }
                    else { restored.externallyRemoved.remove(mutation.path) }
                    restoredChanges += 1
                }
                validBytes += line.count + 1
            }
            if validBytes < data.count {
                let file = try FileHandle(forWritingTo: journalURL)
                defer { try? file.close() }
                try file.truncate(atOffset: UInt64(validBytes))
            }
        }
        locked {
            guard !loaded else { return }
            index = restored
            journalChanges = restoredChanges
            loaded = true
        }
    }

    private static func dataIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch { if isMissingFile(error) { return nil }; throw error }
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain
                && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }

    private func persist(
        indexSnapshot: Index,
        paths: Set<String>,
        currentJournalChanges: Int
    ) throws -> Int {
        guard !paths.isEmpty else { return currentJournalChanges }
        try Self.defaultPrepare(indexURL.deletingLastPathComponent())
        var data = Data()
        for path in paths {
            data.append(try JSONEncoder().encode(Mutation(
                path: path, artifacts: indexSnapshot.artifacts[path],
                externallyRemoved: indexSnapshot.externallyRemoved.contains(path)
            )))
            data.append(10)
        }
        if !FileManager.default.fileExists(atPath: journalURL.path) {
            guard FileManager.default.createFile(atPath: journalURL.path, contents: Data()) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let file = try FileHandle(forWritingTo: journalURL)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: data)
        try file.synchronize()
        var nextJournalChanges = currentJournalChanges + paths.count
        if nextJournalChanges >= 256 {
            // Replaying the old journal after a crash here is idempotent.
            if let snapshot = try? JSONEncoder().encode(indexSnapshot),
               (try? snapshot.write(to: indexURL, options: .atomic)) != nil {
                try Data().write(to: journalURL, options: .atomic)
                nextJournalChanges = 0
            }
        }
        return nextJournalChanges
    }

    private func runPrepareDirectory(_ url: URL) throws {
        if let prepareDirectoryHandler {
            try prepareDirectoryHandler(url, Self.defaultPrepare)
        } else {
            try Self.defaultPrepare(url)
        }
    }

    @Sendable
    private static func defaultPrepare(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var directory = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    private func preferredPath(
        _ path: String, kind: Kind, displayName: String?, disambiguator: String? = nil,
        compactFormat: StreamTranscodeFormat = .aac
    ) -> String {
        let file = URL(fileURLWithPath: path)
        let source = Self.safeName(path.split(separator: "/").first.map(String.init) ?? "Music", limit: 64)
        let key = file.deletingPathExtension().lastPathComponent
        let stem = Self.safeName(displayName ?? key, limit: 140)
        let suffix = disambiguator ?? String(key.prefix(12))
        let ext = kind == .compact ? compactFormat.offlineFileExtension : Self.safeName(file.pathExtension, limit: 12)
        return "\(source)/\(stem) - \(suffix)\(kind == .compact ? " - " + compactFormat.displayName : "").\(ext.isEmpty ? "audio" : ext)"
    }

    private static func compactFormat(at url: URL) -> StreamTranscodeFormat {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = getxattr(url.path, OfflineDownloadQualityPolicy.compactRecordAttributeName,
                             &buffer, buffer.count, 0, 0)
        guard count > 0, count <= buffer.count else { return .aac }
        return OfflineCompactArtifactRecord(serialized: String(decoding: buffer.prefix(count), as: UTF8.self))?.format ?? .aac
    }

    private static func safeName(_ name: String, limit: Int) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:\0").union(.controlCharacters)
        let clean = name.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        // Bound UTF-8 bytes, not characters, to stay below filesystem limits.
        var result = ""
        for character in clean {
            guard result.utf8.count + String(character).utf8.count <= limit else { break }
            result.append(character)
        }
        return result.isEmpty ? "Audio" : result
    }

    private func safeURL(_ relative: String) -> URL? {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let url = directory.appendingPathComponent(relative)
        guard AudioCachePathResolver(root: directory).relativePath(for: url) == relative else { return nil }
        return url
    }

    private func relativePath(_ url: URL) -> String? {
        let root = directory.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(root) else { return nil }
        return String(path.dropFirst(root.count))
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? regularFileIfPresent(url)) == true
    }

    private static func regularFileIfPresent(_ url: URL) throws -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return values.isRegularFile == true && values.isSymbolicLink != true
        } catch { if isMissingFile(error) { return false }; throw error }
    }

    private static func sameFile(_ first: URL, _ second: URL) -> Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: first.path),
              let b = try? FileManager.default.attributesOfItem(atPath: second.path) else { return false }
        return a[.systemFileNumber] as? NSNumber == b[.systemFileNumber] as? NSNumber
            && a[.systemNumber] as? NSNumber == b[.systemNumber] as? NSNumber
    }

    private static func identity(_ url: URL) -> String? {
        var bytes = [UInt8](repeating: 0, count: 128)
        let count = getxattr(url.path, identityAttribute, &bytes, bytes.count, 0, 0)
        return count > 0 ? String(decoding: bytes.prefix(count), as: UTF8.self) : nil
    }

    private static func setIdentity(_ id: String, on url: URL) throws {
        let result = Array(id.utf8).withUnsafeBytes { bytes in
            setxattr(url.path, identityAttribute, bytes.baseAddress, bytes.count, 0, 0)
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func coordinateWrite(
        _ url: URL, options: NSFileCoordinator.WritingOptions = .forReplacing,
        operation: (URL) throws -> Void
    ) throws {
        var coordinationError: NSError?
        var operationError: Error?
        NSFileCoordinator(filePresenter: self).coordinate(writingItemAt: url, options: options,
                                                         error: &coordinationError) { coordinated in
            do { try operation(coordinated) } catch { operationError = error }
        }
        if let error = coordinationError ?? operationError as NSError? { throw error }
    }
}
