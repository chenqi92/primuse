import Foundation

/// Device-local libraries are backed by a sandbox path, security-scoped
/// bookmark, or platform media database. Their configuration cannot be opened
/// on another device, so it must stay out of both granular CloudKit records and
/// the CloudKit library snapshot.
public enum MusicSourceCloudSyncPolicy {
    public static func isDeviceLocal(_ source: MusicSource) -> Bool {
        source.type.category == .local
    }

    public static func isEligible(_ source: MusicSource) -> Bool {
        !isDeviceLocal(source)
    }

    public static func eligibleSources(_ sources: [MusicSource]) -> [MusicSource] {
        sources.filter(isEligible)
    }

    public static func deviceLocalSourceIDs(in sources: [MusicSource]) -> Set<String> {
        Set(sources.lazy.filter(isDeviceLocal).map(\.id))
    }

    /// Cross-device library snapshots must not carry songs whose backing path
    /// exists only inside one device's sandbox, security scope, or media DB.
    public static func eligibleSongs(
        _ songs: [Song],
        sources: [MusicSource]
    ) -> [Song] {
        let excludedSourceIDs = deviceLocalSourceIDs(in: sources)
        guard !excludedSourceIDs.isEmpty else { return songs }
        return songs.filter { !excludedSourceIDs.contains($0.sourceID) }
    }

    public static func foreignDeviceLocalSourceIDs(
        in sources: [MusicSource],
        ownedSourceIDs: Set<String>
    ) -> Set<String> {
        Set(sources.lazy.filter { source in
            isDeviceLocal(source) && !ownedSourceIDs.contains(source.id)
        }.map(\.id))
    }
}

// MARK: - Per-device source settings

/// 一个音乐源在这台设备上的设置。启用与否就是本机 sources.json 里的 `MusicSource.isEnabled`,
/// 只在这台设备上生效;这里记的是与它配套、同样不出设备的几项。
public struct MusicSourceDeviceSetting: Codable, Equatable, Sendable {
    /// 同步配置(CloudKit 记录、整库快照)里的那份 `isEnabled`。本机往外写源配置时写回
    /// 这个值,还认这个字段的旧版本就不会被这台设备的启用选择带着改。
    public var syncedIsEnabled: Bool
    /// 关掉后这台设备不再上传、也不再套用这个源的配置(连同删除);云端已有的那份不动。
    public var syncsViaICloud: Bool
    /// 关着期间收到的最新一份远端配置(可能是墓碑),重新打开时按原有规则合并。
    public var parkedRemote: MusicSource?
    /// 关掉那一刻本机这行的时钟。重新打开时没收到过远端配置,就靠它判断本机期间改没改过。
    public var localClockAtOptOut: Date?

    public init(
        syncedIsEnabled: Bool,
        syncsViaICloud: Bool = true,
        parkedRemote: MusicSource? = nil,
        localClockAtOptOut: Date? = nil
    ) {
        self.syncedIsEnabled = syncedIsEnabled
        self.syncsViaICloud = syncsViaICloud
        self.parkedRemote = parkedRemote
        self.localClockAtOptOut = localClockAtOptOut
    }

    private enum CodingKeys: String, CodingKey {
        case syncedIsEnabled, syncsViaICloud, parkedRemote, localClockAtOptOut
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        syncedIsEnabled = try c.decodeIfPresent(Bool.self, forKey: .syncedIsEnabled) ?? true
        syncsViaICloud = try c.decodeIfPresent(Bool.self, forKey: .syncsViaICloud) ?? true
        // 存着的远端配置读不出来(更新的版本写的)就当没收到过,别让整份设置读不出来。
        parkedRemote = (try? c.decodeIfPresent(MusicSource.self, forKey: .parkedRemote)) ?? nil
        localClockAtOptOut = try c.decodeIfPresent(Date.self, forKey: .localClockAtOptOut)
    }
}

/// 重新打开一个源的 iCloud 同步时要做的两件事。
public struct MusicSourceSyncRejoinPlan: Equatable, Sendable {
    /// 关着期间收到的远端配置,先按原有规则(较新的为准、删除优先于未明确恢复的修改)并进本机。
    public var remoteToMerge: MusicSource?
    /// 本机这份比云端新,或者云端从来没有过它,要传上去。
    public var uploadsLocal: Bool

    public init(remoteToMerge: MusicSource?, uploadsLocal: Bool) {
        self.remoteToMerge = remoteToMerge
        self.uploadsLocal = uploadsLocal
    }
}

/// 全部音乐源在这台设备上的设置,存在本机 `source-device-settings.json`,从不同步。
public struct MusicSourceDeviceSettings: Codable, Equatable, Sendable {
    public static let fileName = "source-device-settings.json"

    public var entries: [String: MusicSourceDeviceSetting]

    public init(entries: [String: MusicSourceDeviceSetting] = [:]) {
        self.entries = entries
    }

    public func syncsViaICloud(_ sourceID: String) -> Bool {
        entries[sourceID]?.syncsViaICloud ?? true
    }

    public var optedOutSourceIDs: Set<String> {
        Set(entries.lazy.filter { !$0.value.syncsViaICloud }.map(\.key))
    }

    /// 升级到按设备启用的那一次(以及每个第一次见到的源):还没有记录的源,以它现在的启用
    /// 状态作为同步值。本机的启用状态本来就是同步来的这个值,所以升级不会翻转任何一个源。
    @discardableResult
    public mutating func seed(from sources: [MusicSource]) -> Bool {
        var changed = false
        for source in sources where entries[source.id] == nil {
            entries[source.id] = MusicSourceDeviceSetting(syncedIsEnabled: source.isEnabled)
            changed = true
        }
        return changed
    }

    /// 同步配置里的启用状态变了(远端那份落地、本机新建)。
    @discardableResult
    public mutating func noteSyncedIsEnabled(_ value: Bool, for sourceID: String) -> Bool {
        if var entry = entries[sourceID] {
            guard entry.syncedIsEnabled != value else { return false }
            entry.syncedIsEnabled = value
            entries[sourceID] = entry
        } else {
            entries[sourceID] = MusicSourceDeviceSetting(syncedIsEnabled: value)
        }
        return true
    }

    /// 往 iCloud 写的那份:启用状态换成同步值,本机的启用选择不出设备。
    public func outgoing(_ source: MusicSource) -> MusicSource {
        guard let synced = entries[source.id]?.syncedIsEnabled,
              synced != source.isEnabled else { return source }
        var copy = source
        copy.isEnabled = synced
        return copy
    }

    /// 整库快照里的源清单。这台设备关了同步的源不写本机这行;服务器上原来有它就原样
    /// 带上,别的设备照旧看得到,也不会被当成删掉。
    public func outgoingSnapshotSources(
        _ local: [MusicSource],
        carryingRemote remote: [MusicSource] = []
    ) -> [MusicSource] {
        let optedOut = optedOutSourceIDs
        var result = local.compactMap { source -> MusicSource? in
            optedOut.contains(source.id) ? nil : outgoing(source)
        }
        guard !optedOut.isEmpty else { return result }
        var carried = Set<String>()
        for row in remote where optedOut.contains(row.id) && carried.insert(row.id).inserted {
            result.append(row)
        }
        return result
    }

    /// 远端或快照里的一行落到本机:本机已有这行就保留这台设备的启用状态,新来的行先用
    /// 同步来的值。
    public static func applyingLocalEnablement(
        to incoming: MusicSource,
        local: MusicSource?
    ) -> MusicSource {
        guard let local, local.isEnabled != incoming.isEnabled else { return incoming }
        var merged = incoming
        merged.isEnabled = local.isEnabled
        return merged
    }

    /// 关着同步时收到的远端配置:只留最新的一份。
    @discardableResult
    public mutating func park(_ remote: MusicSource) -> Bool {
        var entry = entries[remote.id] ?? MusicSourceDeviceSetting(
            syncedIsEnabled: remote.isEnabled,
            syncsViaICloud: false
        )
        if let parked = entry.parkedRemote,
           MusicSourceLifecyclePolicy.winner(local: parked, remote: remote) == .local {
            return false
        }
        guard entry.parkedRemote != remote else { return false }
        entry.parkedRemote = remote
        entries[remote.id] = entry
        return true
    }

    /// 打开或关掉一个源的 iCloud 同步。打开时返回要做的合并;没有变化时返回 nil。
    @discardableResult
    public mutating func setSyncsViaICloud(
        _ syncs: Bool,
        for sourceID: String,
        localRow: MusicSource?
    ) -> MusicSourceSyncRejoinPlan? {
        var entry = entries[sourceID] ?? MusicSourceDeviceSetting(
            syncedIsEnabled: localRow?.isEnabled ?? true
        )
        guard entry.syncsViaICloud != syncs else { return nil }
        if syncs {
            let plan = MusicSourceSyncRejoinPolicy.plan(local: localRow, setting: entry)
            entry.syncsViaICloud = true
            entry.parkedRemote = nil
            entry.localClockAtOptOut = nil
            entries[sourceID] = entry
            return plan
        }
        entry.syncsViaICloud = false
        entry.parkedRemote = nil
        entry.localClockAtOptOut = localRow.map(MusicSourceLifecyclePolicy.lifecycleClock)
        entries[sourceID] = entry
        return MusicSourceSyncRejoinPlan(remoteToMerge: nil, uploadsLocal: false)
    }

    // MARK: Persistence

    public static func load(from url: URL) -> MusicSourceDeviceSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MusicSourceDeviceSettings.self, from: data)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

/// 重新打开同步时本机与云端怎么合:关着期间收到过远端配置,就按原有规则比新旧;没收到过,
/// 本机这行在关掉之后改过(或者从没传上去过)才上传。只在这台设备上删掉的源不会因为重新
/// 打开而把删除传出去。
public enum MusicSourceSyncRejoinPolicy {
    public static func plan(
        local: MusicSource?,
        setting: MusicSourceDeviceSetting?
    ) -> MusicSourceSyncRejoinPlan {
        let parked = setting?.parkedRemote
        guard let local, !local.isDeleted else {
            return MusicSourceSyncRejoinPlan(remoteToMerge: parked, uploadsLocal: false)
        }
        if let parked {
            return MusicSourceSyncRejoinPlan(
                remoteToMerge: parked,
                uploadsLocal: MusicSourceLifecyclePolicy.winner(local: local, remote: parked) == .local
            )
        }
        let clockAtOptOut = setting?.localClockAtOptOut ?? .distantPast
        return MusicSourceSyncRejoinPlan(
            remoteToMerge: nil,
            uploadsLocal: MusicSourceLifecyclePolicy.lifecycleClock(local) > clockAtOptOut
        )
    }
}

/// Durable evidence that a source identifier was deleted. The optional full
/// tombstone lets CloudKit and snapshot sync continue publishing the deletion
/// after the user-facing row has been permanently removed.
public struct MusicSourceDeletionRecord: Codable, Identifiable, Equatable, Sendable {
    public static let fileName = "source-deletions.json"

    public var id: String
    public var deletedAt: Date
    public var tombstone: MusicSource?

    public init(id: String, deletedAt: Date, tombstone: MusicSource? = nil) {
        self.id = id
        self.deletedAt = deletedAt
        self.tombstone = tombstone
    }

    public init(tombstone: MusicSource) {
        self.id = tombstone.id
        self.deletedAt = tombstone.deletedAt ?? tombstone.modifiedAt
        self.tombstone = tombstone
    }
}

/// Pure lifecycle ordering shared by the local store, CloudKit conflict
/// resolution and snapshot merging.
public enum MusicSourceLifecyclePolicy {
    public enum Winner: Equatable, Sendable {
        case local
        case remote
    }

    public static func coalescing(
        current: MusicSourceDeletionRecord?,
        incoming: MusicSourceDeletionRecord
    ) -> MusicSourceDeletionRecord {
        guard let current else { return incoming }
        guard current.id == incoming.id else { return incoming }
        let deletedAt = max(current.deletedAt, incoming.deletedAt)
        var tombstone: MusicSource?
        if incoming.deletedAt.timeIntervalSinceReferenceDate >= current.deletedAt.timeIntervalSinceReferenceDate {
            tombstone = incoming.tombstone ?? current.tombstone
        } else {
            tombstone = current.tombstone ?? incoming.tombstone
        }
        if var normalized = tombstone {
            normalized.isDeleted = true
            normalized.deletedAt = deletedAt
            normalized.modifiedAt = max(normalized.modifiedAt, deletedAt)
            tombstone = normalized
        }
        return MusicSourceDeletionRecord(
            id: current.id,
            deletedAt: deletedAt,
            tombstone: tombstone
        )
    }

    /// 这一次删除或恢复记什么时间:一定要晚于上一次。上一次可能是另一台时钟走得快的设备记的,只取这台设备的现在,
    /// 刚恢复的又被删掉、刚删的又回来。
    public static func eventDate(now: Date = Date(), after previous: Date?) -> Date {
        guard let previous else { return now }
        return max(now, previous.addingTimeInterval(1))
    }

    /// An active row can supersede a deletion only when a user explicitly
    /// restored that exact source ID after the delete event.
    public static func isExplicitRestore(
        _ active: MusicSource,
        after deletion: MusicSourceDeletionRecord
    ) -> Bool {
        guard active.id == deletion.id,
              !active.isDeleted,
              let restoredAt = active.restoredAt else { return false }
        return restoredAt > deletion.deletedAt
    }

    public static func shouldSuppress(
        active: MusicSource,
        with deletion: MusicSourceDeletionRecord
    ) -> Bool {
        guard active.id == deletion.id else { return false }
        return !isExplicitRestore(active, after: deletion)
    }

    public static func winner(local: MusicSource, remote: MusicSource) -> Winner {
        if local.isDeleted != remote.isDeleted {
            let deleted = local.isDeleted ? local : remote
            let active = local.isDeleted ? remote : local
            let deletion = MusicSourceDeletionRecord(tombstone: deleted)
            let activeWins = isExplicitRestore(active, after: deletion)
            if activeWins {
                return local.isDeleted ? .remote : .local
            }
            return local.isDeleted ? .local : .remote
        }

        let localClock = lifecycleClock(local)
        let remoteClock = lifecycleClock(remote)
        return localClock > remoteClock ? .local : .remote
    }

    public static func lifecycleClock(_ source: MusicSource) -> Date {
        max(
            source.modifiedAt,
            max(source.deletedAt ?? .distantPast, source.restoredAt ?? .distantPast)
        )
    }
}
