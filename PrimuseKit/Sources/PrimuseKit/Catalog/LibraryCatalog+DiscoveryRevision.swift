import Foundation
import GRDB

/// 推荐特征表(`DiscoveryFeatureTable`,歌曲模型不在内存里时从目录建)的键(R2)。
///
/// 目录的修订号每次有改动都动:补读的歌词、补的码率与回放增益、文件检查、服务器播放次数、扫描索引给的文件名……
/// 这些都不进特征表,却会让按修订号认的表整库重建一遍(50 万首十几秒)。这里另记一个只在表读的东西变了时才动的
/// 修订号:可见音乐的成员与先后(增、删、改名、换类别、停用 / 启用源、整库重建分组、导入)与每首读的那几项
/// (`DiscoveryFeatureFields`:id、标题、加入时间、时长、路径、源、有没有封面、专辑 / 艺人的 id 与名字、风格、年份)。
/// 拿不准的写一律算动(`bumpRevision` 默认)。
///
/// 记在 `catalogMeta` 的一个值里:最后记账时的目录修订号、表的修订号、表的修订号最后一次动的时刻。哪次写没经过这里
/// (旧版本 App 写过这个目录、漏了的写入路径),记账的修订号就对不上目录的修订号 —— 这时键退回目录修订号本身,下一次
/// 经过这里的写也一律算动,不会拿一份过时的表当成对的。
extension LibraryCatalog.MetaKey {
    static let discoveryRevision = "discovery.revision"
    /// 「专辑艺术家定没定案」这一遍读的东西最近一次变了的修订号，记法与上面那个相同。
    static let albumCreditRevision = "albumCredit.revision"
}

struct LibraryCatalogDiscoveryRevisionState: Equatable {
    /// 最后一次记账时的目录修订号。
    var tracked: Int64
    /// 表的修订号:最后一次让表变了的那次写之后的目录修订号。
    var discovery: Int64
    /// 那次写的时刻(`timeIntervalSinceReferenceDate`)。
    var changedAt: Double

    init(tracked: Int64, discovery: Int64, changedAt: Double) {
        self.tracked = tracked
        self.discovery = discovery
        self.changedAt = changedAt
    }

    init?(metaValue: String?) {
        guard let parts = metaValue?.split(separator: ":"), parts.count == 4, parts[0] == "1",
              let tracked = Int64(parts[1]), let discovery = Int64(parts[2]), let bits = UInt64(parts[3]) else { return nil }
        self.init(tracked: tracked, discovery: discovery, changedAt: Double(bitPattern: bits))
    }

    var metaValue: String { "1:\(tracked):\(discovery):\(changedAt.bitPattern)" }
}

/// 推荐特征表此刻的键,以及能不能落盘复用、目录最近一次让表变了是什么时候。
public struct LibraryCatalogDiscoveryKey: Sendable, Equatable {
    /// 表按它认:只在表读的东西变了时才动。
    public let revision: Int64
    /// 分组整库重建做到一半时的进度(各行的类别一批批在变,修订号要到最后才动):键随进度变。平时 nil。
    public let rebuildProgress: String?
    /// 认这份目录的那串字(目录文件、这次导入、折叠用的语言与系统、App 版本、表的格式):落盘的表只有这串字与键都
    /// 对得上才复用。导入没做完、分组整库重建做到一半、没要(`includingIdentity: false`)时 nil:这时建的表不落盘复用。
    public let identity: String?
    /// 表的修订号最后一次动的时刻;记账对不上(见上)时 nil。
    public let changedAt: Date?

    /// 在手的那份表与此刻的目录对得上(不看 `identity` 与 `changedAt`)。
    public func matches(_ other: LibraryCatalogDiscoveryKey) -> Bool {
        revision == other.revision && rebuildProgress == other.rebuildProgress
    }
}

extension LibraryCatalog {
    /// 推荐特征表此刻的键。一条语句读几行 meta;`includingIdentity` 时再看一次目录文件的文件号与建立时间。
    public func discoveryTableKey(includingIdentity: Bool = true) throws -> LibraryCatalogDiscoveryKey {
        let stamp = includingIdentity ? fileStamp() : nil
        return try reader.read { db in try Self.discoveryKey(fileStamp: stamp, in: db) }
    }

    /// 读一个版本里的键(建表的读事务里读,与读到的行是同一个版本)。
    static func discoveryKey(fileStamp: String?, in db: Database) throws -> LibraryCatalogDiscoveryKey {
        let keys = [MetaKey.revision, MetaKey.discoveryRevision, MetaKey.groupingRebuildPhase, MetaKey.groupingRebuildCursor,
                    MetaKey.importState, MetaKey.importStoreRevision, MetaKey.importedCount]
        var meta: [String: String] = [:]
        for row in try Row.fetchAll(
            db, sql: "SELECT key, value FROM catalogMeta WHERE key IN (\(placeholders(keys.count)))",
            arguments: StatementArguments(keys)
        ) {
            meta[row[0]] = row[1]
        }
        let content = meta[MetaKey.revision].flatMap(Int64.init) ?? 0
        if let phase = meta[MetaKey.groupingRebuildPhase] {
            return LibraryCatalogDiscoveryKey(
                revision: content, rebuildProgress: "\(phase)\u{1}\(meta[MetaKey.groupingRebuildCursor] ?? "")",
                identity: nil, changedAt: nil
            )
        }
        let state = LibraryCatalogDiscoveryRevisionState(metaValue: meta[MetaKey.discoveryRevision])
        let tracked = state?.tracked == content ? state : nil
        var identity: String?
        if let fileStamp, meta[MetaKey.importState] == nil || meta[MetaKey.importState] == "complete" {
            let bundle = Bundle.main
            identity = [
                "discovery-table-v1", fileStamp, meta[MetaKey.importStoreRevision] ?? "", meta[MetaKey.importedCount] ?? "",
                // 折叠(`DiscoveryFeatureText.normalized`)跟着当前语言,字符串比较跟着系统的 Unicode 版本;表的建法跟着 App 版本。
                Locale.current.identifier, ProcessInfo.processInfo.operatingSystemVersionString,
                bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            ].joined(separator: "|")
        }
        return LibraryCatalogDiscoveryKey(
            revision: tracked?.discovery ?? content, rebuildProgress: nil, identity: identity,
            changedAt: tracked.map { Date(timeIntervalSinceReferenceDate: $0.changedAt) }
        )
    }

    /// 目录修订号从 `previous` 动到 `next` 时记账:这次写动了表读的东西(`relevant`),或上次记账之后有写没经过这里,
    /// 表的修订号就跟着动到 `next`,记下此刻;否则表的修订号不动。`key`:记哪一份。
    static func noteInputRevision(_ key: String, previous: Int64, next: Int64, relevant: Bool, in db: Database) throws {
        let state = LibraryCatalogDiscoveryRevisionState(metaValue: try metaValue(key, in: db))
        let updated: LibraryCatalogDiscoveryRevisionState
        if let state, state.tracked == previous, !relevant {
            updated = LibraryCatalogDiscoveryRevisionState(tracked: next, discovery: state.discovery, changedAt: state.changedAt)
        } else {
            updated = LibraryCatalogDiscoveryRevisionState(
                tracked: next, discovery: next, changedAt: Date().timeIntervalSinceReferenceDate
            )
        }
        try setMeta(key, updated.metaValue, in: db)
    }

    // MARK: - Album credit verdict

    /// 「专辑艺术家定没定案」(`AlbumArtistInferencePolicy.unconfirmedAlbumArtistTrackIDs`)的依据。判出来的标记本来就落在
    /// `songMaintenance` 里,只是以前没记「按哪一份曲库判的」,每次启动都把整库走两遍。同一串字表示依据没变:目录文件、这次导入、
    /// 系统与 App 版本(折叠、判法跟着变)、专辑信息的修订号、有没有歌被要求重读过,再加上目录之外的输入 `context`。
    /// 导入没做完时 nil。要在开始走之前取:走的途中依据又变了,记下的就对不上,下次重判。
    public func albumCreditVerdictStamp(context: String) throws -> String? {
        let stamp = fileStamp()
        return try reader.read { db in
            let importState = try Self.metaValue(MetaKey.importState, in: db)
            guard importState == nil || importState == "complete" else { return nil }
            let content = try Self.revision(in: db)
            let state = LibraryCatalogDiscoveryRevisionState(metaValue: try Self.metaValue(MetaKey.albumCreditRevision, in: db))
            let credits = state.flatMap { $0.tracked == content ? $0.discovery : nil } ?? content
            let bundle = Bundle.main
            let parts: [String] = [
                "album-credit-v1", stamp,
                try Self.metaValue(MetaKey.importStoreRevision, in: db) ?? "",
                try Self.metaValue(MetaKey.importedCount, in: db) ?? "",
                ProcessInfo.processInfo.operatingSystemVersionString,
                bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                String(credits),
                try Self.metaValue(Self.albumArtistRereadMetaKey, in: db) ?? "0",
                context,
            ]
            return parts.joined(separator: "|")
        }
    }
}
