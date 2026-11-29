import Foundation
import PrimuseKit

/// 「曲库以外的新歌」算口味、列风格候选、筛掉库里已有的,都要沿整份音乐(`musicSongs`)走一遍。
/// 模型在内存里时就是那份数组(与以前相同);不在时从曲库目录在主线程外流式读同一组、同一个先后的
/// (id, 标题, 艺人, 流派, 年份)(S7e,`forEachVisibleMusicTasteFields`,先等路上的写确认),不占用、不装模型,
/// 内存只占一行。目录答不了时:用户点了「推荐」才占用模型、等它装回来读数组(`SongModelArrayRead`),风格候选
/// 这种顺带的不占用(留着上一份)。
enum SongDiscoveryLibraryRows: Sendable {
    case memory([Song])
    case catalog(LibraryCatalog)

    /// 此刻读哪一份。nil:答不了(目录答不了,而且不占用或占用了也等不回来)。
    @MainActor
    static func current(_ library: MusicLibrary, holdingWhenTheCatalogCannotAnswer: Bool) async -> SongDiscoveryLibraryRows? {
        // crash-pattern: allow legacy-library-api 模型在内存里时照旧沿整份音乐数组走一遍(推荐要看全库口味)
        if library.isReady { return .memory(library.musicSongs) }
        if let catalog = await library.continuationCatalogOutsideTheModel() { return .catalog(catalog) }
        guard holdingWhenTheCatalogCannotAnswer else { return nil }
        // crash-pattern: allow legacy-library-api 目录答不了时占用模型、装回来之后读,同以前这一页自己占用
        return await SongModelArrayRead.read(library) { .memory(library.musicSongs) }
    }

    /// 按 `musicSongs` 的先后逐首交给 `body`。读完 true;目录读失败或 `isCancelled` 返回 true 时 false(结果不全,别用)。
    func forEach(
        isCancelled: () -> Bool = { false },
        _ body: (_ id: String, _ title: String, _ artistName: String?, _ genre: String?, _ year: Int?) -> Void
    ) -> Bool {
        switch self {
        case .memory(let songs):
            for song in songs { body(song.id, song.title, song.artistName, song.genre, song.year) }
            return true
        case .catalog(let catalog):
            return (try? catalog.forEachVisibleMusicTasteFields(isCancelled: isCancelled, body)) ?? false
        }
    }
}
