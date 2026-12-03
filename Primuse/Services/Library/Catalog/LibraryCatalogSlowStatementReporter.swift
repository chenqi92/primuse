import Foundation
import PrimuseKit

/// 诊断日志模式下,把目录里耗时一秒以上的语句记进日志:哪条连接、多少毫秒、语句文本(带占位符,没有绑定的值)。
/// 用来回答「主线程在等读连接的时候,是谁占着连接」。常规模式不装,连接上没有任何回调。
enum LibraryCatalogSlowStatementReporter {
    /// 只对这之后准备的连接生效,所以在打开目录之前调。
    static func installIfDiagnosing() {
        guard FileLogger.isDiagnosticModeActive else { return }
        LibraryCatalog.setSlowStatementLog(LibraryCatalogSlowStatementLog { connection, milliseconds, sql in
            plog(line(connection: connection, milliseconds: milliseconds, sql: sql))
        })
    }

    /// 语句最多留多少个字符:开头与结尾各一段。
    static let headLength = 120
    static let tailLength = 240

    /// 一行日志:语句压成一行。太长的留开头和结尾,中间用「…」代替 —— 歌曲行的列清单就有三百多个字符,
    /// 只留开头的话每条读歌曲行的语句看上去都一样,分不出是谁发的;区别在结尾的 WHERE / ORDER BY。
    static func line(connection: String, milliseconds: Double, sql: String) -> String {
        let flat = sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let head = String(format: "🐢 catalog slow statement connection=%@ ms=%.0f sql=", connection, milliseconds)
        guard flat.count > headLength + tailLength + 3 else { return head + flat }
        return head + String(flat.prefix(headLength)) + " … " + String(flat.suffix(tailLength))
    }
}
