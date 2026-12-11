import Foundation
import PrimuseKit

extension ServerCatalogAutoRefreshCoordinator {
    struct SourceMarker: Codable, Sendable {
        var identityFingerprint: String
        var lastAppliedServerScanAt: Date?
        var itemCount: Int64?
        var lastCheckedAt: Date
        /// Content fingerprint for servers that keep no scan clock.
        var contentRevision: String?
        /// Where the next "saved since" count starts, on the server's clock
        /// when the server told us its time.
        var changeWindowStart: Date?
        /// Subsonic 系: 上次完整走查时整库专辑的指纹与走查完成的时间。服务器扫描过而专辑一张没变时,
        /// 这一轮不必把每首歌再拉一遍(见 `SubsonicAlbumDigestRefreshPolicy`)。旧版本存下的没有这两个键。
        var albumDigest: SubsonicAlbumCatalogDigest? = nil
        var albumDigestRecordedAt: Date? = nil
    }

    struct PersistedState: Codable, Sendable {
        var disabledSourceIDs: Set<String> = []
        var optedInSourceIDs: Set<String>?
        var lastFileRefreshAttemptAt: [String: Date]?
        var fileRefreshIntervalHours: [String: Int]?
        var lastProbeStartedAt: [String: Date]?
        var serverScanOnLaunchSourceIDs: Set<String>?
        var markers: [String: SourceMarker] = [:]
        /// 「服务端删掉的歌」选了「立即移除」的源。可选：旧版本存下的没有这个键。
        var immediateCatalogRemovalSourceIDs: Set<String>?
    }

    struct PendingMarker: Sendable {
        let identityFingerprint: String
        let serverScanAt: Date?
        let itemCount: Int64?
        let contentRevision: String?
        let changeWindowStart: Date?
        /// 走查开始前取的专辑指纹; 走查成功提交后记进标记。
        var albumDigest: SubsonicAlbumCatalogDigest? = nil
    }
}
