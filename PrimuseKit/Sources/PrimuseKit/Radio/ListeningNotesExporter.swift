import Foundation

/// 直播电台「刚播过」曲目记录的 Markdown 导出器，可直接通过系统分享写入笔记应用。
public enum ListeningNotesExporter {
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
}
