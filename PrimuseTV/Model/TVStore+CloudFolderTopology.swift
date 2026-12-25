#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    private func liveCloudTopologySourceIDs() -> Set<String> {
        Set(sourcesStore.allSources.lazy.filter { !$0.isDeleted }.map(\.id))
    }

    /// 网盘每个扫描根的名字:源 ID → 扫描目录 → 名字,不知道为空串(分书用目录 ID 代替)。
    func spokenWordScanRootNames() -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for source in sourcesStore.allSources where !source.isDeleted && source.type.usesOpaqueDirectoryIdentifiers {
            let roots = SpokenWordFolderTopology.scanRootNames(
                scannedDirectories: source.scannedDirectories,
                displayNames: source.scannedDirectoryDisplayNames
            )
            if !roots.isEmpty { result[source.id] = roots }
        }
        return result
    }

    func hydrateCloudFolderTopologies() async {
        let liveIDs = liveCloudTopologySourceIDs()
        let rootNames = spokenWordScanRootNames()
        publishedScanRootNames = rootNames
        let snapshot = await folderTopologyStore.hydrate(liveSourceIDs: liveIDs, rootNames: rootNames)
        library.updateAlbumArtistFolders(snapshot.albumArtistIndex)
        SpokenWordStore.shared.updateFolderTopologies(snapshot.spokenWordTopologies)
    }

    func recordAlbumArtistFoldersOffMain(
        sourceID: String,
        index: [String: SourceSyncIndexedItem],
        isCompleteListing: Bool
    ) async {
        let liveIDs = liveCloudTopologySourceIDs()
        let rootNames = spokenWordScanRootNames()
        publishedScanRootNames = rootNames
        let snapshot = await folderTopologyStore.record(
            sourceID: sourceID,
            index: index,
            isCompleteListing: isCompleteListing,
            liveSourceIDs: liveIDs,
            rootNames: rootNames
        )
        library.updateAlbumArtistFolders(snapshot.albumArtistIndex)
        SpokenWordStore.shared.updateFolderTopologies(snapshot.spokenWordTopologies)
    }

    func removeCloudFolderTopologies(forSourceIDs sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty else { return }
        let rootNames = spokenWordScanRootNames()
        publishedScanRootNames = rootNames
        let snapshot = await folderTopologyStore.removeSources(sourceIDs, rootNames: rootNames)
        library.updateAlbumArtistFolders(snapshot.albumArtistIndex)
        SpokenWordStore.shared.updateFolderTopologies(snapshot.spokenWordTopologies)
    }

    /// 源变了而扫描根的名字也变了(扫描保存了新目录、同步来了名字)才在后台重新读取拓扑并下发。
    func scheduleRepublishSpokenWordScanRootsIfChanged() {
        let rootNames = spokenWordScanRootNames()
        guard rootNames != publishedScanRootNames else { return }
        publishedScanRootNames = rootNames
        Task { [weak self] in
            guard let self else { return }
            let topologies = await self.folderTopologyStore.topologies(rootNames: rootNames)
            guard self.publishedScanRootNames == rootNames else { return }
            SpokenWordStore.shared.updateFolderTopologies(topologies)
        }
    }
}
#endif
