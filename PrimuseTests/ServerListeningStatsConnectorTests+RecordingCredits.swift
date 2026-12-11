import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

extension ServerListeningStatsConnectorTests {
    func testEmbyCatalogAlbumArtistDoesNotInheritTrackArtistIdentity() async throws {
        let source = makeMediaSource(kind: .emby) { request in
            switch request.url?.path {
            case "/Users/Me":
                return try Self.response(request, json: #"{"Id":"user-1"}"#)
            case "/Users/user-1/Views":
                return try Self.response(
                    request,
                    json: #"{"Items":[{"Id":"library-1","Name":"Music","CollectionType":"music","ChildCount":2}]}"#
                )
            case "/Library/VirtualFolders/Query":
                return try Self.response(
                    request,
                    json: #"{"Items":[{"ItemId":"library-1","Locations":["/srv/media/music"]}],"TotalRecordCount":1}"#
                )
            case "/Users/user-1/Items":
                return try Self.response(
                    request,
                    json: #"{"Items":[{"Id":"track-1","Name":"First","Album":"Compilation","AlbumId":"album-1","AlbumArtist":"Various Artists","AlbumArtists":[{"Name":"Conflicting Catalog Artist"}],"ArtistItems":[{"Name":"Singer One","Id":"artist-1"},{"Name":"Guest","Id":"artist-3"}],"Artists":["Singer One with Guest"],"Path":"/outside/library/First.flac","MediaStreams":[{"Type":"Audio","Codec":"flac"}]},{"Id":"track-2","Name":"Second","Album":"Compilation","AlbumId":"album-1","AlbumArtist":"Various Artists","AlbumArtists":[{"Name":"Conflicting Catalog Artist"}],"ArtistItems":[{"Name":"Singer Two","Id":"artist-2"}],"Artists":["Singer Two"],"Path":"/outside/library/Second.flac","MediaStreams":[{"Type":"Audio","Codec":"flac"}]}],"TotalRecordCount":2}"#
                )
            default:
                throw URLError(.unsupportedURL)
            }
        }

        let stream = try await source.scanSongs(from: "/")
        var songs: [ConnectorScannedSong] = []
        for try await song in stream {
            songs.append(song)
        }

        XCTAssertEqual(songs.count, 2)
        let first = try XCTUnwrap(songs.first)
        XCTAssertEqual(first.song.displayArtistName(), "Singer One with Guest")
        XCTAssertEqual(first.song.sourceArtistNames, ["Singer One", "Guest"])
        XCTAssertEqual(first.song.contentMetadata?.artistCredits?.compactMap(\.sourceArtistID), ["artist-1", "artist-3"])
        let firstDirectories = first.providerHierarchyItems.filter(\.isDirectory)
        let secondDirectories = try XCTUnwrap(songs.last).providerHierarchyItems.filter(\.isDirectory)
        XCTAssertEqual(firstDirectories.compactMap(\.displayName), ["Music", "Various Artists", "Compilation"])
        XCTAssertEqual(secondDirectories.compactMap(\.displayName), ["Music", "Various Artists", "Compilation"])
        XCTAssertEqual(firstDirectories.map(\.path), secondDirectories.map(\.path))
    }
}
