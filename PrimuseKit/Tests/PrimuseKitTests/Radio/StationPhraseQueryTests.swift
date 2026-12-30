import Foundation
import Testing
@testable import PrimuseKit

struct StationPhraseQueryTests {
    typealias Organization = RadioStationOrganization

    @Test func multiwordNamesCanBeMatchedAsAPhraseAlongWithATag() {
        let stations = ["Night Wave", "Night Blue Wave", "Wave at Night"].map {
            RadioStation(id: $0, name: $0, streamURL: "https://example.invalid/channel", tagNames: ["深夜"])
        }
        func names(_ text: String) -> [String] {
            Organization.filtered(stations, with: RadioStationFilter(searchText: text)).map(\.name)
        }
        #expect(names("Night wave 深夜").count == 3)
        #expect(names("“Night Wave” 深夜") == ["Night Wave"])
        #expect(names("\"Ｎight   Wáve\" 深夜") == ["Night Wave"])
        #expect(names("＂Night Wave＂") == ["Night Wave"])
        #expect(names("“Night Wave” 早晨").isEmpty)
    }

    @Test func podcastPhrasesCannotSpanDifferentFields() throws {
        let feed = try #require(URL(string: "https://example.invalid/show"))
        let show = PodcastShow(id: "a", feedURL: feed, title: "North\t  Cafe\u{301}", author: "Garden",
                               subscribedAt: Date(timeIntervalSince1970: 42))
        func matches(_ query: String) -> Bool {
            PodcastShowOrganization.matchesQuery(show, tokens: Organization.searchTokens(query))
        }
        #expect(matches("\"North Cafe\" Garden"))
        #expect(matches("Cafe Garden"))
        #expect(!matches("“Cafe Garden”"))
    }

    @Test func typingAndOrdinaryPunctuationStillWork() {
        #expect(Organization.searchTokens("   ") == [])
        #expect(Organization.searchTokens("Rock'n'Roll 北-南") == ["rock'n'roll", "北-南"])
        #expect(Organization.searchTokens("\"evening jazz") == ["evening jazz"])
        #expect(Organization.searchTokens("\"\"").isEmpty == false)
        #expect(Organization.searchTokens("轻声 “向  海” 夜航") == ["轻声", "向 海", "夜航"])
    }
}
