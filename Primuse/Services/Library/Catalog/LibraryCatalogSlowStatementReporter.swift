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

    /// 一行日志:语句压成一行,截到 300 个字符。
    static func line(connection: String, milliseconds: Double, sql: String) -> String {
        let flat = sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let head = String(format: "🐢 catalog slow statement connection=%@ ms=%.0f sql=", connection, milliseconds)
        return head + String(flat.prefix(300))
    }
}
