import Foundation
import GRDB

/// 曲库目录的升级与源同步元数据接口:
/// - 目录 meta 里的带 `mirror.` 前缀键(升级进度、快照导入回执、源配置指纹);
/// - 一次性升级导入状态查询与重导标记。
extension LibraryCatalog {
    static let mirrorMetaPrefix = "mirror."

    public func mirrorMetadata(_ key: String) throws -> String? {
        try pool.read { db in try Self.metaValue(Self.mirrorMetaPrefix + key, in: db) }
    }

    /// 一个事务里写多项;值为 nil 的删掉。
    public func setMirrorMetadata(_ values: [String: String?]) throws {
        guard !values.isEmpty else { return }
        try pool.write { db in
            for (key, value) in values {
                if let value {
                    try Self.setMeta(Self.mirrorMetaPrefix + key, value, in: db)
                } else {
                    try Self.removeMeta(Self.mirrorMetaPrefix + key, in: db)
                }
            }
        }
    }

    /// 从旧库或快照的导入完整走完过一次。
    public var hasCompletedImport: Bool {
        get throws {
            try pool.read { db in try Self.metaValue(MetaKey.importState, in: db) == "complete" }
        }
    }

    /// 下一次 `LibraryCatalogImporter.importIncrementalSongStore` 从头导入。
    public func invalidateImport() throws {
        try pool.write { db in
            try Self.setMeta(MetaKey.importState, "invalidated", in: db)
        }
    }
}
