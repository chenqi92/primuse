import Foundation
import GRDB

/// 目录写入失败的分类:一时的(稍后重试多半就好)与持久的(重试也一样)。
///
/// 只看 SQLite 的结果码,不匹配错误文字。`BUSY`(忙等超时)、`FULL`(磁盘一时写满)、`IOERR`(读写一时出错)
/// 目录文件本身没坏,排队的写入原样留着重试;其他错误(约束、损坏、编码)重试不会变好。
public enum LibraryCatalogWriteFailure {
    public static func isTransient(_ error: Error) -> Bool {
        guard let database = error as? DatabaseError else { return false }
        switch database.resultCode.primaryResultCode {
        case .SQLITE_BUSY, .SQLITE_FULL, .SQLITE_IOERR: return true
        default: return false
        }
    }

    /// 写入时 SQLite 报「database disk image is malformed」(`SQLITE_CORRUPT`,含 `SQLITE_CORRUPT_INDEX`)。
    /// 目录文件多半没坏,是某条用系统本地化比较建的索引内部先后不一致(见 `LibraryCatalog.healLocalizedIndexesAfterCorruptWrite`),
    /// 调用方拆掉那些索引后重试一次;文件真的损坏时重试照样失败,再按持久错误处理。
    public static func isIndexCorruption(_ error: Error) -> Bool {
        guard let database = error as? DatabaseError else { return false }
        return database.resultCode.primaryResultCode == .SQLITE_CORRUPT
    }

    /// 测试用:造一个「索引损坏」(`SQLITE_CORRUPT`)的写入错误。
    public static func makeCorruptIndexErrorForTesting() -> Error {
        DatabaseError(resultCode: .SQLITE_CORRUPT, message: "database disk image is malformed")
    }

    /// 测试用:造一个一时的(`SQLITE_BUSY`)写入错误,App 的测试不必自己链接 GRDB。
    public static func makeTransientErrorForTesting() -> Error {
        DatabaseError(resultCode: .SQLITE_BUSY, message: "database is locked")
    }

    /// 测试用:造一个持久的(`SQLITE_CONSTRAINT`)写入错误。
    public static func makePermanentErrorForTesting() -> Error {
        DatabaseError(resultCode: .SQLITE_CONSTRAINT, message: "constraint failed")
    }
}
