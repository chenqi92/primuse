import Foundation
import PrimuseKit

/// 和歌曲流来自同一次目录遍历。标签可以稍后才读到，先记图片与最终入库的歌曲 ID 之间的目录关系。
struct LocalArtistPictures: Sendable {
    private var images = SourceSyncIndex()
    private var folders: Set<String> = []
    private var lastFolder: String?
    private var lastFolderHasPictures = false

    mutating func consider(_ item: RemoteFileItem, siblings: SidecarHintResolver.DirectoryIndex, revision: @autoclosure () -> String) {
        guard SourceArtistArtworkCatalog.candidateName(forFileName: item.name) != nil else { return }
        let stem = (item.name as NSString).deletingPathExtension
        guard !siblings.containsAudioOrStream(basename: stem) else { return }
        if stem.lowercased().hasSuffix("-cover"),
           siblings.containsAudioOrStream(basename: String(stem.dropLast("-cover".count))) { return }
        let parent = (item.path as NSString).deletingLastPathComponent
        folders.insert(parent)
        // 本地磁盘可能区分路径大小写。同一艺人图文件名出现在两个不同目录时分别保存。
        let key = "path:\(item.path)"
        images[key] = SourceSyncIndexedItem(
            stableKey: key, path: item.path, displayName: item.name, parentPath: parent, isDirectory: false,
            size: item.size, modifiedDate: item.modifiedDate, revision: revision()
        )
    }

    func recordImages(in walk: inout SourceScanWalkLog, epoch: Int64) throws {
        for var image in images.values {
            try Task.checkCancellation()
            image.seenEpoch = epoch
            walk.updateValue(image, forKey: image.stableKey)
        }
    }

    /// 整源扫描只补有可能匹配的路径。连续的同目录歌曲复用上一次判断，不给每首歌另建目录表。
    mutating func recordSong(_ song: Song, in walk: inout SourceScanWalkLog, epoch: Int64) {
        guard !folders.isEmpty else { return }
        autoreleasepool {
            let path = song.filePath as NSString
            let parent = path.deletingLastPathComponent
            if lastFolder != parent {
                lastFolder = parent
                lastFolderHasPictures = reachesPicture(from: parent)
                if lastFolderHasPictures {
                    recordAncestors(of: parent, in: &walk, epoch: epoch)
                }
            }
            guard lastFolderHasPictures else { return }
            var key = BaiduSnapshotIdentity.legacyPathKey(song.filePath)
            let prior = walk[key]
            if var entry = prior, entry.path == song.filePath {
                // CUE / ISO 的多首歌共用一个文件路径。
                if !entry.songIDs.contains(song.id) {
                    entry.songIDs.append(song.id)
                    walk.updateValue(entry, forKey: key)
                }
                return
            }
            if prior != nil { key += "#song:\(song.id)" }
            walk.updateValue(SourceSyncIndexedItem(
                stableKey: key, path: song.filePath, displayName: path.lastPathComponent, parentPath: parent,
                isDirectory: false, songIDs: [song.id], size: song.fileSize, modifiedDate: song.lastModified,
                revision: song.revision, seenEpoch: epoch
            ), forKey: key)
        }
    }

    private func reachesPicture(from directory: String) -> Bool {
        var path = directory
        while !path.isEmpty {
            if folders.contains(path) { return true }
            if path == "/" { break }
            path = (path as NSString).deletingLastPathComponent
        }
        return false
    }

    private func recordAncestors(of directory: String, in walk: inout SourceScanWalkLog, epoch: Int64) {
        var path = directory
        while !path.isEmpty, path != "/" {
            var key = BaiduSnapshotIdentity.legacyPathKey(path)
            if let old = walk[key], old.path != path { key += "#directory:\(path)" }
            if walk.containsKey(key) { break }
            let parent = (path as NSString).deletingLastPathComponent
            walk.updateValue(SourceSyncIndexedItem(
                stableKey: key, path: path, displayName: (path as NSString).lastPathComponent,
                parentPath: parent, isDirectory: true, size: 0, modifiedDate: nil, revision: nil, seenEpoch: epoch
            ), forKey: key)
            path = parent
        }
    }
}

extension LocalFileSource {
    func scanSongs(
        from path: String, existingCatalog: ScanExistingSongsFromCatalog, scanStartedAt: Date = Date()
    ) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await scanListing(from: path, existingCatalog: existingCatalog, scanStartedAt: scanStartedAt).songs
    }

    func scanSongs(
        from path: String, existingSongs: [Song], scanStartedAt: Date = Date()
    ) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await scanListing(from: path, existingSongs: existingSongs, scanStartedAt: scanStartedAt).songs
    }
}
