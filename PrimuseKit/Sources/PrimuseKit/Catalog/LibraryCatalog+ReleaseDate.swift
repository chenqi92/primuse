import Foundation
import GRDB

extension LibraryCatalog {
    /// 资料库「发行日期」页的键与分段(U10),与内存里的 `ReleaseDateBrowseLayoutBuilder.layout(albums: visibleAlbums, …)`
    /// 同序、同分组:专辑先按专辑墙的「按艺术家」排(同 `albumBrowseKeys(order: .artist)` 那一条语句),再按像样的发行年份
    /// 稳定分桶,年份从新到旧,没有像样年份的最后。分段一年一段,段名是年份的 id(「year-1999」「year-unknown」),
    /// 年代与分布图由 `ReleaseDateBrowseOutline` 从分段算。只给键,专辑按页用 `albums(keys:)` 物化。
    /// 主线程外调用:整张专辑表走一遍(每张专辑一个键、一个年份)。
    public func releaseDateBrowseKeys(
        unknownArtistName: String?,
        currentYear: Int,
        visibleOnly: Bool = true
    ) throws -> LibraryCatalogBrowseKeys {
        // 「按艺术家」总有语句(只有最近添加、喜欢两种没有)。
        let orderSQL = Self.albumBrowseOrderSQL(.artist) ?? ""
        return try reader.read { db in
            var artistOrdered = ContiguousArray<Int32>()
            var years: [Int?] = []
            let revision = try Self.forEachAlbumBrowseRow(
                orderSQL: orderSQL, unknownArtistName: unknownArtistName, currentYear: currentYear,
                visibleOnly: visibleOnly, in: db
            ) { key, row in
                artistOrdered.append(key)
                let year: Int? = row[4]
                years.append(year)
            }
            let order = ReleaseDateBrowseLayoutBuilder.releaseDateOrder(plausibleYears: years)
            var keys = ContiguousArray<Int32>()
            keys.reserveCapacity(artistOrdered.count)
            for position in order.positions { keys.append(artistOrdered[position]) }
            return LibraryCatalogBrowseKeys(keys: keys, sections: order.sections, revision: revision)
        }
    }
}
