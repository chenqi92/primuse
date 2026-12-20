import Foundation
import PrimuseKit

extension ConnectorScanner {
    func configureCloudListings(_ source: MusicSourceType, baseline: SourceSyncState?, deep: Bool) {
        cloudListings = CloudListingSnapshot(source: source, baseline: baseline, deep: deep)
    }

    /// 只复用本目录已经入库的记录。子目录仍由原队列调度，保留中断续扫和删除确认。
    func filesNeedingScan(
        _ siblings: [RemoteFileItem], directory: String, sidecars: SidecarHintResolver.DirectoryIndex,
        baseline: SourceSyncIndexOverlay, epoch: Int64, walk: inout SourceScanWalkLog,
        claimed: inout Set<String>, exists: (String) -> Bool
    ) -> [RemoteFileItem] {
        guard cloudListings != nil else { return siblings }
        let files = siblings.filter { !$0.isDirectory }
        guard cloudListings?.unchanged(directory, files: files.map {
            .init(id: $0.providerID, path: $0.path, name: $0.name, parent: $0.parentPath,
                  size: $0.size, modified: $0.modifiedDate, revision: $0.revision)
        }) == true else { return siblings }

        var reusable = [SourceSyncIndexedItem]()
        for file in files {
            guard let item = SidecarHintResolver.scannableItem(file, index: sidecars) else {
                if SourceArtistArtworkCatalog.isSupportedCandidateFileName(file.name) { return siblings }
                continue
            }
            guard let key = item.providerID, let old = baseline[key], !old.isDirectory,
                  old.path == item.path, old.displayName == item.name, old.parentPath == item.parentPath,
                  old.size == item.size, old.revision == item.revision,
                  old.sidecarFingerprint == item.sidecarHints?.snapshotFingerprint,
                  !old.songIDs.isEmpty, old.songIDs.allSatisfy(exists), !claimed.contains(key),
                  !item.name.lowercased().hasSuffix(".strm") else { return siblings }
            reusable.append(old)
        }
        for var entry in reusable {
            entry.seenEpoch = epoch
            claimed.insert(entry.stableKey)
            walk.updateValue(entry, forKey: entry.stableKey)
            walk.insertSongIDs(entry.songIDs)
        }
        return []
    }
}
