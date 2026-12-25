import Foundation
import PrimuseKit

extension SpokenWordStore {
    /// 文件页里给文件夹改了名、挪了地方(`SourceFolderOperations`):它自己和里面各级的标签跟着走,哪一种都一样。
    /// 以前只带它自己的「有声书」,改过名的「不放进资料库」一转眼就把里面的歌都放回了资料库。
    func relocateFolderTags(sourceID: String, from oldPath: String, to newPath: String) {
        let tags = SpokenWordFolderTag.folderTags(in: overrideSnapshot)[sourceID] ?? [:]
        for (path, kind) in tags where !SpokenWordFolderTag.isReservedPath(path) {
            guard let target = SourceFolderRelocationPolicy.relocatedPath(path, from: oldPath, to: newPath),
                  target != path else { continue }
            setFolderKind(kind, sourceID: sourceID, path: target)
            setSpokenWordFolder(false, sourceID: sourceID, path: path)
        }
    }
}
