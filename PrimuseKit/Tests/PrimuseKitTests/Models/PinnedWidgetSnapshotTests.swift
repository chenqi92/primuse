import Foundation
import Testing
@testable import PrimuseKit

@Suite("Favorites widget snapshot and links")
struct PinnedWidgetSnapshotTests {
    @Test("Item links round-trip ids that need escaping")
    func itemLinkRoundTrip() throws {
        let ids = ["plain", "a/b c", "x&y=z", "1+2", "专辑 · 名字", "source\u{1F}folder\u{1F}/Music/Jazz", "?#%"]
        for kind in PinnedWidgetSnapshot.Kind.allCases where kind != .book {
            for id in ids {
                let url = try #require(PinnedWidgetLink.url(kind: kind, itemID: id))
                #expect(PinnedWidgetLink.target(from: url) == .item(kind, id))
            }
        }
    }

    @Test("The bare link, unknown kinds and missing ids open the favorites page")
    func fallsBackToFavorites() throws {
        let favorites = try #require(PinnedWidgetLink.favoritesURL)
        #expect(PinnedWidgetLink.target(from: favorites) == .favorites)
        #expect(PinnedWidgetLink.target(from: try #require(URL(string: "primuse://favorites/"))) == .favorites)
        #expect(PinnedWidgetLink.target(from: try #require(URL(string: "primuse://favorites/folder?id=x"))) == .favorites)
        #expect(PinnedWidgetLink.target(from: try #require(URL(string: "primuse://favorites/album"))) == .favorites)
        #expect(PinnedWidgetLink.target(from: try #require(URL(string: "primuse://favorites/album?id="))) == .favorites)
        #expect(PinnedWidgetLink.target(from: try #require(URL(string: "PRIMUSE://Favorites/album?id=a"))) == .item(.album, "a"))
    }

    @Test("Other links are not taken")
    func ignoresOtherLinks() throws {
        #expect(PinnedWidgetLink.target(from: try #require(URL(string: "primuse://open/spokenWord"))) == nil)
        #expect(PinnedWidgetLink.target(from: try #require(URL(string: "https://favorites/album?id=a"))) == nil)
        #expect(PinnedWidgetLink.target(from: try #require(ListeningSpaceLink.url(for: .radio))) == nil)
    }

    @Test("Books open the audiobook page; the rest open their own item")
    func itemURLs() throws {
        let book = PinnedWidgetSnapshot.Item(id: "book:b", kind: .book, itemID: "b", title: "Book")
        #expect(book.url == ListeningSpaceLink.url(for: .spokenWord))
        let liked = PinnedWidgetSnapshot.Item(id: "playlist:liked", kind: .likedSongs, itemID: "liked", title: "Liked")
        #expect(PinnedWidgetLink.target(from: try #require(liked.url)) == .item(.likedSongs, "liked"))
    }

    @Test("Cover file names are stable, prefixed and distinct per pin")
    func coverFileNames() {
        let first = PinnedWidgetPolicy.coverFileName(forPinID: "album:专辑/1")
        #expect(first == PinnedWidgetPolicy.coverFileName(forPinID: "album:专辑/1"))
        #expect(first.hasPrefix(PinnedWidgetPolicy.coverFilePrefix))
        #expect(first.hasSuffix(".jpg"))
        #expect(!first.contains("/"))
        #expect(first != PinnedWidgetPolicy.coverFileName(forPinID: "artist:专辑/1"))
    }

    @Test("A snapshot survives encoding with and without covers")
    func codableRoundTrip() throws {
        let snapshot = PinnedWidgetSnapshot(items: [
            .init(id: "album:a", kind: .album, itemID: "a", title: "Album", coverImageName: "widget_pin_1.jpg"),
            .init(id: "playlist:liked", kind: .likedSongs, itemID: "liked", title: "Liked"),
        ], updatedAt: Date(timeIntervalSinceReferenceDate: 1_000))
        let decoded = try JSONDecoder().decode(PinnedWidgetSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(decoded == snapshot)
    }
}
