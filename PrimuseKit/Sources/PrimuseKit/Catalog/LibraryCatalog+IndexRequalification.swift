import Foundation
import GRDB

/// 写入失败后的自愈(`healLocalizedIndexesAfterCorruptWrite`)一次拆掉并隔离全部六条本地化索引,因为错误里没有索引名、
/// 验证又要扫表几十秒。真机上只有两条(`album_title`、`song_sort_album`)真的不一致,另外四条留在隔离名单里要等到
/// 系统或语言变了,也就是几个月;没有 `song_sort_title` 之类的索引,整库按歌名排序在 Mac 上慢到 4.7 s,手机上更慢。
///
/// 所以自愈隔离下来的索引在后台再得到一次机会(重验),一条一条:
///   a. 一个写事务:从隔离名单拿掉、建索引、记成「已建、未验证」(`requalifyCurrent`)、次数加一;
///   b. 一条读连接上对它所在的表跑 `integrity_check`,只看点名这条索引的发现(与 `verifyLocalizedIndexesIfNeeded` 同一套归属);
///   c. 一个写事务:`requalifyCurrent` 还是它才处理(期间被自愈拆掉了就什么也不做);验证不过就拆掉并隔离(定论,
///      这个身份下不再给机会),不论过不过都从重验名单拿掉、清掉 `requalifyCurrent`。
/// 被杀在 a 与 c 之间:`requalifyCurrent` 还记着、索引在,下一轮从 b 接着做;被杀在 a 之前:什么也没变。
///
/// 一个索引在同一个身份下最多重验两次(`maximumRequalificationAttempts`):验证过了、之后又因一笔新标题让写入失败的索引
/// 不会无限重建。验证(`verifyLocalizedIndexesIfNeeded`)隔离的索引是已知不可用,不进名单。
/// 四个键与隔离名单同一个排序身份:身份变了(打开时拆索引那一步)一并作废。
extension LibraryCatalog.MetaKey {
    /// 重验状态对应的排序身份(`LibraryCatalog.collationIdentity(in:)`);与现在的身份不同就等于没有状态。
    static let requalifyIdentity = "localizedIndexes.requalify.identity"
    /// 等着重验的索引名,逗号分隔。
    static let requalifyNames = "localizedIndexes.requalify.names"
    /// 每条索引在这个身份下已经重验(重建)了几次,`名字=次数`,逗号分隔。
    static let requalifyAttempts = "localizedIndexes.requalify.attempts"
    /// 已建好、还没验证完的那一条;写入因索引损坏失败时它是头号嫌疑。
    static let requalifyCurrent = "localizedIndexes.requalify.current"
}

extension LibraryCatalog {
    /// 一个身份下一条索引最多重验几次(含被杀后接着做的那次,它不重复计数)。
    static let maximumRequalificationAttempts = 2

    /// 重验状态(`catalogMeta` 里四个键的内存形式)。
    struct IndexRequalificationState: Equatable, Sendable {
        var names: Set<String> = []
        var attempts: [String: Int] = [:]
        var current: String?

        /// 还能再给一次机会。
        func canOffer(_ name: String) -> Bool { attempts[name, default: 0] < LibraryCatalog.maximumRequalificationAttempts }
    }

    /// 一条索引重验的结果,给日志。
    public struct LocalizedIndexRequalification: Sendable, Equatable {
        public let name: String
        /// true:验证通过,索引回来了;false:没通过,已拆掉并隔离。
        public let restored: Bool
        /// 建索引的毫秒数;被杀后接着做的那条没有这一步,为 0。
        public let buildMilliseconds: Double
        public let checkMilliseconds: Double
        /// 没通过时 SQLite 的说明(不含标题、路径),通过时为 "-"。
        public let detail: String
    }

    private enum RequalificationStep {
        case build(String)
        case check(String)
    }

    private enum RequalificationBuildOutcome {
        case built, notNow, skipped
    }

    // MARK: - 状态

    /// 读重验状态;按别的身份记的就当没有。
    static func requalificationState(in db: Database) throws -> IndexRequalificationState {
        let identity = try collationIdentity(in: db)
        guard try metaValue(MetaKey.requalifyIdentity, in: db) == identity else { return IndexRequalificationState() }
        var state = IndexRequalificationState()
        if let raw = try metaValue(MetaKey.requalifyNames, in: db) {
            state.names = Set(raw.split(separator: ",").map(String.init)).intersection(LibraryCatalogSchema.localizedIndexNames)
        }
        if let raw = try metaValue(MetaKey.requalifyAttempts, in: db) {
            for item in raw.split(separator: ",") {
                let parts = item.split(separator: "=")
                guard parts.count == 2, let count = Int(parts[1]) else { continue }
                state.attempts[String(parts[0])] = count
            }
        }
        if let current = try metaValue(MetaKey.requalifyCurrent, in: db),
           LibraryCatalogSchema.localizedIndexNames.contains(current) {
            state.current = current
        }
        return state
    }

    /// 写重验状态(在调用方的写事务里)。什么都没有就把四个键都去掉。
    static func saveRequalificationState(_ state: IndexRequalificationState, in db: Database) throws {
        if state.names.isEmpty, state.attempts.isEmpty, state.current == nil {
            try removeRequalification(in: db)
            return
        }
        try setMeta(MetaKey.requalifyIdentity, try collationIdentity(in: db), in: db)
        try setMeta(MetaKey.requalifyNames, state.names.sorted().joined(separator: ","), in: db)
        try setMeta(
            MetaKey.requalifyAttempts,
            state.attempts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","),
            in: db
        )
        if let current = state.current {
            try setMeta(MetaKey.requalifyCurrent, current, in: db)
        } else {
            try removeMeta(MetaKey.requalifyCurrent, in: db)
        }
    }

    /// 身份变了:重验名单、次数与「已建未验证」记号都作废(与隔离名单一起,见 `clearIndexQuarantine`)。
    static func removeRequalification(in db: Database) throws {
        try removeMeta(MetaKey.requalifyIdentity, in: db)
        try removeMeta(MetaKey.requalifyNames, in: db)
        try removeMeta(MetaKey.requalifyAttempts, in: db)
        try removeMeta(MetaKey.requalifyCurrent, in: db)
    }

    /// 自愈新隔离的这些索引进重验名单;已经重验过两次的是定论,不再给机会。
    static func offerForRequalification(_ names: [String], in db: Database) throws {
        guard !names.isEmpty else { return }
        var state = try requalificationState(in: db)
        for name in names where state.canOffer(name) { state.names.insert(name) }
        try saveRequalificationState(state, in: db)
    }

    /// 这些索引是验证(不是写入失败)隔离的,已知不可用:从名单拿掉,正在「已建未验证」的也清掉记号。
    static func forgetRequalification(of names: [String], in db: Database) throws {
        var state = try requalificationState(in: db)
        guard !state.names.isEmpty || state.current != nil else { return }
        for name in names {
            state.names.remove(name)
            if state.current == name { state.current = nil }
        }
        try saveRequalificationState(state, in: db)
    }

    static func presentLocalizedIndexNames(in db: Database) throws -> Set<String> {
        try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
            .intersection(LibraryCatalogSchema.localizedIndexNames)
    }

    /// 导入还在跑、索引还留着没建(批量写入中)时不动索引(与验证同一个条件)。
    private static func requalificationMayRun(in db: Database) throws -> Bool {
        try metaValue(MetaKey.importState, in: db) != "running" && metaValue(MetaKey.sortIndexesDeferred, in: db) != "1"
    }

    /// 下一步要做什么;没有事做(或现在不该做)返回 nil。
    private func nextRequalificationStep() throws -> RequalificationStep? {
        try pool.read { db -> RequalificationStep? in
            guard try Self.requalificationMayRun(in: db) else { return nil }
            let state = try Self.requalificationState(in: db)
            // 已建未验证的优先:上一轮被杀在 a 与 c 之间,从 b 接着做。
            if let current = state.current { return .check(current) }
            let next = LibraryCatalogSchema.localizedIndexBuildOrder.first { state.names.contains($0) && state.canOffer($0) }
            return next.map { .build($0) }
        }
    }

    /// 后台还有没做完的重验。空闲维护按它决定要不要再来一轮。
    public func hasPendingIndexRequalification() throws -> Bool {
        try nextRequalificationStep() != nil
    }

    /// 现在还在的本地化索引名(给界面之外的诊断与测试)。
    public func existingLocalizedIndexNames() throws -> Set<String> {
        try pool.read { db in try Self.presentLocalizedIndexNames(in: db) }
    }

    // MARK: - 重验

    /// 把自愈隔离下来的本地化索引一条一条补回来并验证(见文件开头的 a、b、c)。返回这一轮处理完的每一条。
    ///
    /// 两条索引之间看 `isCancelled`,让路了就返回已做的;每一步都已落盘,下一轮空闲接着做。验证要对表跑 `integrity_check`
    /// (几十万首的歌曲表几十秒,不能中途打断),所以和验证一样只在后台队列上调用。
    /// `afterBuild` 在 a 提交之后、b 之前调用,它抛错就带着错退出,与此时被杀一样(测试用它模拟)。
    @discardableResult
    public func requalifyLocalizedIndexesIfNeeded(
        isCancelled: () -> Bool = { false },
        afterBuild: (String) throws -> Void = { _ in },
        onResult: (LocalizedIndexRequalification) -> Void = { _ in },
        onQuarantined: (LocalizedIndexQuarantine) -> Void = { _ in }
    ) throws -> [LocalizedIndexRequalification] {
        var results: [LocalizedIndexRequalification] = []
        // 每条索引最多两次、每次两步,另留几步给「被别处改动、跳过」的情形:循环有明确的上界。
        let maximumSteps = LibraryCatalogSchema.localizedIndexBuildOrder.count * 2 * Self.maximumRequalificationAttempts + 4
        for _ in 0..<maximumSteps {
            if isCancelled() { break }
            guard let step = try nextRequalificationStep() else { break }
            let name: String
            var buildMilliseconds = 0.0
            switch step {
            case .build(let target):
                let startedAt = ProcessInfo.processInfo.systemUptime
                switch try buildForRequalification(target) {
                case .notNow: return results
                case .skipped: continue
                case .built: break
                }
                buildMilliseconds = (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
                try afterBuild(target)
                name = target
            case .check(let target):
                name = target
            }
            let checkStartedAt = ProcessInfo.processInfo.systemUptime
            let finding = try checkRequalifiedIndex(name)
            let checkMilliseconds = (ProcessInfo.processInfo.systemUptime - checkStartedAt) * 1_000
            guard let restored = try settleRequalification(of: name, finding: finding) else { continue }
            let result = LocalizedIndexRequalification(
                name: name, restored: restored, buildMilliseconds: buildMilliseconds,
                checkMilliseconds: checkMilliseconds, detail: finding ?? "-"
            )
            results.append(result)
            onResult(result)
            if !restored {
                onQuarantined(LocalizedIndexQuarantine(name: name, reason: .verification, detail: finding ?? "-"))
            }
        }
        return results
    }

    /// a:从隔离名单拿掉、建索引、记成「已建未验证」、次数加一,同一个写事务(被杀就一起回滚)。
    /// 不去掉「已验证」记号:每条重验的索引都单独验证过,别的索引没有变。
    private func buildForRequalification(_ name: String) throws -> RequalificationBuildOutcome {
        try pool.write { db -> RequalificationBuildOutcome in
            guard try Self.requalificationMayRun(in: db) else { return .notNow }
            var state = try Self.requalificationState(in: db)
            guard state.current == nil, state.names.contains(name), state.canOffer(name),
                  let index = LibraryCatalogSchema.localizedIndexes.first(where: { $0.name == name }) else { return .skipped }
            var quarantined = try Self.quarantinedIndexNames(in: db)
            quarantined.remove(name)
            try Self.setMeta(MetaKey.indexQuarantineNames, quarantined.sorted().joined(separator: ","), in: db)
            try Self.setMeta(MetaKey.indexQuarantineIdentity, try Self.collationIdentity(in: db), in: db)
            // IF NOT EXISTS:索引已经在(别的路径补上了)就什么也不做,照样验证。
            try db.execute(sql: index.sql)
            state.current = name
            state.attempts[name, default: 0] += 1
            try Self.saveRequalificationState(state, in: db)
            return .built
        }
    }

    /// b:在读连接上对这条索引所在的表跑 `integrity_check`,返回点名这条索引的第一条发现;没有返回 nil。
    /// 读连接看的是 WAL 快照,不挡写入。索引不在了(被自愈拆掉)也返回 nil,由 c 判断。
    private func checkRequalifiedIndex(_ name: String) throws -> String? {
        let target = try pool.read { db -> IndexVerificationTarget? in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT tbl_name, rootpage FROM sqlite_master WHERE type = 'index' AND name = ?", arguments: [name]
            ) else { return nil }
            return IndexVerificationTarget(name: name, table: row["tbl_name"], rootPage: row["rootpage"])
        }
        guard let target else { return nil }
        let messages = try pool.read { db in
            try String.fetchAll(db, sql: "PRAGMA integrity_check(\"\(target.table)\")")
        }
        return Self.attribute(messages, to: [target]).failed[name]
    }

    /// c:`current` 还是它才处理。返回 nil:被别处改动了(自愈拆掉了它),什么也不记;true:通过;false:没通过、已隔离。
    private func settleRequalification(of name: String, finding: String?) throws -> Bool? {
        try pool.write { db -> Bool? in
            var state = try Self.requalificationState(in: db)
            guard state.current == name else { return nil }
            state.current = nil
            // 索引不在了(不该发生:自愈拆它时会清掉 current):只清记号,它留在名单里,下一轮重建(次数照算)。
            guard try Self.presentLocalizedIndexNames(in: db).contains(name) else {
                try Self.saveRequalificationState(state, in: db)
                return nil
            }
            state.names.remove(name)
            let snapshot = state
            state.names = state.names.filter { snapshot.canOffer($0) }
            if finding != nil {
                try Self.quarantineIndexes([name], in: db)
            }
            try Self.saveRequalificationState(state, in: db)
            return finding == nil
        }
    }
}
