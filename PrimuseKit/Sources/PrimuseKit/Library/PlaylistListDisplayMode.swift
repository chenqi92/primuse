import Foundation

/// Display mode for the playlists overview screen (`List` vs `Covers` grid, #700).
public enum PlaylistListDisplayMode: String, CaseIterable, Sendable {
    case list
    case covers

    public static let storageKey = "primuse.library.playlists.displayMode.v1"

    public static func resolved(_ rawValue: String?) -> Self {
        guard let rawValue, let mode = Self(rawValue: rawValue) else { return .list }
        return mode
    }

    /// Formats a playlist's aggregate duration cleanly (`42 min`, `1 hr 18 min`, or `2 min`)
    /// without materializing individual songs.
    public static func formattedTotalDuration(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 1 else { return nil }
        let totalMinutes = max(1, Int((seconds / 60).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(totalMinutes)m"
    }
}
