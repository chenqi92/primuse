import Foundation

/// 跨收听空间共享的 Markdown 导出器：统一承接播客书签、有声书书签与直播电台「刚播过」曲目记录，
/// 可直接通过系统分享写入备忘录、Obsidian、Notion 等笔记应用。
public enum ListeningNotesExporter {
    public struct BookmarkEntry: Equatable, Sendable {
        public var title: String
        public var partTitle: String?
        public var position: TimeInterval
        public var createdAt: Date?

        public init(
            title: String,
            partTitle: String? = nil,
            position: TimeInterval,
            createdAt: Date? = nil
        ) {
            self.title = title
            self.partTitle = partTitle
            self.position = position
            self.createdAt = createdAt
        }
    }

    public static func bookmarksMarkdown(
        title: String,
        author: String? = nil,
        entries: [BookmarkEntry]
    ) -> String {
        let heading = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = ["# \(heading.isEmpty ? "Bookmarks" : heading)"]
        if let author = author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            lines.append("*\(author)*")
        }
        if !entries.isEmpty {
            lines.append("")
            for entry in entries {
                let stamp = formatTimestamp(entry.position)
                let part = entry.partTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                let note = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                var parts: [String] = []
                if let part, !part.isEmpty { parts.append(part) }
                if !note.isEmpty { parts.append(note) }
                let body = parts.isEmpty ? "" : " " + parts.joined(separator: " — ")
                lines.append("- **[\(stamp)]**\(body)")
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func radioHistoryMarkdown(
        stationName: String,
        streamURL: String? = nil,
        entries: [RadioHeardTitle],
        timeZone: TimeZone = .current
    ) -> String {
        let heading = stationName.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = ["# \(heading.isEmpty ? "Radio" : heading)"]
        if let streamURL = streamURL?.trimmingCharacters(in: .whitespacesAndNewlines), !streamURL.isEmpty {
            lines.append("<\(streamURL)>")
        }
        if !entries.isEmpty {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            lines.append("")
            for entry in entries {
                let time = formatter.string(from: entry.heardAt)
                if let artist = entry.artist?.trimmingCharacters(in: .whitespacesAndNewlines), !artist.isEmpty,
                   let track = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines), !track.isEmpty {
                    lines.append("- **\(artist)** — \(track) *(\(time))*")
                } else {
                    lines.append("- \(entry.text) *(\(time))*")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}
