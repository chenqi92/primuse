import Foundation
import Testing
@testable import PrimuseKit

struct ArtistPageColorPreferencesTests {
    typealias Prefs = ArtistPageColorPreferences

    @Test func settingAndClearingKeepsOtherArtists() {
        let one = Prefs.setting("#5e5ce6", for: "artist-a", in: "")
        #expect(Prefs.hex(for: "artist-a", in: one) == "5E5CE6")
        let two = Prefs.setting("1F8A5B", for: "artist-b", in: one)
        #expect(Prefs.colors(in: two) == ["artist-a": "5E5CE6", "artist-b": "1F8A5B"])
        // 同样的设置编出同一个字符串。
        #expect(two == Prefs.setting("1F8A5B", for: "artist-b", in: Prefs.setting("#5E5CE6", for: "artist-a", in: "")))

        let cleared = Prefs.setting(nil, for: "artist-a", in: two)
        #expect(Prefs.hex(for: "artist-a", in: cleared) == nil)
        #expect(Prefs.hex(for: "artist-b", in: cleared) == "1F8A5B")
        #expect(Prefs.setting(nil, for: "artist-b", in: cleared) == "")
    }

    @Test func invalidValuesAreIgnored() {
        #expect(Prefs.normalized("12345") == nil)
        #expect(Prefs.normalized("GG0000") == nil)
        #expect(Prefs.colors(in: "not json").isEmpty)
        #expect(Prefs.colors(in: ##"{"artist-a":"zzz","artist-b":"#0a84ff"}"##) == ["artist-b": "0A84FF"])
        #expect(Prefs.hex(for: "artist-c", in: Prefs.setting("nope", for: "artist-c", in: "")) == nil)
    }
}
