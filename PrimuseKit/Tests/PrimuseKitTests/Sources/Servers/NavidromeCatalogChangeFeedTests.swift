import Foundation
import Testing
@testable import PrimuseKit

@Suite("Navidrome catalogue change feed")
struct NavidromeCatalogChangeFeedTests {
    private actor Recorder {
        var queries: [[String: String]] = []
        func append(_ request: URLRequest) {
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            queries.append(Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") }))
        }
    }

    private static let base = URL(string: "https://music.example.com/")!

    private static func response(_ body: String) -> (Data, URLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: base, statusCode: 200, httpVersion: nil,
                                          headerFields: ["Content-Type": "application/json"])!)
    }

    private static func row(_ id: String, album: String, missing: Bool = false, at stamp: String, library: Int = 1) -> String {
        #"{"id":"\#(id)","albumId":"\#(album)","missing":\#(missing),"updatedAt":"\#(stamp)","libraryId":\#(library)}"#
    }

    @Test("Rows newer than the watermark name changed albums and missing songs; paging stops at the watermark")
    func changesSinceWatermark() async throws {
        var session = NavidromeAdmin.Session(userID: "u", username: "admin", isAdmin: true, token: "t")
        let watermark = try #require(SubsonicCatalogDateParser.shared.date(from: "2026-12-04T00:00:00Z"))
        let recorder = Recorder()
        let changes = try await NavidromeCatalogChangeFeed.changes(
            since: watermark, libraryIDs: nil, baseURL: Self.base, session: &session,
            load: { request in
                await recorder.append(request)
                return Self.response("[" + [
                    Self.row("s1", album: "A", missing: true, at: "2026-12-04T21:23:40.556397099+08:00"),
                    Self.row("s2", album: "B", at: "2026-12-04T13:00:00+08:00"),
                    Self.row("s3", album: "C", at: "2026-12-03T00:00:00Z"),
                ].joined(separator: ",") + "]")
            },
            pageSize: 3
        )
        #expect(changes.missingSongIDs == ["s1"])
        #expect(changes.changedAlbumIDs == ["B"])
        #expect(changes.newestChange == SubsonicCatalogDateParser.shared.date(from: "2026-12-04T21:23:40.556397099+08:00"))
        #expect(!changes.isTruncated)
        let query = try #require(await recorder.queries.first)
        #expect(query["_sort"] == "updated_at")
        #expect(query["_order"] == "DESC")
        #expect(await recorder.queries.count == 1, "stopped at the watermark without asking for the next page")
    }

    @Test("Library scope, truncation, an unsorted answer and Go's null slice")
    func edges() async throws {
        let watermark = Date(timeIntervalSince1970: 0)
        var session = NavidromeAdmin.Session(userID: "u", username: "admin", isAdmin: true, token: "t")
        let scoped = try await NavidromeCatalogChangeFeed.changes(
            since: watermark, libraryIDs: ["2"], baseURL: Self.base, session: &session,
            load: { _ in Self.response("[" + Self.row("s1", album: "A", at: "2026-12-04T00:00:00Z", library: 1) + ","
                                       + Self.row("s2", album: "B", at: "2026-12-03T00:00:00Z", library: 2) + "]") }
        )
        #expect(scoped.changedAlbumIDs == ["B"])

        let truncated = try await NavidromeCatalogChangeFeed.changes(
            since: watermark, libraryIDs: nil, baseURL: Self.base, session: &session,
            load: { _ in Self.response("[" + Self.row("s1", album: "A", at: "2026-12-04T00:00:00Z") + ","
                                       + Self.row("s2", album: "A", at: "2026-12-04T00:00:00Z") + "]") },
            pageSize: 2, maximumRows: 4
        )
        #expect(truncated.isTruncated)

        await #expect(throws: NavidromeCatalogChangeFeed.Failure.notSortedByUpdate) {
            var session = NavidromeAdmin.Session(userID: "u", username: "admin", isAdmin: true, token: "t")
            _ = try await NavidromeCatalogChangeFeed.changes(
                since: watermark, libraryIDs: nil, baseURL: Self.base, session: &session,
                load: { _ in Self.response("[" + Self.row("s1", album: "A", at: "2026-12-01T00:00:00Z") + ","
                                           + Self.row("s2", album: "B", at: "2026-12-04T00:00:00Z") + "]") }
            )
        }
        #expect(try NavidromeCatalogChangeFeed.rows(from: Data("null".utf8)).isEmpty)
        #expect(throws: NavidromeCatalogChangeFeed.Failure.invalidResponse) {
            _ = try NavidromeCatalogChangeFeed.rows(from: Data(#"[{"id":"s1"}]"#.utf8))
        }
    }
}
