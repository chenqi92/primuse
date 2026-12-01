import Foundation

/// Strategy for batch-filling missing album and artist insights.
public enum LibraryInsightBatchMode: String, Codable, Hashable, Sendable, CaseIterable {
    /// Try source metadata (NFO/server), then public sources (Wikipedia/Last.fm), then AI fallback.
    case publicSourcesThenAI
    /// Only read source metadata and public sources (Wikipedia/Last.fm); never consumes AI quota.
    case publicSourcesOnly
    /// Read source metadata, then ask AI directly (legacy behavior).
    case aiOnly

    public var usesPublicSources: Bool {
        self == .publicSourcesThenAI || self == .publicSourcesOnly
    }

    public var usesAI: Bool {
        self == .publicSourcesThenAI || self == .aiOnly
    }

    public static func defaultMode(aiAvailable: Bool) -> LibraryInsightBatchMode {
        aiAvailable ? .publicSourcesThenAI : .publicSourcesOnly
    }
}
