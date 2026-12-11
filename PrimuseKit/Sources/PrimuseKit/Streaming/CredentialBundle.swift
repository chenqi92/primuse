import Foundation

/// 一个音乐源的凭据(按 sourceID 归档)。密码 / OAuth token / client 密钥都可能有,
/// 取决于源类型。经 CloudKit `encryptedValues` 端到端加密同步到 Apple TV。
public struct CredentialEntry: Codable, Sendable, Equatable {
    public var username: String?
    public var password: String?
    public var token: String?
    public var refreshToken: String?
    public var clientID: String?
    public var clientSecret: String?
    public var extra: [String: String]

    private enum CodingKeys: String, CodingKey {
        case username
        case password
        case token
        case refreshToken
        case clientID
        case clientSecret
        case extra
    }

    public init(username: String? = nil, password: String? = nil, token: String? = nil,
                refreshToken: String? = nil, clientID: String? = nil, clientSecret: String? = nil,
                extra: [String: String] = [:]) {
        self.username = username
        self.password = password
        self.token = token
        self.refreshToken = refreshToken
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.extra = extra
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        password = try container.decodeIfPresent(String.self, forKey: .password)
        token = try container.decodeIfPresent(String.self, forKey: .token)
        refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
        clientID = try container.decodeIfPresent(String.self, forKey: .clientID)
        clientSecret = try container.decodeIfPresent(String.self, forKey: .clientSecret)
        extra = try container.decodeIfPresent([String: String].self, forKey: .extra) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(username, forKey: .username)
        try container.encodeIfPresent(password, forKey: .password)
        try container.encodeIfPresent(token, forKey: .token)
        try container.encodeIfPresent(refreshToken, forKey: .refreshToken)
        try container.encodeIfPresent(clientID, forKey: .clientID)
        try container.encodeIfPresent(clientSecret, forKey: .clientSecret)
        try container.encode(extra, forKey: .extra)
    }

    public var isEmpty: Bool {
        (password ?? "").isEmpty
            && (token ?? "").isEmpty
            && (refreshToken ?? "").isEmpty
            && (clientID ?? "").isEmpty
            && (clientSecret ?? "").isEmpty
            && extra.isEmpty
    }

    public func toCredential(defaultUsername: String?) -> SourceCredential {
        SourceCredential(username: username ?? defaultUsername, password: password, token: token,
                         refreshToken: refreshToken, clientID: clientID, clientSecret: clientSecret, extra: extra)
    }
}

/// iPhone 局域网中继端点(Phase 3:本地/SMB/SFTP/NFS/WebDAV 等不可直连源经此播放)。
/// 由 iOS 中继服务启动时写入,随凭据包加密同步;TV 据此拼中继 URL。
public struct RelayEndpoint: Codable, Sendable, Equatable {
    public var host: String     // iPhone 局域网 IP
    public var port: Int
    public var token: String    // 会话令牌,中继服务校验
    public init(host: String, port: Int, token: String) {
        self.host = host
        self.port = port
        self.token = token
    }
}

/// 全部源的凭据集合,作为一个整体加密同步。
public struct CredentialBundle: Codable, Sendable, Equatable {
    public var version: Int
    public var entries: [String: CredentialEntry]   // sourceID → 凭据
    public var relay: RelayEndpoint?                 // iPhone 中继端点(可选)

    public init(version: Int = 1, entries: [String: CredentialEntry] = [:], relay: RelayEndpoint? = nil) {
        self.version = version
        self.entries = entries
        self.relay = relay
    }

    public func jsonData() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) -> CredentialBundle? {
        try? JSONDecoder().decode(CredentialBundle.self, from: data)
    }

    public func credential(for sourceID: String, defaultUsername: String?) -> SourceCredential? {
        entries[sourceID]?.toCredential(defaultUsername: defaultUsername)
    }
}

/// Credential snapshots are whole-bundle values. Keep the destructive choices
/// in a pure policy so CloudKit and tvOS apply the same rules:
///
/// - an empty local bundle removes local persistence; CloudKit writes the same
///   value as a change-tagged empty tombstone because record-ID-only deletion
///   cannot protect a credential concurrently added by another device;
/// - downloaded bundles merge with TV-local credentials, but entries for
///   sources that no longer exist (or are soft-deleted) are pruned;
/// - an unavailable download is represented by `nil` at the call site and must
///   never be converted into an empty authoritative bundle.
public enum CredentialSnapshotWriteAction: Sendable, Equatable {
    case saveRecord
    case deleteRecord
}

public enum CredentialBundlePolicy {
    public static func writeAction(for bundle: CredentialBundle) -> CredentialSnapshotWriteAction {
        bundle.entries.isEmpty && bundle.relay == nil ? .deleteRecord : .saveRecord
    }

    public static func pruning(
        _ bundle: CredentialBundle,
        activeSourceIDs: Set<String>
    ) -> CredentialBundle {
        var result = bundle
        result.entries = result.entries.filter { activeSourceIDs.contains($0.key) }
        return result
    }

    /// Incoming Cloud/LAN data wins for matching sources while current entries
    /// remain available for active TV-only sources that are absent upstream.
    public static func merging(
        current: CredentialBundle,
        incoming: CredentialBundle?,
        activeSourceIDs: Set<String>
    ) -> CredentialBundle {
        var result = current
        if let incoming {
            result.version = max(current.version, incoming.version)
            for (sourceID, entry) in incoming.entries {
                result.entries[sourceID] = entry
            }
            if let relay = incoming.relay {
                result.relay = relay
            }
        }
        return pruning(result, activeSourceIDs: activeSourceIDs)
    }

    /// 一台设备往云端传凭据包时与服务器现有的那份合并, 而不是整份替换:
    /// 上传方没有的源(别的设备独有的)、上传方钥匙串里读不到的密码, 都保留服务器
    /// 那份; 同一个源上传方能读到的字段以上传方为准。中继端点只有发布过它的那台
    /// 设备才能把它撤掉(`localOwnsRelay`), 别的设备(比如没有中继的 Mac)传包时
    /// 不能顺手把 iPhone 的中继删了。
    public static func mergingUpload(
        local: CredentialBundle,
        server: CredentialBundle?,
        localOwnsRelay: Bool
    ) -> CredentialBundle {
        guard let server else { return local }
        var result = local
        result.version = max(local.version, server.version)
        for (sourceID, serverEntry) in server.entries {
            guard var entry = local.entries[sourceID] else {
                result.entries[sourceID] = serverEntry
                continue
            }
            func fill(_ value: inout String?, from other: String?) {
                if (value ?? "").isEmpty, let other, !other.isEmpty { value = other }
            }
            fill(&entry.username, from: serverEntry.username)
            fill(&entry.password, from: serverEntry.password)
            fill(&entry.token, from: serverEntry.token)
            fill(&entry.refreshToken, from: serverEntry.refreshToken)
            fill(&entry.clientID, from: serverEntry.clientID)
            fill(&entry.clientSecret, from: serverEntry.clientSecret)
            for (key, value) in serverEntry.extra where (entry.extra[key] ?? "").isEmpty && !value.isEmpty {
                entry.extra[key] = value
            }
            result.entries[sourceID] = entry
        }
        if local.relay == nil, !localOwnsRelay {
            result.relay = server.relay
        }
        return result
    }

    /// 将一次成功的 OAuth 刷新窄化到单个 source。只覆盖刷新结果中确实存在的
    /// 字段，保留同一条目里的密码、client secret、provider extra，以及包内所有
    /// 其它源和 relay。CloudKit 冲突重放也使用这条纯策略，避免整包旧值回盖新值。
    public static func refreshingOAuthCredential(
        sourceID: String,
        credential: SourceCredential,
        in bundle: CredentialBundle
    ) -> CredentialBundle {
        var result = bundle
        var entry = result.entries[sourceID] ?? CredentialEntry()

        func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return value
        }

        if let value = nonEmpty(credential.username) { entry.username = value }
        if let value = nonEmpty(credential.password) { entry.password = value }
        if let value = nonEmpty(credential.token) { entry.token = value }
        if let value = nonEmpty(credential.refreshToken) { entry.refreshToken = value }
        if let value = nonEmpty(credential.clientID) { entry.clientID = value }
        if let value = nonEmpty(credential.clientSecret) { entry.clientSecret = value }
        for (key, value) in credential.extra where !key.isEmpty && !value.isEmpty {
            entry.extra[key] = value
        }
        if !entry.isEmpty { result.entries[sourceID] = entry }
        return result
    }

    /// 用户在拥有这份凭据的设备上改了某个源的登录信息之后,只替换凭据包里这一个源的条目;新条目为空
    /// (比如改成了访客)就删掉这一项。包内其它源和中继原样保留,CloudKit 冲突时在服务器胜出的那份上重放。
    public static func upserting(
        sourceID: String,
        entry: CredentialEntry?,
        in bundle: CredentialBundle
    ) -> CredentialBundle {
        var result = bundle
        if let entry, !entry.isEmpty {
            result.entries[sourceID] = entry
        } else {
            result.entries.removeValue(forKey: sourceID)
        }
        return result
    }

    public static func removing(
        sourceID: String,
        from bundle: CredentialBundle
    ) -> CredentialBundle {
        removing(sourceIDs: [sourceID], relayIfMatching: nil, from: bundle)
    }

    /// Replays a previously observed removal against the conflict winner. Only
    /// source IDs present in the original read are removed, so a credential
    /// concurrently added under a different ID survives. Relay cleanup is
    /// likewise conditional on the server still containing the observed value.
    public static func removing(
        sourceIDs: Set<String>,
        relayIfMatching observedRelay: RelayEndpoint?,
        from bundle: CredentialBundle
    ) -> CredentialBundle {
        var result = bundle
        for sourceID in sourceIDs {
            result.entries.removeValue(forKey: sourceID)
        }
        if let observedRelay, result.relay == observedRelay {
            result.relay = nil
        }
        return result
    }
}

/// iPhone / Mac 上一个源的登录信息改了之后,要不要马上把它在凭据包里的那一项推上去。
/// 测试进程、凭据同步关着、这台设备单独关了这个源的同步、源已删除或只属于本机时都不推。
public enum CredentialBundlePushPolicy {
    public static func shouldPush(
        source: MusicSource?,
        credentialsSyncEnabled: Bool,
        optedOut: Bool,
        isTestProcess: Bool
    ) -> Bool {
        guard !isTestProcess, credentialsSyncEnabled, !optedOut,
              let source, !source.isDeleted else { return false }
        return MusicSourceCloudSyncPolicy.isEligible(source)
    }
}

/// Durable intent captured when a source becomes a tombstone. The source row
/// may be removed locally before the delayed cleanup runs, so the intent keeps
/// the complete tombstone needed by snapshot synchronization as well as the three
/// independently retryable remote operations.
public struct SourceCloudCleanupIntent: Codable, Equatable, Sendable {
    public var tombstone: MusicSource
    public var needsMusicSourceTombstoneUpload: Bool
    public var needsSourceSnapshotUpload: Bool
    public var needsCredentialRemoval: Bool

    public init(
        tombstone: MusicSource,
        needsMusicSourceTombstoneUpload: Bool = true,
        needsSourceSnapshotUpload: Bool = true,
        needsCredentialRemoval: Bool = true
    ) {
        self.tombstone = tombstone
        self.needsMusicSourceTombstoneUpload = needsMusicSourceTombstoneUpload
        self.needsSourceSnapshotUpload = needsSourceSnapshotUpload
        self.needsCredentialRemoval = needsCredentialRemoval
    }

    private enum CodingKeys: String, CodingKey {
        case tombstone
        case needsMusicSourceTombstoneUpload
        case needsSourceSnapshotUpload
        case needsCredentialRemoval
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tombstone = try container.decode(MusicSource.self, forKey: .tombstone)
        // Journals written by older builds never confirmed the individual
        // MusicSource record, so migrate them to a pending tombstone upload.
        needsMusicSourceTombstoneUpload = try container.decodeIfPresent(
            Bool.self,
            forKey: .needsMusicSourceTombstoneUpload
        ) ?? true
        needsSourceSnapshotUpload = try container.decode(Bool.self, forKey: .needsSourceSnapshotUpload)
        needsCredentialRemoval = try container.decode(Bool.self, forKey: .needsCredentialRemoval)
    }
}

/// Pure state transitions for the persisted source-cleanup journal.
public enum SourceCloudCleanupPolicy {
    /// Coalesces repeated soft/permanent-delete signals without losing a newer
    /// tombstone or a still-pending half of the remote cleanup.
    public static func coalescing(
        current: SourceCloudCleanupIntent?,
        tombstone: MusicSource
    ) -> SourceCloudCleanupIntent? {
        guard tombstone.isDeleted else { return current }
        guard MusicSourceCloudSyncPolicy.isEligible(tombstone) else { return nil }
        guard let current else {
            return SourceCloudCleanupIntent(tombstone: tombstone)
        }

        var result = current
        if sourceClock(tombstone).timeIntervalSinceReferenceDate >= sourceClock(current.tombstone).timeIntervalSinceReferenceDate {
            result.tombstone = tombstone
        }
        result.needsMusicSourceTombstoneUpload = true
        result.needsSourceSnapshotUpload = true
        result.needsCredentialRemoval = true
        return result
    }

    /// A newer restore supersedes an older delete intent. A missing local row
    /// does not: that is the normal permanent-delete race this journal covers.
    public static func isSuperseded(
        _ intent: SourceCloudCleanupIntent,
        by currentSource: MusicSource?
    ) -> Bool {
        guard let currentSource, !currentSource.isDeleted else { return false }
        return MusicSourceLifecyclePolicy.isExplicitRestore(
            currentSource,
            after: MusicSourceDeletionRecord(tombstone: intent.tombstone)
        )
    }

    /// Applies independently observed remote results. Returning nil means all
    /// durable operations completed and the journal row may be removed.
    public static func applying(
        musicSourceTombstoneUploaded: Bool,
        sourceSnapshotUploaded: Bool,
        credentialRemoved: Bool,
        to intent: SourceCloudCleanupIntent
    ) -> SourceCloudCleanupIntent? {
        var result = intent
        if musicSourceTombstoneUploaded {
            result.needsMusicSourceTombstoneUpload = false
        }
        if sourceSnapshotUploaded {
            result.needsSourceSnapshotUpload = false
        }
        if credentialRemoved {
            result.needsCredentialRemoval = false
        }
        return result.needsMusicSourceTombstoneUpload
            || result.needsSourceSnapshotUpload
            || result.needsCredentialRemoval
            ? result
            : nil
    }

    private static func sourceClock(_ source: MusicSource) -> Date {
        MusicSourceLifecyclePolicy.lifecycleClock(source)
    }
}

/// Apple TV 每次引导都会拉云端快照。以前拉到什么装什么: 云端记录没变也整份重装一遍,
/// 局域网刚直传过来的新曲库也会被云端那份旧的盖回去。装不装由这里决定。
public enum TVCloudSnapshotInstallPolicy {
    public enum Disposition: Equatable, Sendable {
        /// 云端快照有变化, 装。
        case install
        /// 与本机上次装好的是同一份, 不必重装。
        case alreadyInstalled
        /// 本机在云端这份之后又经局域网直传装过更新的库, 云端这份旧的不装。
        case olderThanLANTransfer
    }

    public static func disposition(
        cloudChangeTag: String?,
        installedChangeTag: String?,
        cloudModifiedAt: Date?,
        lastLANInstallAt: Date?
    ) -> Disposition {
        if let cloudChangeTag, cloudChangeTag == installedChangeTag {
            return .alreadyInstalled
        }
        if let cloudModifiedAt, let lastLANInstallAt, lastLANInstallAt > cloudModifiedAt {
            return .olderThanLANTransfer
        }
        return .install
    }

    /// CloudKit `credential-snapshot` 的安装判定:本机经局域网扫码直传过凭据时,
    /// 云端凭据记录必须有明确修改时刻且晚于那次扫码(否则 iCloud 空间已满导致云端凭据停留在旧版本时,
    /// 兜底重拉会把刚扫码收到的新令牌盖回去)。
    public static func credentialDisposition(
        cloudChangeTag: String?,
        installedChangeTag: String?,
        cloudModifiedAt: Date?,
        lastLANCredentialInstallAt: Date?
    ) -> Disposition {
        if let cloudChangeTag, cloudChangeTag == installedChangeTag {
            return .alreadyInstalled
        }
        if let lastLANCredentialInstallAt {
            guard let cloudModifiedAt, cloudModifiedAt > lastLANCredentialInstallAt else {
                return .olderThanLANTransfer
            }
        }
        return .install
    }
}
