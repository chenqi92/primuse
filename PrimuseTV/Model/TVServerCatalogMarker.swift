import Foundation

struct TVServerCatalogMarker: Codable, Sendable {
    var identityFingerprint: String
    var lastAppliedServerScanAt: Date?
    var itemCount: Int64?
    var contentRevision: String?
    var changeWindowStart: Date?
    var lastCheckedAt: Date

    private static let serverCatalogMarkersKey = "tv.serverCatalogAutoRefresh.v1"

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
