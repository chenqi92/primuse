import Foundation
import PrimuseKit

/// NAS 副本和本机的离线固定分开。只在用户指定的目录下新建文件，不授予替换已有文件的权限。
@MainActor
enum SourceDownloadExport {
    static func destinations(for source: MusicSource, in sources: [MusicSource]) -> [MusicSource] {
        sources.filter {
            $0.id != source.id && $0.isEnabled && !$0.isDeleted
                && !SourceWriteProtectionPolicy.isBlocked($0) && !directories(for: $0).isEmpty
        }
    }

    nonisolated static func directories(for target: MusicSource) -> [String] {
        guard target.type == .smb || target.type == .webdav else { return [] }
        if target.type == .webdav, !target.useSsl, !target.usesConnectionRoutes,
           !InsecureHTTPHostPolicy.isLocalNetworkHost(target.host ?? "") { return [] }
        var roots = target.scannedDirectories
        if roots.isEmpty && !target.hasStoredDirectorySelection { roots = ["/"] }
        return roots.filter { path in
            let parts = path.split(separator: "/")
            guard path.hasPrefix("/"), !path.contains("\\"), !path.contains("%"),
                  path.rangeOfCharacter(from: .controlCharacters) == nil,
                  !parts.contains("."), !parts.contains("..") else { return false }
            if target.type == .smb, (target.shareName ?? "").isEmpty && parts.isEmpty { return false }
            return true
        }
    }

    nonisolated static func fileName(for song: Song) throws -> String {
        let stem = AudioFileRenamePlan.suggestedStem(title: song.title, artist: song.artistName ?? "")
        var name = ""
        for c in stem {
            guard name.utf8.count + c.utf8.count <= 180 else { break }
            name.append(c)
        }
        name = name.replacingOccurrences(of: "%", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = CacheFileNamePolicy.make(path: song.sourceID + "/" + song.filePath).prefix(12)
        let ext = (song.filePath as NSString).pathExtension.lowercased()
        let suffix = AudioFormat.from(fileExtension: ext) == song.fileFormat ? ext : song.fileFormat.rawValue
        return try AudioFileRenamePlan.fileName(stem: (name.isEmpty ? "Primuse" : name) + " [\(key)]",
                                                original: "audio." + suffix)
    }

    nonisolated static func supportsRemoteCopy(_ song: Song) -> Bool {
        !song.isStreamDescriptor && !song.isDiscImageTrack && !song.isCueTrack
    }

    static func export(_ song: Song, to destination: MusicSource, directory: String? = nil,
                       manager: SourceManager) async throws {
        let folders = directories(for: destination)
        guard let folder = directory ?? (folders.count == 1 ? folders.first : nil), folders.contains(folder),
              let source = await manager.source(withID: song.sourceID),
              OfflineDownloadActionPolicy.allowsDownload(for: song, source: source),
              supportsRemoteCopy(song),
              !destinations(for: source, in: [destination]).isEmpty
        else { throw SourceFolderMutationError.invalidDestination }
        let sourceScope = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        let targetScope = MusicSourceSecurityRevision.scopedFingerprint(for: destination)
        let validate: @MainActor @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            guard let current = await manager.source(withID: source.id),
                  let target = await manager.source(withID: destination.id),
                  current.isEnabled, !current.isDeleted,
                  !destinations(for: current, in: [target]).isEmpty,
                  directories(for: target).contains(folder),
                  !manager.isGlobalOfflineMode, !manager.isSourceOfflineOrUnreachable(current.id),
                  !manager.isSourceOfflineOrUnreachable(target.id),
                  !MusicSourceSecurityRevision.hasPendingChange(for: current.id),
                  !MusicSourceSecurityRevision.hasPendingChange(for: target.id),
                  MusicSourceSecurityRevision.scopedFingerprint(for: current) == sourceScope,
                  MusicSourceSecurityRevision.scopedFingerprint(for: target) == targetScope
            else { throw SourceFolderMutationError.invalidDestination }
            try Task.checkCancellation()
        }
        try await validate()
        let origin = try await manager.connectorForSong(song)
        let local = try await origin.localURL(for: song.filePath)
        try await validate()
        let target = manager.connector(for: destination)
        try await target.connect()
        let path = (folder as NSString).appendingPathComponent(try fileName(for: song))
        let job = NewAudioCopy(url: local, path: path, expectedSize: song.fileSize, validate: validate)
        if let proxy = target as? any RoutedConnectorProxy {
            try await proxy.routing.withMutation { try await job.run(on: $0) }
        } else {
            try await job.run(on: target)
        }
    }
}

protocol NewAudioDestination: MusicSourceConnector {
    func stageNewAudio(_ url: URL, at path: String) async throws
    func newAudioByteCount(at path: String) async throws -> Int64?
}

extension SMBSource: NewAudioDestination {
    func newAudioByteCount(at path: String) async throws -> Int64? {
        try await metadataWritebackState(for: path).fileSize
    }
}

extension WebDAVSource: NewAudioDestination {
    func stageNewAudio(_ url: URL, at path: String) async throws {
        let remote = try fileURL(for: path)
        guard !TrustedHTTPTransport.requiresPlainSocket(for: remote) else {
            throw SourceFolderMutationError.invalidDestination
        }
        var put = try makeWebDAVRequest(url: remote, method: "PUT")
        put.allowsCellularAccess = false
        put.allowsExpensiveNetworkAccess = false
        put.allowsConstrainedNetworkAccess = false
        put.setValue("*", forHTTPHeaderField: "If-None-Match")
        put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let response = try await send(fileAt: url, for: put)
        try validateMutationResponse(response, operation: "PUT")
    }

    func newAudioByteCount(at path: String) async throws -> Int64? {
        try await resourceMetadata(at: path)?.contentLength
    }
}

struct NewAudioCopy: Sendable {
    let url: URL
    let path: String
    let expectedSize: Int64
    let validate: @MainActor @Sendable () async throws -> Void

    func run(on connector: any MusicSourceConnector) async throws {
        guard let target = connector as? any NewAudioDestination,
              url.isFileURL, let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes > 0, expectedSize <= 0 || bytes == expectedSize else {
            throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
        }
        let directory = (path as NSString).deletingLastPathComponent
        let staging = (directory as NSString).appendingPathComponent(".primuse-\(UUID().uuidString).part")
        try await validate()
        try await target.stageNewAudio(url, at: staging)
        do {
            guard try await target.newAudioByteCount(at: staging) == Int64(bytes) else {
                throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
            }
            try await validate()
            try await target.moveItem(at: staging, to: path, isDirectory: false)
        } catch {
            await Task { try? await target.deleteFile(at: staging) }.value
            // 上次移动成功后断线，队列还没来得及确认。只认逐段相同的文件，重名不替换。
            guard error as? SourceFolderMutationError == .destinationExists,
                  try await target.newAudioByteCount(at: path) == Int64(bytes) else { throw error }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var offset: Int64 = 0
            while offset < bytes {
                try Task.checkCancellation()
                guard let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty,
                      try await target.fetchRange(path: path, offset: offset, length: Int64(chunk.count)) == chunk
                else { throw error }
                offset += Int64(chunk.count)
            }
        }
    }
}
