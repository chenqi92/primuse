import Foundation
import PrimuseKit

struct TVServerCatalogMarker: Codable, Sendable {
    var identityFingerprint: String
    var lastAppliedServerScanAt: Date?
    var itemCount: Int64?
    var contentRevision: String?
    var changeWindowStart: Date?
    var lastCheckedAt: Date

    private static let serverCatalogMarkersKey = "tv.serverCatalogAutoRefresh.v1"
    private static let probePrefix = "tv.serverCatalogProbe.v1."

    /// 与成功入库的标记分开保存。失败后重启仍要等，换账号则可以立刻检查。
    static func recordProbe(for source: MusicSource, in defaults: UserDefaults, at date: Date = Date()) {
        let identity = ServerCatalogAutoRefreshPolicy.routeIndependentIdentity(for: source)
        // 入库时间按 ISO 8601 整秒保存，两者用同一精度。
        defaults.set([identity: date.timeIntervalSince1970.rounded(.down)], forKey: probePrefix + source.id)
    }

    static func forgetProbe(_ id: String, in defaults: UserDefaults) {
        defaults.removeObject(forKey: probePrefix + id)
    }

    static func shouldDefer(
        _ source: MusicSource, marker: Self?, changed: Bool, defaults: UserDefaults, now: Date = Date()
    ) -> Bool {
        let policy = ServerCatalogAutoRefreshPolicy.self
        let identity = policy.routeIndependentIdentity(for: source)
        let attempt = (defaults.dictionary(forKey: probePrefix + source.id)?[identity] as? Double).map(Date.init(timeIntervalSince1970:))
        let checked = marker.flatMap { policy.recordedIdentityMatches($0.identityFingerprint, source: source) ? $0.lastCheckedAt : nil }
        if changed, !policy.hasUnconfirmedAttempt(lastScannedAt: source.lastScannedAt, lastCheckedAt: checked, lastAttemptAt: attempt) {
            return false
        }
        return policy.remainingCheckDelay(trigger: .foreground, lastScannedAt: nil, lastCheckedAt: checked,
                                          lastAttemptAt: attempt, interval: .onAppOpen, now: now) > 0
    }

    static func load(from defaults: UserDefaults) -> [String: TVServerCatalogMarker] {
        guard let data = defaults.data(forKey: Self.serverCatalogMarkersKey) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let markers = (try? decoder.decode([String: TVServerCatalogMarker].self, from: data)) ?? [:]
        return markers
    }

    static func persist(_ markers: [String: TVServerCatalogMarker], to defaults: UserDefaults) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(markers) {
            defaults.set(data, forKey: Self.serverCatalogMarkersKey)
        }
    }
}
