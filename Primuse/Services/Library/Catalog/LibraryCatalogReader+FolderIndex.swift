import Foundation
import PrimuseKit

/// 跨线程的取消标记:目录读在 GCD 队列上跑,读不到 Swift 任务的取消状态。
final class LibraryCatalogCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() { lock.withLock { cancelled = true } }
}

extension LibraryCatalogReader {
    /// 按曲库目录建文件夹索引(主线程外)。所在任务被取消时中途放弃,抛 `CancellationError`;
    /// 目录读不了时抛 `LibraryCatalogReaderError.unavailable`,调用方照旧按内存里的歌建。
    func folderIndex(
        _ build: @escaping @Sendable (
            _ catalog: LibraryCatalog,
            _ isCancelled: @escaping @Sendable () -> Bool
        ) throws -> LibraryFolderIndex
    ) async throws -> LibraryFolderIndex {
        let flag = LibraryCatalogCancellationFlag()
        return try await withTaskCancellationHandler {
            try await read { catalog in
                try build(catalog) { flag.isCancelled }
            }
        } onCancel: {
            flag.cancel()
        }
    }
}

/// 首页「目录」的索引建到哪儿了:切标签页、打开播放页时停在半路的留着,输入没变就接着建。
enum HomeFolderIndexPass {
    /// 建索引读的东西,都相同才接着建(同 `HomeDiscoveryFolderIndexCache` 认一份索引的口径,再加上目录的显示名)。
    struct Key: Equatable, Sendable {
        let reuseKey: LibraryFolderIndexReuseKey
        let directoryNames: [String: [String: String]]
        let spokenWordSongIDs: Set<String> // crash-pattern: allow song-id-collection-property shares the library's spoken word set while one build is unfinished
    }

    static let parked = ResumableLibraryPass<Key, Void, LibraryFolderIndexBuild>(in: LibraryPasses.parked)
}

extension LibraryCatalogReader {
    /// 同 `folderIndex`,但接着上次停下的地方建;没有能接着建的就用 `start` 从头开始。
    func homeFolderIndex(
        _ key: HomeFolderIndexPass.Key,
        start: @escaping @Sendable (LibraryCatalog) -> LibraryFolderIndexBuild
    ) async throws -> LibraryFolderIndex {
        try await folderIndex { catalog, isCancelled in
            guard let built = try HomeFolderIndexPass.parked.run(
                key, in: catalog, shouldStop: isCancelled, start: { ((), start(catalog)) }
            ) else { throw CancellationError() }
            return built.output
        }
    }
}

extension LibraryCatalogReader {
    /// 扫描提交后绑在这个源上的文件夹歌单的成员:在目录上建这个源的文件夹索引,不物化整库。
    /// 目录要已经跟上那次提交(`catalogReaderCaughtUp`)。
    func folderPlaylistMemberships(
        bindings: [String: PlaylistFolderBinding], source: MusicSource, syncIndex: SourceSyncIndex?
    ) async throws -> [String: [String]] {
        let flag = LibraryCatalogCancellationFlag()
        return try await withTaskCancellationHandler {
            try await read { catalog in
                try FolderPlaylistMembershipPolicy.memberships(
                    bindings: bindings, source: source, catalog: catalog, syncIndex: syncIndex,
                    isCancelled: { flag.isCancelled }
                )
            }
        } onCancel: {
            flag.cancel()
        }
    }
}

extension MusicLibrary {
    func folderPlaylistBindings(for source: MusicSource) -> [String: PlaylistFolderBinding] {
        allPlaylists.reduce(into: [:]) { result, playlist in
            guard !playlist.isDeleted, let binding = playlist.folderBinding,
                  binding.matches(source: source) else { return }
            result[playlist.id] = binding
        }
    }

    /// 目录此刻可读时给出读接口,否则 nil(文件夹索引等照旧走内存)。
    var readableCatalogReader: LibraryCatalogReader? {
        guard let host = catalogHost, host.revisions.isReadable else { return nil }
        return host.reader
    }

    /// 曲库归目录管、目录此刻又读不了(启动那一会儿):这时读到的空不是「没有」。
    var isWaitingForTheCatalog: Bool { catalogHost != nil && readableCatalogReader == nil }

    /// 文件夹索引复用键里的目录修订号:目录不可读时为 0。
    var folderIndexCatalogRevision: Int64 {
        guard let host = catalogHost, host.revisions.isReadable else { return 0 }
        return host.revisions.catalogRevision
    }
}

/// 文件夹索引里「目录里有、配置里没有」的源的描述:与首页、歌曲页、车机按内存建时补的那份一样。
enum LibraryFolderUnlistedSource {
    static func descriptor(
        sourceID: String,
        appleMusicName: String,
        genericName: String
    ) -> LibraryFolderSourceDescriptor {
        LibraryFolderSourceDescriptor(
            sourceID: sourceID,
            displayName: sourceID == AppleMusicLibraryIdentity.sourceID ? appleMusicName : genericName,
            scanRoots: [],
            pathSemantics: .opaque
        )
    }
}
