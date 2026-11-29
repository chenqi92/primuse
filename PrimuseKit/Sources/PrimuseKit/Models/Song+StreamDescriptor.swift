import Foundation

public extension Song {
    /// `isStreamDescriptor` 的判法,只看路径:曲库目录里只读了路径一列的地方(服务端评分认条目时扫一个源)
    /// 与整首歌用同一个式子。
    static func isStreamDescriptor(filePath: String) -> Bool {
        var path = filePath[...]
        while path.last == "/" { path.removeLast() }
        guard PrimuseConstants.supportedStreamDescriptorExtensions.contains(where: {
            path.suffix($0.count + 1).lowercased() == "." + $0
        }) else { return false }
        return PrimuseConstants.supportedStreamDescriptorExtensions.contains(
            (filePath as NSString).pathExtension.lowercased()
        )
    }
}
