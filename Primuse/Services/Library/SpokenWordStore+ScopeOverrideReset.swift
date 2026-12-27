import Foundation
import PrimuseKit

extension SpokenWordStore {
    /// 单曲级的手动归类快照(不含目录、整源与分库保留键)。
    var perSongOverridesSnapshot: [String: ListeningContentKind] {
        overrides.filter { !SpokenWordFolderTag.isFolderKey($0.key) }
    }

    /// 读取 `sourceID` 下拥有单曲手动归类的曲目位置。没有单曲手动归类时直接返回空数组。
    func loadSourceOverrideLocations(
        sourceID: String,
        in library: MusicLibrary
    ) async -> [LibrarySongOverrideLocation] {
        let candidates = Set(perSongOverridesSnapshot.keys)
        guard !candidates.isEmpty, let reader = library.catalogHost?.reader else { return [] }
        return (try? await reader.read { catalog in
            try catalog.songOverrideLocations(sourceID: sourceID, among: candidates)
        }) ?? []
    }

    /// 目录标签设为 `chosenKind` 时,直接归该目录管辖且与 `chosenKind` 冲突的单曲手动归类 ID。
    func conflictingFolderOverrideSongIDs(
        for source: MusicSource,
        folderPath: String,
        chosenKind: ListeningContentKind,
        in library: MusicLibrary
    ) async -> [String] {
        guard !chosenKind.isPlacementOnly else { return [] }
        let perSong = perSongOverridesSnapshot
        guard !perSong.isEmpty else { return [] }
        let locations = await loadSourceOverrideLocations(sourceID: source.id, in: library)
        guard !locations.isEmpty else { return [] }
        let existingTags = SpokenWordFolderTag.folderTags(in: overrides)[source.id] ?? [:]
        let descriptor = LibraryFolderSourceDescriptor(source: source)
        let topology = folderTopologies[source.id]
        return SourceContentTypePolicy.conflictingDirectoryOverrideSongIDs(
            folderPath: folderPath,
            chosenKind: chosenKind,
            descriptor: descriptor,
            existingFolderTags: existingTags,
            topology: topology,
            in: locations,
            perSongOverrides: perSong
        )
    }

    /// 清除一批单曲的手动归类,让它们恢复跟随所在的目录、资料库或音乐源设置。
    func clearSongOverrides(_ targetIDs: [String], in library: MusicLibrary? = nil) {
        guard !targetIDs.isEmpty else { return }
        setKind(nil, forSongIDs: targetIDs)
        scheduleFolderTagReclassification()
        library?.refreshContentClassification()
    }
}
