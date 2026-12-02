import Foundation
import PrimuseKit
import Testing

@Suite("Cross-space Markdown listening notes exporter")
struct ListeningNotesExporterTests {
    @Test("Formats podcast and audiobook bookmarks into Markdown with HH:MM:SS timestamps")
    func formatsBookmarksMarkdown() {
        let md = ListeningNotesExporter.bookmarksMarkdown(
            title: "Designing Data-Intensive Applications",
            author: "Martin Kleppmann",
            entries: [
                .init(title: "Replication quote", partTitle: "#2", position: 125),
                .init(title: "", partTitle: "#5", position: 3723),
                .init(title: "Solo note", partTitle: nil, position: 0),
            ]
        )
        #expect(md.contains("# Designing Data-Intensive Applications"))
        #expect(md.contains("*Martin Kleppmann*"))
        #expect(md.contains("- **[02:05]** #2 — Replication quote"))
        #expect(md.contains("- **[1:02:03]** #5"))
        #expect(md.contains("- **[00:00]** Solo note"))
    }

    @Test("Formats live radio heard-song history into Markdown")
    func formatsRadioHistoryMarkdown() {
        let heardAt = Date(timeIntervalSince1970: 1_730_000_000)
        let entries = [
            RadioHeardTitle(
                text: "Daft Punk - Digital Love",
                artist: "Daft Punk",
                title: "Digital Love",
                heardAt: heardAt
            ),
            RadioHeardTitle(
                text: "Evening Jazz Hour",
                artist: nil,
                title: nil,
                heardAt: heardAt
            ),
        ]
        let md = ListeningNotesExporter.radioHistoryMarkdown(
            stationName: "FIP",
            streamURL: "https://icecast.radiofrance.fr/fip-hifi.aac",
            entries: entries,
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        #expect(md.contains("# FIP"))
        #expect(md.contains("<https://icecast.radiofrance.fr/fip-hifi.aac>"))
        #expect(md.contains("- **Daft Punk** — Digital Love *(2024-10-27 03:33)*"))
        #expect(md.contains("- Evening Jazz Hour *(2024-10-27 03:33)*"))
    }
}
