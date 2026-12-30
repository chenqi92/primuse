import Foundation
import Testing
@testable import PrimuseKit

struct StationIconMarkupTests {
    @Test func stationIconSkipsTemplatesAndRespectsQuotedAttributes() throws {
        let html = """
        <!-- dummy <link rel="apple-touch-icon" href="/old.png"> -->
        <script>const demo = '</scripted><meta property="og:image" content="/sample.png">'</SCRIPT>
        <title>Example <link rel="icon" href="/wrong.jpg"></title>
        <style>/* <link rel="icon" href="/wrong.png" sizes="128x128"> */</style>
        <textarea><meta property="og:image" content="/draft.png"></textarea>
        <LiNk data-note="2 > 1" rel = 'apple-touch-icon' href = "covers/harbor.png" sizes="180x180">
        """
        let base = try #require(URL(string: "https://radio.example.org/live/"))
        let icons = RadioHomepageIconParser.icons(in: html, baseURL: base)
        #expect(icons.map(\.urlString) == ["https://radio.example.org/live/covers/harbor.png"])
    }

    @Test func unfinishedTagsDoNotRemoveAnEarlierValidCover() throws {
        let base = try #require(URL(string: "https://radio.example.org/"))
        let html = #"<meta property="og:image" content="/cover.jpg"><script>const s = '<link rel="icon" href="/sample.png">'"#
        #expect(RadioHomepageIconParser.icons(in: html, baseURL: base).map(\.urlString) == ["https://radio.example.org/cover.jpg"])
    }
}
