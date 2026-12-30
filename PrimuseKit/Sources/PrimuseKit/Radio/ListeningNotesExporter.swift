import Foundation

/// 直播电台「刚播过」曲目记录的 Markdown 导出器，可直接通过系统分享写入笔记应用。
public enum ListeningNotesExporter {
    public static func radioHistoryMarkdown(
        stationName: String,
        streamURL: String? = nil,
        entries: [RadioHeardTitle],
        timeZone: TimeZone = .current
    ) -> String {
        let heading = literal(stationName)
        var lines: [String] = ["# \(heading.isEmpty ? "Radio" : heading)"]
        if let streamURL = sharedLink(streamURL) {
            lines.append("<\(streamURL)>")
        }
        if !entries.isEmpty {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            lines.append("")
            for entry in entries {
                let time = formatter.string(from: entry.heardAt)
                if let artist = entry.artist.map(literal), !artist.isEmpty,
                   let track = entry.title.map(literal), !track.isEmpty {
                    lines.append("- **\(artist)** — \(track) *(\(time))*")
                } else {
                    lines.append("- \(literal(entry.text)) *(\(time))*")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func literal(_ value: String) -> String {
        let single = value.split(whereSeparator: { $0.isNewline || $0 == "\0" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        var result = ""
        for character in single {
            if "\\*_[]<>#|~&\u{60}".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// 私有电台的播放链接可能带有账号、签名参数或临时凭据。
    private static func sharedLink(_ url: String?) -> String? {
        guard let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.contains(where: \.isWhitespace), var parts = URLComponents(string: raw),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty else { return nil }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.url?.absoluteString
    }
}
