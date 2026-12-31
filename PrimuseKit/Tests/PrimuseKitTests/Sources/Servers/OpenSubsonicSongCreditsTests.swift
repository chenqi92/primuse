import Foundation
import Testing
@testable import PrimuseKit

struct OpenSubsonicSongCreditsTests {
    private func decode(_ json: String) throws -> OpenSubsonicSongCredits {
        try JSONDecoder().decode(OpenSubsonicSongCredits.self, from: Data(json.utf8))
    }

    @Test func preservesServerFormattingAndContributorNames() throws {
        let credits = try decode(#"""
        {
          "displayComposer": "  Sun/Moon & Vale, Kieran  ",
          "contributors": [
            {"role": "composer", "artist": {"name": "Sun/Moon"}},
            {"role": "lyricist", "artist": {"name": "Vale, Kieran"}},
            {"role": "lyricist", "artist": {"name": "Vale, Mara"}}
          ]
        }
        """#)
        #expect(credits.composer == "Sun/Moon & Vale, Kieran")
        #expect(credits.lyricist == "Vale, Kieran, Vale, Mara")
    }

    @Test func fallsBackToContributorsInRoleOrderAndSkipsBrokenEntries() throws {
        let credits = try decode(#"""
        {
          "displayComposer": "[Unknown Artist]",
          "contributors": [
            null, "bad-item", {"role":"lyricist","artist":{"name":123}},
            {"role":"Composer","artist":{"id":10,"name":" Artist 3 "}},
            {"role":"composer","artist":{"name":"artist 3"}},
            {"role":" COMPOSER ","artist":{"name":"Artist 4"}},
            {"role":"lyricist","artist":{"name":"   "}},
            {"role":"lyricist","artist":{"name":"[Unknown Artist]"}},
            {"role":"Lyricist","artist":{"name":"Artist 5"}},
            {"role":"lyricist","artist":{"name":"ARTIST 5"}},
            {"role":"producer","artist":{"name":"Studio Producer"}}
          ]
        }
        """#)
        #expect(credits.composer == "Artist 3, Artist 4")
        #expect(credits.lyricist == "Artist 5")
    }

    @Test func acceptsSingleContributorAndMissingExtensions() throws {
        let one = try decode(#"{"displayComposer":999,"contributors":{"role":"lyricist","artist":{"name":"Writer"}}}"#)
        #expect(one.composer == nil)
        #expect(one.lyricist == "Writer")
        for json in [#"{"displayComposer":[],"contributors":"bad"}"#, "{}"] {
            let absent = try decode(json)
            #expect(absent.composer == nil)
            #expect(absent.lyricist == nil)
        }
    }
}
