import Foundation
import GRDB

extension PagedSongCatalogStagingStore {
    /// 音乐源只改了线路、名称这类不碰内容的字段(手点卡片上的线路、Plex 地址刷新、
    /// 别的设备同步来的改名)之后, 已暂存的页描述的仍是同一份曲库: 把这份暂存换到新行的
    /// 作用域指纹下, 续扫从下一页接着走, 不必从第一页重来。
    ///
    /// 只在暂存还是同一次会话、而且确实挂在 `previousScopeFingerprint` 下时才换;
    /// 返回是否换成了。换不成(暂存已被别的扫描换掉、作用域对不上)就什么都不动,
    /// 续扫照旧按作用域不符重新开始。
    @discardableResult
    public func rescope(
        sourceID: String,
        stageSessionID: String,
        from previousScopeFingerprint: String,
        to scopeFingerprint: String
    ) throws -> Bool {
        try database.write { db in
            guard let current = try Self.snapshot(sourceID: sourceID, in: db),
                  current.stageSessionID == stageSessionID,
                  current.scopeFingerprint == previousScopeFingerprint else { return false }
            guard previousScopeFingerprint != scopeFingerprint else { return true }
            try db.execute(
                sql: "UPDATE pagedCatalogStages SET scopeFingerprint = ? WHERE sourceID = ? AND stageSessionID = ?",
                arguments: [scopeFingerprint, sourceID, stageSessionID]
            )
            return true
        }
    }
}
