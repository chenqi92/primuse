import CryptoKit
import Foundation

public enum MusicSourceScopeFingerprint {
    /// Canonical account and endpoint identity shared by scanning, server-scan
    /// coordination and durable offline provenance. Credentials are excluded;
    /// every route that can change the upstream byte namespace is included.
    public static func make(
        for source: MusicSource,
        directories: [String]? = nil,
        includeSourceID: Bool = false
    ) -> String {
        // 扫描循环每处理一次进度、取一次连接器都要核一遍; 同一份源配置结果不变,
        // 记住上一次的输入和结果, 免得每次都拼串、算哈希、逐字节格式化。
        let key = MemoKey(sourceID: source.id, directories: directories, includeSourceID: includeSourceID)
        if let cached = memoLock.withLock({ memo[key] }), cached.source == source {
            return cached.fingerprint
        }
        let fingerprint = compute(for: source, directories: directories, includeSourceID: includeSourceID)
        memoLock.withLock {
            if memo.count >= 64 { memo.removeAll(keepingCapacity: true) }
            memo[key] = MemoEntry(source: source, fingerprint: fingerprint)
        }
        return fingerprint
    }

    private struct MemoKey: Hashable {
        let sourceID: String
        let directories: [String]?
        let includeSourceID: Bool
    }

    private struct MemoEntry {
        let source: MusicSource
        let fingerprint: String
    }

    private static let memoLock = NSLock()
    nonisolated(unsafe) private static var memo: [MemoKey: MemoEntry] = [:]

    private static func compute(
        for source: MusicSource,
        directories: [String]?,
        includeSourceID: Bool
    ) -> String {
        var components: [String] = []
        if includeSourceID { components.append(source.id) }
        components.append(contentsOf: [
            source.type.rawValue,
            source.cloudAccountID ?? "",
            source.username?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "",
            source.connectionConfiguration != nil && source.type.supportsEndpointSpecificPath
                ? ""
                : (source.basePath ?? ""),
            source.shareName ?? "",
            source.exportPath ?? "",
        ])
        if let configuration = source.connectionConfiguration {
            for endpoint in [configuration.localEndpoint, configuration.publicEndpoint] {
                let normalized = endpoint?.normalized
                components.append(normalized?.host.lowercased() ?? "")
                components.append(normalized?.port.description ?? "")
                components.append(normalized?.useSsl == true ? "tls" : "plain")
                components.append(normalized?.pathPrefix ?? "")
            }
            components.append(configuration.remoteAccessMode.rawValue)
            components.append(configuration.vendorIdentifier?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            for route in configuration.additionalEndpoints {
                let endpoint = route.endpoint.normalized
                components.append(contentsOf: [
                    route.id.uuidString, endpoint.host.lowercased(), String(endpoint.port),
                    endpoint.useSsl ? "tls" : "plain", endpoint.pathPrefix ?? ""
                ])
            }
            if let selected = configuration.selectedRoute {
                components.append("selected=" + selected.rawValue)
            }
        } else {
            components.append(source.host?.lowercased() ?? "")
            components.append(source.port.map(String.init) ?? "")
            components.append(source.useSsl ? "tls" : "plain")
        }
        // 只在有绑定时追加:没有绑定的源指纹逐字节不变,已存的指纹不会失效。
        if let binding = source.palveniConnect {
            components.append("palveniConnect=" + binding.scopeIdentity)
        }
        if let directories {
            components.append(directories.sorted().joined(separator: "\u{1F}"))
        }
        let digest = SHA256.hash(
            data: Data(components.joined(separator: "\u{1E}").utf8)
        )
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Identity of the bytes a source exposes, independent of the route used
    /// to reach them. Adding or editing an alternate address (public endpoint,
    /// vendor remote) reaches the same account and the same content root, so
    /// it must not be mistaken for a credential rotation that invalidates
    /// trusted offline bytes.
    ///
    /// Deliberately excluded: host, port, TLS, remote-access mode and vendor
    /// identifier. Deliberately included: the content root, because a new
    /// WebDAV path prefix really does change which files a song identifier
    /// resolves to. For server-API sources the prefix is only part of the URL.
    public static func credentialScope(for source: MusicSource) -> String {
        credentialScope(for: source, explicitContentRoot: contentRoot(for: source))
    }

    /// Preserves `credentialScope` when editing routes on a multi-endpoint source
    /// as long as at least one configured route retains the previous `pathPrefix`.
    public static func credentialScope(
        for source: MusicSource,
        preservingPrevious previous: MusicSource?
    ) -> String {
        guard let previous,
              sharesAccountCredentialComponents(previous: previous, current: source) else {
            return credentialScope(for: source)
        }
        let currentRoots = configuredContentRoots(for: source)
        let previousPrimary = contentRoot(for: previous)
        if currentRoots.contains(previousPrimary) {
            return credentialScope(for: source, explicitContentRoot: previousPrimary)
        }
        if let shared = configuredContentRoots(for: previous)
            .intersection(currentRoots)
            .sorted()
            .first {
            return credentialScope(for: source, explicitContentRoot: shared)
        }
        return credentialScope(for: source)
    }

    public static func sharesCredentialScope(
        previous: MusicSource,
        current: MusicSource
    ) -> Bool {
        guard sharesAccountCredentialComponents(previous: previous, current: current) else {
            return false
        }
        return !configuredContentRoots(for: previous)
            .isDisjoint(with: configuredContentRoots(for: current))
    }

    public static func configuredContentRoots(for source: MusicSource) -> Set<String> {
        guard source.type.supportsEndpointSpecificPath else {
            return [source.basePath ?? ""]
        }
        guard source.type.endpointPathPrefixSelectsContent else {
            return [""]
        }
        guard let configuration = source.effectiveConnectionConfiguration else {
            return [source.basePath ?? ""]
        }
        var roots = Set<String>()
        for endpoint in [configuration.localEndpoint, configuration.publicEndpoint].compactMap({ $0 }) {
            roots.insert(endpoint.normalized.pathPrefix ?? "")
        }
        for route in configuration.additionalEndpoints {
            roots.insert(route.endpoint.normalized.pathPrefix ?? "")
        }
        return roots.isEmpty ? [source.basePath ?? ""] : roots
    }

    private static func sharesAccountCredentialComponents(
        previous: MusicSource,
        current: MusicSource
    ) -> Bool {
        accountCredentialComponents(for: previous) == accountCredentialComponents(for: current)
    }

    private static func accountCredentialComponents(for source: MusicSource) -> [String] {
        [
            source.id,
            source.type.rawValue,
            source.cloudAccountID ?? "",
            source.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            source.shareName ?? "",
            source.exportPath ?? "",
        ]
    }

    private static func credentialScope(
        for source: MusicSource,
        explicitContentRoot: String
    ) -> String {
        let components = accountCredentialComponents(for: source) + [explicitContentRoot]
        let digest = SHA256.hash(
            data: Data(components.joined(separator: "\u{1E}").utf8)
        )
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The legacy `basePath` and an endpoint's `pathPrefix` are the same value
    /// viewed through two storage layouts. Reading it through
    /// `effectiveConnectionConfiguration` keeps the answer stable when a source
    /// is upgraded from legacy host fields to an explicit multi-route
    /// configuration by the very edit that adds the second address.
    private static func contentRoot(for source: MusicSource) -> String {
        guard source.type.supportsEndpointSpecificPath else { return source.basePath ?? "" }
        // 群晖、飞牛、Subsonic、Jellyfin 这类走服务端接口的源，前缀只是反向代理
        // 地址的一段：只用 QuickConnect / FN Connect ID 与带前缀的地址之间切换时，
        // 读到的是同一个账号的同一份曲库。
        guard source.type.endpointPathPrefixSelectsContent else { return "" }
        guard let configuration = source.effectiveConnectionConfiguration else {
            return source.basePath ?? ""
        }
        let endpoint = configuration.localEndpoint ?? configuration.publicEndpoint
            ?? configuration.additionalEndpoints.first?.endpoint
        return endpoint?.normalized.pathPrefix ?? ""
    }
}

/// 一次音乐源编辑之后，扫描积累的同步索引（文件夹层级、增量游标、删除证据）
/// 是否仍描述同一份内容。
///
/// 只把确知不碰内容的字段排除在比较之外：名称、访问线路（主机 / 端口 / TLS、
/// 多线路配置、群晖与飞牛的连接方式、Palveni Connect 绑定）、显示与启用偏好，以及扫描回写的计数与时间。其余字段
/// 任何一个不同都按内容可能变了处理；账号与内容根另由 `credentialScope` 把关，
/// 因为多线路配置里的路径前缀就是内容根。
public enum SourceScanContentScopePolicy {
    public static func contentUnchanged(previous: MusicSource, current: MusicSource) -> Bool {
        guard previous.id == current.id,
              !previous.isDeleted,
              !current.isDeleted,
              MusicSourceScopeFingerprint.sharesCredentialScope(previous: previous, current: current) else {
            return false
        }
        return contentFields(of: previous) == contentFields(of: current)
    }

    /// 编辑只换了走哪条线路(手点卡片上的线路)、名称或扫描回写的计数与时间, 各条地址一字未动:
    /// 连的必然是同一台服务器。扫描检查点与分页暂存只在这种编辑之后接着用 —— 改了地址可能是
    /// 换了一台服务器, 半截暂存不能拼到另一份曲库上(同步状态按更宽的 `contentUnchanged` 留)。
    public static func onlyRouteChoiceChanged(previous: MusicSource, current: MusicSource) -> Bool {
        guard previous.id == current.id, !previous.isDeleted, !current.isDeleted else { return false }
        return routeChoiceFields(of: previous) == routeChoiceFields(of: current)
    }

    private static func routeChoiceFields(of source: MusicSource) -> MusicSource {
        var fields = source
        fields.name = ""
        fields.lastScannedAt = nil
        fields.songCount = 0
        fields.modifiedAt = .distantPast
        fields.scannedDirectoryDisplayNames = [:]
        if fields.connectionConfiguration != nil {
            // 选中的线路会投影到旧版的主机、端口、TLS 与路径前缀字段; 地址本身在配置里比。
            fields.connectionConfiguration?.selectedRoute = nil
            fields.host = nil
            fields.port = nil
            fields.useSsl = false
            if source.type.supportsEndpointSpecificPath { fields.basePath = nil }
        }
        return fields
    }

    private static func contentFields(of source: MusicSource) -> MusicSource {
        var fields = source
        if source.type.supportsEndpointSpecificPath {
            // 内容根由 credentialScope 核对；basePath 也可能只是当前线路投影出的前缀。
            fields.basePath = nil
        }
        fields.name = ""
        fields.host = nil
        fields.port = nil
        fields.useSsl = false
        fields.synologyConnectionMode = nil
        fields.fnMusicConnectionMode = nil
        fields.connectionConfiguration = nil
        fields.fnConnectGateway = nil
        fields.palveniConnect = nil
        fields.lastScannedAt = nil
        fields.songCount = 0
        fields.modifiedAt = .distantPast
        fields.scannedDirectoryDisplayNames = [:]
        fields.autoConnect = false
        fields.rememberDevice = false
        fields.isEnabled = true
        if let config = source.extraConfig, let data = config.data(using: .utf8),
           let directories = try? JSONDecoder().decode([String].self, from: data) {
            fields.extraConfig = MusicSource.encodeScannedDirectories(
                Array(Set(directories)).sorted(), into: nil, type: source.type
            )
        }
        return fields
    }
}

public enum SourceCatalogSnapshotPolicy {
    /// Compares authoritative snapshots without exposing pagination order.
    /// Duplicate IDs fail closed so malformed snapshots never become a no-op.
    public static func hasChanges(existing: [Song], candidate: [Song]) -> Bool {
        guard existing.count == candidate.count else { return true }

        var existingByID: [String: Song] = [:]
        existingByID.reserveCapacity(existing.count)
        for song in existing {
            guard existingByID.updateValue(song, forKey: song.id) == nil else {
                return true
            }
        }

        var candidateIDs = Set<String>()
        candidateIDs.reserveCapacity(candidate.count)
        for song in candidate {
            guard candidateIDs.insert(song.id).inserted,
                  existingByID[song.id] == song else {
                return true
            }
        }
        return false
    }
}

/// Stable identity for Synology File Station rows. Dedicated and generic
/// scanners must use the same value so an in-flight metadata result cannot be
/// applied after a same-path, same-size file was replaced.
public enum SynologyFileRevisionPolicy {
    public static func revision(size: Int64, modifiedDate: Date?) -> String? {
        guard let modifiedDate else { return nil }
        return "synology:\(size):\(Int64(modifiedDate.timeIntervalSince1970))"
    }
}

/// Reconciles a full-metadata server row with device-local enrichment. A
/// stable remote file follows the server's catalogue fields — a retag on the
/// server rarely changes size or mtime, so a changed value is itself the
/// signal — while lyrics, replay gain and local artwork stay intact. A real
/// content replacement adopts the new row. Explicit user edits win both ways.
public enum ServerSongCatalogMergePolicy {
    public static func mergedSnapshot(
        existing: [Song],
        candidate: [Song]
    ) -> [Song] {
        let existingByID = Dictionary(
            existing.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return candidate.map { incoming in
            guard let existing = existingByID[incoming.id] else { return incoming }
            return merged(existing: existing, incoming: incoming)
        }
    }

    public static func merged(existing: Song, incoming: Song) -> Song {
        mergingAddedDates(existing: existing, incoming: incoming,
                          into: mergedMetadata(existing: existing, incoming: incoming))
    }

    public static func normalizedAddedDate(_ date: Date) -> Date {
        // Library snapshots encode ISO 8601 dates with whole-second precision.
        Date(timeIntervalSinceReferenceDate: floor(date.timeIntervalSinceReferenceDate))
    }

    public static func mergingAddedDates(existing: Song, incoming: Song, into song: Song) -> Song {
        var refreshed = song
        refreshed.isExternal = incoming.isExternal ?? existing.isExternal
        refreshed.serverDateAdded = incoming.serverDateAdded ?? existing.serverDateAdded
        refreshed.serverAlbumDateAdded = incoming.serverAlbumDateAdded ?? existing.serverAlbumDateAdded
        refreshed.dateAdded = refreshed.serverDateAdded ?? existing.dateAdded
        return refreshed
    }

    private static func mergedMetadata(existing: Song, incoming: Song) -> Song {
        guard !contentChanged(existing: existing, incoming: incoming) else {
            return SongUserMetadataPolicy.preservingUserEdits(
                from: existing,
                in: incoming
            )
        }
        var refreshed = existing
        refreshed.serverCatalogAlbum = incoming.serverCatalogAlbum ?? existing.serverCatalogAlbum
        // Background enrichment only fills what the server leaves empty and
        // explicit edits are stamped, so an unstamped row's text is the
        // server's own and may follow it.
        let followsServerCatalog = existing.userMetadataEditedAt == nil
        // A placeholder title ("Unknown") is what the backfill replaces from
        // the file header; the server repeating it must not undo that.
        if followsServerCatalog,
           adoptsServerText(
               existing: existing.title,
               incoming: incoming.title,
               isUsable: { ServerCatalogMetadataInspectionPolicy.hasUsableTitle($0) }
           ) {
            refreshed.title = incoming.title
            if refreshed.title != existing.title { refreshed.titlePinyin = nil }
        }
        if followsServerCatalog,
           adoptsServerText(existing: existing.artistName, incoming: incoming.artistName) {
            refreshed.artistName = incoming.artistName
            refreshed.sourceArtistNames = incoming.sourceArtistNames
            if refreshed.artistName != existing.artistName { refreshed.artistPinyin = nil }
        } else if followsServerCatalog, incoming.artistName == existing.artistName,
                  let names = incoming.sourceArtistNames, names != existing.sourceArtistNames,
                  incoming.contentMetadata?.artistCredits != nil {
            // 显示署名可以没变，服务端的主艺人、成员和次序仍可能变了。
            refreshed.sourceArtistNames = names
        }
        if followsServerCatalog,
           adoptsServerText(existing: existing.albumTitle, incoming: incoming.albumTitle) {
            refreshed.albumTitle = incoming.albumTitle
            if refreshed.albumTitle != existing.albumTitle { refreshed.albumPinyin = nil }
        }
        if followsServerCatalog,
           adoptsServerText(
               existing: existing.albumArtistName,
               incoming: incoming.albumArtistName
           ) {
            refreshed.albumArtistName = incoming.albumArtistName
        }
        if followsServerCatalog,
           adoptsServerText(existing: existing.genre, incoming: incoming.genre) {
            refreshed.genre = incoming.genre
        }
        refreshed.trackNumber = catalogNumber(
            existing: existing.trackNumber,
            incoming: incoming.trackNumber,
            followsServer: followsServerCatalog
        )
        refreshed.discNumber = catalogNumber(
            existing: existing.discNumber,
            incoming: incoming.discNumber,
            followsServer: followsServerCatalog
        )
        refreshed.year = catalogNumber(
            existing: existing.year,
            incoming: incoming.year,
            followsServer: followsServerCatalog
        )
        if refreshed.duration <= 0 { refreshed.duration = incoming.duration }
        if refreshed.fileSize <= 0 { refreshed.fileSize = incoming.fileSize }
        if refreshed.bitRate == nil { refreshed.bitRate = incoming.bitRate }
        if refreshed.sampleRate == nil { refreshed.sampleRate = incoming.sampleRate }
        if refreshed.bitDepth == nil { refreshed.bitDepth = incoming.bitDepth }
        if refreshed.audioCodec == nil { refreshed.audioCodec = incoming.audioCodec }
        refreshed.contentMetadata = mergedRecordingMetadata(existing: existing, incoming: incoming)
        if refreshed.revision == nil { refreshed.revision = incoming.revision }
        if refreshed.lastModified == nil { refreshed.lastModified = incoming.lastModified }
        // Account-scoped server statistics can change while the media object
        // itself remains byte-for-byte identical. Always adopt the latest
        // catalogue value instead of treating it as device enrichment.
        refreshed.serverPlayCount = incoming.serverPlayCount
        // ReplayGain a server reports is what its own scan read from the file
        // (OpenSubsonic `replayGain`). A server that reports none leaves what
        // this device read from the file itself.
        if incoming.replayGainTrackGain != nil || incoming.replayGainTrackPeak != nil
            || incoming.replayGainAlbumGain != nil || incoming.replayGainAlbumPeak != nil {
            refreshed.replayGainTrackGain = incoming.replayGainTrackGain
            refreshed.replayGainTrackPeak = incoming.replayGainTrackPeak
            refreshed.replayGainAlbumGain = incoming.replayGainAlbumGain
            refreshed.replayGainAlbumPeak = incoming.replayGainAlbumPeak
        }
        if let libraryID = incoming.serverLibraryID { refreshed.serverLibraryID = libraryID }
        refreshed.serverFilePath = SongPathPresentationPolicy.catalogServerFilePath(
            existing: existing.serverFilePath, incoming: incoming.serverFilePath
        )
        if !incoming.filePath.isEmpty { refreshed.filePath = incoming.filePath }
        if refreshed.coverArtFileName == nil {
            refreshed.coverArtFileName = incoming.coverArtFileName
        } else if SourceArtworkPolicy.shouldAdoptServerReference(
            existing: existing.coverArtFileName, incoming: incoming.coverArtFileName
        ), let reference = incoming.coverArtFileName {
            // Text edits do not pin artwork. Only an explicit local choice
            // (or an unclassified legacy asset) takes precedence over the server.
            refreshed.coverArtFileName = reference
        }
        ServerChapterFilePolicy.followServer(&refreshed, existing: existing, incoming: incoming)
        return refreshed
    }

    private static func mergedRecordingMetadata(existing: Song, incoming: Song) -> SongContentMetadata? {
        var merged = SongContentMetadata.merging(previous: existing.contentMetadata, incoming: incoming.contentMetadata)
        guard let prior = existing.contentMetadata?.artistCredits, prior.contains(where: { $0.sourceArtistID == nil }),
              let metadata = incoming.contentMetadata, !metadata.isFileInspectionComplete,
              let linked = metadata.artistCredits, !linked.isEmpty,
              linked.allSatisfy({ $0.sourceArtistID?.isEmpty == false }),
              existing.sourceID == incoming.sourceID, existing.id == incoming.id, !existing.isCueTrack else { return merged }

        // 服务端给出带 ID 的新名单时，沿用文件 FEATURING / PERSONNEL 的独立角色。
        // 没有 ID 的普通 Artist 来源不明，不按名字把旧成员补回去。
        let roles = prior.filter { credit in
            guard credit.sourceArtistID == nil else { return false }
            let role = credit.role.trimmingCharacters(in: .whitespacesAndNewlines)
            return !role.isEmpty && role.caseInsensitiveCompare("Artist") != .orderedSame
        }
        if !roles.isEmpty { merged?.artistCredits = linked + roles }
        return merged
    }

    /// Server references are paths or URLs; artwork cached on this device is
    /// referenced by a bare file name.
    public static func isServerArtworkReference(_ reference: String?) -> Bool {
        reference?.contains("/") == true
    }

    /// Missing or garbled text is always replaced; otherwise a usable server
    /// value that differs wins.
    private static func adoptsServerText(
        existing: String?,
        incoming: String?,
        isUsable: (String) -> Bool = { !MediaMetadataTextRepair.isSuspicious($0) }
    ) -> Bool {
        if existing?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            || MediaMetadataTextRepair.isSuspicious(existing) {
            return true
        }
        guard let incoming,
              !incoming.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              isUsable(incoming) else { return false }
        return incoming != existing
    }

    private static func catalogNumber(
        existing: Int?,
        incoming: Int?,
        followsServer: Bool
    ) -> Int? {
        guard let existing else { return incoming }
        guard followsServer, let incoming, incoming > 0 else { return existing }
        return incoming
    }

    /// Legacy `.iso8601` song/checkpoint payloads discard fractional seconds.
    /// Only a whole-second value within the same second can be that persisted
    /// representation; two precise values or a crossed second still differ.
    public static func modificationTimeChanged(existing: Date?, incoming: Date?) -> Bool {
        guard let existing, let incoming, existing != incoming else { return false }
        let stored = existing.timeIntervalSince1970
        let listed = incoming.timeIntervalSince1970
        let storedSecond = floor(stored)
        let listedSecond = floor(listed)
        return storedSecond != listedSecond
            || (stored != storedSecond && listed != listedSecond)
    }

    public static func contentChanged(existing: Song, incoming: Song) -> Bool {
        if let replaced = ServerChapterFilePolicy.isReplaced(existing: existing, incoming: incoming) { return replaced }
        let sizeChanged = incoming.fileSize > 0
            && existing.fileSize > 0
            && incoming.fileSize != existing.fileSize
        let modifiedChanged = modificationTimeChanged(
            existing: existing.lastModified, incoming: incoming.lastModified
        )
        let revisionChanged: Bool = {
            guard let incomingRevision = incoming.revision,
                  let existingRevision = existing.revision else { return false }
            return incomingRevision != existingRevision
        }()
        let cueChanged = existing.cueSheetPath != incoming.cueSheetPath
            || existing.cueStartTime != incoming.cueStartTime
            || existing.cueEndTime != incoming.cueEndTime
        // 扫描按扩展名猜格式, 回填按文件签名修正格式 —— 两者对同一份字节给出
        // 不同答案是常态, 不是文件被换过。见 AudioFormat.describeSameBytes。
        let formatChanged = !AudioFormat.describeSameBytes(
            existing.fileFormat,
            incoming.fileFormat
        )
        return sizeChanged || modifiedChanged || revisionChanged
            || formatChanged || cueChanged
    }
}

public enum AutomaticOfflineDownloadDeferralReason: Sendable, Equatable {
    case applicationInactive
    case networkUndetermined
    case networkUnavailable
    case expensiveNetwork
    case constrainedNetwork
    case lowPower
    case thermalPressure
    case insufficientDiskSpace
    case playbackActive
    case playbackBuffering
}

public enum AutomaticOfflineDownloadEligibility: Sendable, Equatable {
    case allowed
    case deferred(AutomaticOfflineDownloadDeferralReason)
}

public enum AutomaticOfflineDownloadPolicy {
    public static let minimumFreeDiskBytes: Int64 = 512 * 1_024 * 1_024
    public static let diskHeadroomBytes: Int64 = 256 * 1_024 * 1_024

    public static func supportsSourceType(_ sourceType: MusicSourceType) -> Bool {
        sourceType != .appleMusic
    }

    public static func eligibility(
        applicationIsActive: Bool,
        hasDeterminedNetwork: Bool,
        isReachable: Bool,
        isExpensive: Bool,
        isConstrained: Bool,
        isLowPowerModeEnabled: Bool,
        hasSeriousThermalPressure: Bool,
        availableDiskBytes: Int64,
        expectedDownloadBytes: Int64,
        isPlaybackActive: Bool = false,
        isPlaybackBuffering: Bool
    ) -> AutomaticOfflineDownloadEligibility {
        guard applicationIsActive else { return .deferred(.applicationInactive) }
        guard hasDeterminedNetwork else { return .deferred(.networkUndetermined) }
        guard isReachable else { return .deferred(.networkUnavailable) }
        guard !isExpensive else { return .deferred(.expensiveNetwork) }
        guard !isConstrained else { return .deferred(.constrainedNetwork) }
        guard !isLowPowerModeEnabled else { return .deferred(.lowPower) }
        guard !hasSeriousThermalPressure else { return .deferred(.thermalPressure) }
        let requiredDiskBytes = max(
            minimumFreeDiskBytes,
            max(expectedDownloadBytes, 0) + diskHeadroomBytes
        )
        guard availableDiskBytes >= requiredDiskBytes else {
            return .deferred(.insufficientDiskSpace)
        }
        guard !isPlaybackActive else { return .deferred(.playbackActive) }
        guard !isPlaybackBuffering else { return .deferred(.playbackBuffering) }
        return .allowed
    }

    public static func requiredSongIDs(
        desiredSignatures: [String: String],
        completedSignatures: [String: String],
        missingSongIDs: Set<String>
    ) -> Set<String> {
        Set(desiredSignatures.compactMap { songID, signature in
            completedSignatures[songID] != signature || missingSongIDs.contains(songID)
                ? songID
                : nil
        })
    }

    /// An ordinary playback cache has no automatic provenance and may be
    /// adopted on first enable. A cache or partial transfer previously owned
    /// by this queue is reusable only for the exact same source/content
    /// signature, preventing account switches from adopting stale bytes.
    public static func canAdoptExistingFile(
        desiredSignature: String,
        completedSignature: String?,
        lastKnownSignature: String?,
        provenanceIsTrusted: Bool = false
    ) -> Bool {
        guard let provenance = completedSignature ?? lastKnownSignature else {
            return provenanceIsTrusted
        }
        return provenance == desiredSignature
    }

    public static func retryDelay(
        attemptCount: Int,
        authenticationRequired: Bool
    ) -> TimeInterval {
        let exponent = min(max(attemptCount, 1) - 1, 7)
        let transferBackoff = min(30 * (1 << exponent), 3_600)
        return TimeInterval(authenticationRequired ? max(transferBackoff, 900) : transferBackoff)
    }

    public static func requiresContentRefresh(
        desiredSignature: String,
        completedSignature: String?,
        lastKnownSignature: String?
    ) -> Bool {
        guard let provenance = completedSignature ?? lastKnownSignature else {
            return false
        }
        return provenance != desiredSignature
    }
}
