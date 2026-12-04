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
