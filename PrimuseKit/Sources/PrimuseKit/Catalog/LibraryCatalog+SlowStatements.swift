import Foundation
import GRDB
import os

/// 诊断:把耗时长的目录语句记下来。
///
/// 目录的读连接池只有 `LibraryScale.maximumReaderCount`(2)条。一条语句跑几十秒(整表排序、整表扫描)就占着其中
/// 一条几十秒,别的读 —— 包括主线程上的 —— 排在后面等;真机日志里只看得到「主线程在等连接」,看不到是谁占着。
/// 这里用 SQLite 的语句计时(`sqlite3_trace_v2` 的 profile 事件)在语句跑完时拿到它的耗时,超过阈值的交给调用方
/// 记一行。记的是语句文本本身(带 `?` 占位符),不是展开后的文本:绑定的值(歌名、路径、id)不会进日志。
///
/// 默认不装:没有装的时候每条连接上不注册任何回调,没有开销。App 在诊断日志模式下才装。
public struct LibraryCatalogSlowStatementLog: Sendable {
    /// 语句耗时达到多少秒才记。
    public var threshold: TimeInterval
    /// `connection`:哪条连接(连接池、按 id 读的、索引检查的);`sql`:语句文本,带占位符。
    public var log: @Sendable (_ connection: String, _ milliseconds: Double, _ sql: String) -> Void

    public init(
        threshold: TimeInterval = 1,
        log: @escaping @Sendable (_ connection: String, _ milliseconds: Double, _ sql: String) -> Void
    ) {
        self.threshold = threshold
        self.log = log
    }
}

extension LibraryCatalog {
    private static let slowStatementLogState = OSAllocatedUnfairLock<LibraryCatalogSlowStatementLog?>(initialState: nil)

    /// 装上(或用 nil 卸掉)慢语句日志。只对之后准备的连接生效:在打开目录之前装;连接池里的读连接是第一次用到时
    /// 才开的,所以稍晚一点装也跟得上它们,但已经开着的连接不会补装。
    public static func setSlowStatementLog(_ log: LibraryCatalogSlowStatementLog?) {
        slowStatementLogState.withLock { $0 = log }
    }

    /// 在一条刚准备好的连接上按当前的设置注册语句计时;没装就什么也不做。
    ///
    /// GRDB 每条连接只留一个跟踪回调,慢语句计时(`.profile`)与 DEBUG 下的「主线程上的连接池读」记录(`.statement`)
    /// 合在同一个回调里。
    static func traceSlowStatements(on db: Database, connection: String) {
        let configured = slowStatementLogState.withLock { $0 }
        #if DEBUG
        // 只看连接池的读连接(写连接也叫 "pool",它的配置不是只读)。
        let watchesMainThread = connection == "pool" && db.configuration.readonly
        #else
        let watchesMainThread = false
        #endif
        guard configured != nil || watchesMainThread else { return }
        var options: Database.TracingOptions = []
        if configured != nil { options.insert(.profile) }
        if watchesMainThread { options.insert(.statement) }
        db.trace(options: options) { event in
            if let configured, case let .profile(statement, duration) = event, duration >= configured.threshold {
                configured.log(connection, duration * 1_000, statement.sql)
            }
            #if DEBUG
            if watchesMainThread, Thread.isMainThread, case let .statement(statement) = event {
                recordMainThreadPooledStatement(statement.sql)
            }
            #endif
        }
    }

    #if DEBUG
    private static let mainThreadPooledStatements = OSAllocatedUnfairLock<[String]?>(initialState: nil)

    /// 测试:设成空数组之后记下主线程上在连接池读连接里跑的每条语句(带占位符的文本,不含绑定的值);nil 不记。
    /// 主线程在连接池里等读连接,等的就是这些语句:扫描入库的一批里不该有。
    public static var mainThreadPooledStatementsForTesting: [String]? {
        get { mainThreadPooledStatements.withLock { $0 } }
        set { mainThreadPooledStatements.withLock { $0 = newValue } }
    }

    private static func recordMainThreadPooledStatement(_ sql: String) {
        mainThreadPooledStatements.withLock { $0?.append(String(sql.prefix(160))) }
    }
    #endif
}
