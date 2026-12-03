import PrimuseKit
import SwiftUI

/// 搜索结果的「播放」「⋯」要的那一组歌。调用方已经取好的(歌单、目录那一行)直接用;专辑、艺人的在主线程外读
/// (`CatalogSongsReader`),目录变了再读,读到之前按钮先不能点。
///
/// 以前每张卡片在 body 里同步读一遍:一屏八张专辑卡加几行艺人,目录的读连接被整库计算占着时主线程排在后面,
/// 等过看门狗的时限就被杀(PM-NTWKF2,80 万首的设备在曲库升级中)。
struct SearchResultSongsReader<Content: View>: View {
    @Environment(MusicLibrary.self) private var library

    let target: SearchResultActionTarget
    let resolved: [Song]? // crash-pattern: allow library-array-property songs of one search result the caller already read (bounded by its own read)
    @ViewBuilder let content: ([Song]) -> Content

    var body: some View {
        switch target {
        case .album(let id) where resolved == nil: CatalogSongsReader(group: .album(id), content: content)
        case .artist(let id) where resolved == nil: CatalogSongsReader(group: .artist(id), content: content)
        // 歌单、目录行的歌调用方都已经给了(按 id 读的,或后台算好的);没给时照旧取一份。
        case .collection(let result) where resolved == nil: content(result.songs(in: library))
        default: content(resolved ?? [])
        }
    }
}
