import Foundation

/// 不列目录、按名字逐个探测封面时要试的文件名。本地磁盘的名字区分大小写，照小写拼出来的
/// `cover.jpg` 找不到 `cover.JPG`、`Folder.jpg`（Windows 常见），所以扩展名再试大写；
/// `cover`、`folder` 这类固定名字再试首字母大写和全大写。歌曲同名、以文件夹或专辑命名的
/// 名字本来就照原样写，只换扩展名的大小写。顺序就是优先级，去重。
public enum SidecarCoverProbeNames {
    public static func names(for stems: [String], varyingStemCase: Bool) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for stem in stems {
            let stemVariants = varyingStemCase ? [stem, stem.capitalized, stem.uppercased()] : [stem]
            for fileExtension in PrimuseConstants.supportedCoverExtensions {
                for stemVariant in stemVariants {
                    for extensionVariant in [fileExtension, fileExtension.uppercased()] {
                        let name = "\(stemVariant).\(extensionVariant)"
                        if seen.insert(name).inserted { names.append(name) }
                    }
                }
            }
        }
        return names
    }
}
