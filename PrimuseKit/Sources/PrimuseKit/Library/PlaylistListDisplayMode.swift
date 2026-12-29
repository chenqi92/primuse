import Foundation

/// Display mode for the playlists overview screen (`List` vs `Covers` grid, #700 / #730).
public enum PlaylistListDisplayMode: String, CaseIterable, Sendable {
    case list
    case covers

    public struct CoversGridLayout: Equatable, Sendable {
        public let columns: Int
        public let cellWidth: Double

        public init(columns: Int, cellWidth: Double) {
            self.columns = columns
            self.cellWidth = cellWidth
        }
    }

    public static let storageKey = "primuse.library.playlists.displayMode.v1"

    public static func resolved(_ rawValue: String?) -> Self {
        guard let rawValue, let mode = Self(rawValue: rawValue) else { return .list }
        return mode
    }

    /// Computes column count and square cover width for the playlist covers grid.
    /// Portrait phones always fit 3 columns; wider canvases (landscape phones, iPad) scale up smoothly.
    public static func coversGridLayout(
        availableWidth: Double,
        horizontalPadding: Double = 16,
        spacing: Double = 12
    ) -> CoversGridLayout {
        let contentWidth = max(0, availableWidth - horizontalPadding * 2)
        let columns = max(3, Int((contentWidth + spacing) / (132 + spacing)))
        guard contentWidth > 0 else {
            return CoversGridLayout(columns: 3, cellWidth: 104)
        }
        let rawCellWidth = (contentWidth - spacing * Double(columns - 1)) / Double(columns)
        return CoversGridLayout(columns: columns, cellWidth: max(64, floor(rawCellWidth)))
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
