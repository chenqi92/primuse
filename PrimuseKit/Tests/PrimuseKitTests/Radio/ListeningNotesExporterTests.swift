import Foundation
import PrimuseKit
import Testing

@Suite("Live radio history Markdown exporter")
struct ListeningNotesExporterTests {
    @Test("Formats live radio heard-song history into Markdown")
    func formatsRadioHistoryMarkdown() {
        let heardAt = Date(timeIntervalSince1970: 1_730_000_000)
        let entries = [
            RadioHeardTitle(
                text: "Glass Trio - Placeholder Waltz",
                artist: "Glass Trio",
                title: "Placeholder Waltz",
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
        #expect(md.contains("- **Glass Trio** — Placeholder Waltz *(2024-10-27 03:33)*"))
        #expect(md.contains("- Evening Jazz Hour *(2024-10-27 03:33)*"))
    }

    @Test("Handles blank station name, missing stream URL, and empty history")
    func handlesFallbacksAndEmptyHistory() {
        let md = ListeningNotesExporter.radioHistoryMarkdown(
            stationName: "   ",
            streamURL: nil,
            entries: [],
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        #expect(md == "# Radio")
    }
}
