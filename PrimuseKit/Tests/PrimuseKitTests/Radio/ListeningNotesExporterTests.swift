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

extension ListeningNotesExporterTests {
    @Test func notesKeepStationAndTrackMetadataOnSingleLiteralLines() {
        let station = " Evening\n# [Harbor] "
        let entry = RadioHeardTitle(text: "skip", artist: "A*B", title: "Sky\n<green>", heardAt: Date(timeIntervalSince1970: 0))
        let note = ListeningNotesExporter.radioHistoryMarkdown(
            stationName: station, streamURL: "https://sample:demo@radio.example.org:8443/live?token=test#private",
            entries: [entry], timeZone: TimeZone(secondsFromGMT: 0)!
        )
        #expect(note == "# Evening \\# \\[Harbor\\]\n<https://radio.example.org:8443/live>\n\n- **A\\*B** — Sky \\<green\\> *(1970-01-01 00:00)*")
    }

    @Test func invalidLinkDoesNotCreateAnUnexpectedNoteLine() {
        for link in ["file:///tmp/example", "https://radio.example.org\n* B", "relative/path"] {
            let note = ListeningNotesExporter.radioHistoryMarkdown(stationName: "Bay", streamURL: link, entries: [])
            #expect(note == "# Bay")
        }
    }
}
