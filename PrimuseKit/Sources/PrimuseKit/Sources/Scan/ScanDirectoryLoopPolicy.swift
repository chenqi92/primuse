import Foundation

/// 扫描时一个文件夹看着像是绕回来的（NAS 上指回上级的链接、共享里的快捷方式）：服务端把链接当成普通文件夹给出来，
/// 扫描就会沿着它一层层往下走，同一批文件换一个路径再进一遍曲库（同一个源上每张专辑多出一个分支），走不到头。
/// 路径末尾同一段文件夹接连出现三次以上、或者层数深得离谱，就不再往下走（只跳过这一棵，记一行日志）。
public enum ScanDirectoryLoopPolicy {
    /// 正常的曲库不会有这么深。
    public static let maximumDepth = 40
    /// 同一段（1…8 层）在路径末尾接连重复这么多次就当成绕回来了。
    public static let repetitionLimit = 3

    public static func looksLikeLoop(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map { $0.lowercased() }
        if components.count > maximumDepth { return true }
        let maxBlock = min(8, components.count / repetitionLimit)
        guard maxBlock >= 1 else { return false }
        for block in 1...maxBlock {
            let tail = Array(components.suffix(block))
            var repeats = 1
            var end = components.count - block
            while end - block >= 0, Array(components[(end - block)..<end]) == tail {
                repeats += 1
                end -= block
                if repeats >= repetitionLimit { return true }
            }
        }
        return false
    }
}

/// NAS 与 Windows 共享里的系统文件夹（群晖的 `@eaDir`、`#recycle`、`#snapshot`，Windows 的 `$RECYCLE.BIN`、
/// `System Volume Information`，`lost+found`……，名单与文件页藏起来的是同一份，见 `SourceFileBrowserPolicy.isSystemFolderName`）。
/// 扫描不列、也不往下走：里面没有要找的歌，账号多半也没有读权限，列它只会让整次扫描失败。
/// 选中的根本身就是这样的文件夹时照常扫（用户自己选的）；以前扫进曲库、落在里面的歌照旧留着。
public enum ScanSystemFolderPolicy {
    public static func skips(folderName: String) -> Bool {
        SourceFileBrowserPolicy.isSystemFolderName(folderName)
    }

    /// macOS 在 SMB/NAS 共享上写入的 AppleDouble 资源叉文件（`._Track.flac`）不是音频数据；
    /// 同步到网盘或直接扫描共享时若按扩展名入库，会多出无法播放的假曲目。
    public static func skipsFile(fileName: String) -> Bool {
        fileName.hasPrefix("._")
    }

    /// 系统文件夹名的头一个字符（不分大小写）。整库逐条看路径时先比它，省得每一段都转小写。
    private static let leadingCharacters: Set<Character> = [".", "@", "#", "$", "s", "S", "l", "L"]

    /// 这条路径经过的系统文件夹（不算最后一段本身），各自的路径按原样截出来，从外到里。没有时为空。
    public static func enclosingSystemFolders(ofPath path: String) -> [String] {
        var folders: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true).dropLast()
        where component.first.map(leadingCharacters.contains) == true && skips(folderName: String(component)) {
            folders.append(String(path[..<component.endIndex]))
        }
        return folders
    }

    /// 以前扫进曲库、落在系统文件夹里的歌，按那一层系统文件夹的路径分好（多半一首也没有）。
    /// `folders` 给出一首歌经过的系统文件夹，写法要和列目录时那个文件夹的路径一致。
    public static func songsBySystemFolder(_ songs: [Song], folders: (String) -> [String]) -> [String: [Song]] {
        var grouped: [String: [Song]] = [:]
        for song in songs {
            for folder in folders(song.filePath) { grouped[folder, default: []].append(song) }
        }
        return grouped
    }

    /// 跳过一个系统文件夹时照旧留着的歌：`songs` 里这一轮还没见过的，id 按 `canonicalID` 写好、记进 `seen`。
    public static func songsToKeep(
        _ songs: [Song], seen: inout Set<String>, canonicalID: (String) -> String = { $0 }
    ) -> [Song] {
        songs.compactMap { song in
            var kept = song
            kept.id = canonicalID(song.id)
            return seen.insert(kept.id).inserted ? kept : nil
        }
    }
}
