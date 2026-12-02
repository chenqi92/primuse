import Foundation
import GRDB

/// 标题排序的索引改成「读音键 + 二进制比较」(`song_k_title`):索引里没有任何本地化排序规则,所以它与系统的
/// 比较是否自洽、系统或语言变不变都无关,永远不会内部不一致,也就不需要拆、验证、隔离、重验。
/// 旧版的 `song_sort_title`(`title COLLATE localized` 收尾)是被隔离过的那几条之一,新版查询已经不用它,
/// 只剩写入时的负担和损坏风险,所以只要碰到就拆。
///
/// 一个目录里这两条索引的一生:
/// - 新建的目录:建表时直接建 `song_k_title`,没有旧索引。
/// - 旧版建的目录(有 `song_sort_title`、没有 `song_k_title`):打开时记成「待建」,后台补建在同一个写事务里
///   建 `song_k_title` 并拆 `song_sort_title`(切换要么整个发生,要么没发生);补建之前标题排序整表排一遍(结果按修订号缓存)。
/// - 旧索引被隔离或早就不在:一样,隔离名单里的旧名字不挡新索引(新名字不在登记表里,不会被隔离)。
/// - 两条都在(被杀不会造成,但降级到旧版再升回来会):打开时拆旧的。
extension LibraryCatalog {
    static func indexExists(_ name: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?)", arguments: [name]
        ) ?? false
    }

    /// 拆旧的 `song_sort_title`。拆索引不调用比较器,只把页挂回空闲链,在不一致的索引上也安全。返回这次真的拆了没有。
    @discardableResult
    static func dropLegacyTitleIndex(in db: Database) throws -> Bool {
        let name = LibraryCatalogSchema.legacyTitleIndexName
        guard try indexExists(name, in: db) else { return false }
        try db.execute(sql: "DROP INDEX IF EXISTS \(name)")
        return true
    }

    /// 二进制键索引已经在了,旧的就没用了:拆掉。
    static func dropLegacyTitleIndexIfSuperseded(in db: Database) throws {
        guard try indexExists(LibraryCatalogSchema.keyedTitleIndexName, in: db) else { return }
        try dropLegacyTitleIndex(in: db)
    }

    /// 二进制键索引还没建:记成「待建」,后台补建会来建。导入或批量写入还没收尾时不记
    /// (那时索引是故意拆着的,收尾时 `createIndexesProfiled` 一并建)。
    static func noteKeyedTitleIndexPendingIfMissing(in db: Database) throws {
        guard try metaValue(MetaKey.sortIndexesDeferred, in: db) != "1",
              try metaValue(MetaKey.importState, in: db) != "running" else { return }
        // 普通的后台索引(`song_mv`、`song_source_flags`)同样:旧目录没有它们,打开时不在主线程上建,记成待建交给后台。
        var wanted = LibraryCatalogSchema.plainBackgroundIndexNames
        wanted.insert(LibraryCatalogSchema.keyedTitleIndexName)
        for name in wanted {
            if try !indexExists(name, in: db) {
                try setMeta(MetaKey.sortIndexesPending, "1", in: db)
                return
            }
        }
    }
}
