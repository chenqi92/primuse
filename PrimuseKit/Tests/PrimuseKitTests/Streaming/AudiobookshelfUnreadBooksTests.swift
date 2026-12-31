import Foundation
import os
import Testing
@testable import PrimuseKit

/// 服务端连得上、却给不出某一本书的内容:跳过这一本继续走,服务端真断了才停(REQ-516)。
@Suite("Audiobookshelf 读不出来的书")
struct AudiobookshelfUnreadBooksTests {
    /// 假服务端:每个条目怎么回、整个服务端还在不在,都由用例定;记下问过哪些路径。
    private final class Server: Sendable {
        enum Answer: Sendable { case book, status(Int), fails(URLError.Code), stopsServer }
        struct State {
            var answers: [String: Answer] = [:]
            var isGone = false
            /// 服务端正在重启:还要拒绝几个请求。
            var refusals = 0
            var asked: [String: Int] = [:]
            var stops: [String: Int] = [:]
            /// 第几次单独问起才给得出来(0 = 一直按 `answers`)。
            var recoversAfter: [String: Int] = [:]
        }
        let state = OSAllocatedUnfairLock(initialState: State())

        func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
            let url = try #require(request.url)
            if state.withLock({ $0.isGone }) { throw URLError(.networkConnectionLost) }
            let isRestarting = state.withLock { state -> Bool in
                state.refusals -= state.refusals > 0 ? 1 : 0
                return state.refusals > 0
            }
            if isRestarting { throw URLError(.cannotConnectToHost) }
            if url.path == "/api/libraries" { return try Self.json(url, ["libraries": [["id": "lib", "name": "Books", "mediaType": "book"]]]) }
            if url.path == "/api/items/batch/get" {
                let body = try #require(request.httpBody)
                let payload = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let ids = try #require(payload["libraryItemIds"] as? [String])
                for id in ids {
                    switch state.withLock({ $0.answers[id] }) {
                    case .fails(let code)?: throw URLError(code)
                    case .stopsServer?: throw stop(askedFor: id)
                    default: break
                    }
                }
                let found = ids.filter { id in state.withLock { $0.answers[id] == nil || Self.isBook($0.answers[id]) } }
                return try Self.json(url, ["libraryItems": found.map(Self.book)])
            }
            guard url.path.hasPrefix("/api/items/") else { return try Self.json(url, [String: Any](), status: 404) }
            let id = url.lastPathComponent
            let answer = state.withLock { state -> Answer in
                state.asked[id, default: 0] += 1
                if let turn = state.recoversAfter[id], state.asked[id, default: 0] > turn { return .book }
                return state.answers[id] ?? .book
            }
            switch answer {
            case .book: return try Self.json(url, Self.book(id))
            case .status(let status): return try Self.json(url, [String: Any](), status: status)
            case .fails(let code): throw URLError(code)
            case .stopsServer: throw stop(askedFor: id)
            }
        }

        /// 碰到坏数据,进程整个退出,过一会儿才被拉起来。
        private func stop(askedFor id: String) -> URLError {
            state.withLock { $0.refusals = 4; $0.stops[id, default: 0] += 1 }
            return URLError(.networkConnectionLost)
        }

        private static func isBook(_ answer: Answer?) -> Bool {
            if case .book? = answer { return true }
            return false
        }

        private static func book(_ id: String) -> [String: Any] {
            let file: [String: Any] = ["ino": "\(id)-1", "index": 1, "duration": 60.0,
                                       "metadata": ["filename": "1.mp3", "ext": ".mp3", "size": 1_000] as [String: Any]]
            return ["id": id, "libraryId": "lib", "mediaType": "book",
                    "media": ["metadata": ["title": id], "audioFiles": [file]] as [String: Any]]
        }

        private static func json(_ url: URL, _ object: Any, status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object),
             HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// 内网明文连接由 App 自己收发:抛的不是 `URLError`,断在半路的读取请求还会自动再发一次。
    private struct Dropped: Error {}

    private static func plainClient(_ server: Server) -> AudiobookshelfServiceClient {
        @Sendable func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            for attempt in 0..<2 {
                do {
                    return try server.answer(request)
                } catch let error as URLError where error.code != .timedOut {
                    guard attempt == 0, request.httpBody == nil, error.code == .networkConnectionLost else { throw Dropped() }
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
            throw Dropped()
        }
        return AudiobookshelfServiceClient(
            sourceID: UUID().uuidString, host: "books.invalid", port: nil, useSSL: false, basePath: nil,
            username: "", secret: "fixture", authType: .apiKey,
            transport: AudiobookshelfRequestTransport(
                data: send, download: { _ in throw URLError(.unsupportedURL) },
                restartPatience: Array(repeating: .milliseconds(1), count: 8)
            )
        )
    }

    private static func client(_ server: Server) -> AudiobookshelfServiceClient {
        AudiobookshelfServiceClient(
            sourceID: UUID().uuidString, host: "books.invalid", port: nil, useSSL: true, basePath: nil,
            username: "", secret: "fixture", authType: .apiKey,
            transport: AudiobookshelfRequestTransport(
                data: { try server.answer($0) }, download: { _ in throw URLError(.unsupportedURL) },
                restartPatience: Array(repeating: .milliseconds(1), count: 8)
            )
        )
    }

    @Test("一页只有一本、服务端明确给不出来:跳过,不重复去要", arguments: [500, 404, 403])
    func aBookTheServerRefusesIsSkipped(status: Int) async throws {
        let server = Server()
        server.state.withLock { $0.answers["bad"] = .status(status) }
        let result = try await Self.client(server).expandedCatalogItems(ids: ["bad"])
        #expect(result.items.isEmpty)
        #expect(result.unreadIDs == ["bad"])
        #expect(result.unreadReason == "http \(status)")
        #expect(server.state.withLock { $0.asked["bad"] ?? 0 } <= 2)
    }

    @Test("超时的书单独再取一次,第二次给出来就照常读到")
    func aSlowBookIsAskedAgain() async throws {
        let server = Server()
        server.state.withLock { $0.answers["slow"] = .fails(.timedOut); $0.recoversAfter["slow"] = 1 }
        let result = try await Self.client(server).expandedCatalogItems(ids: ["slow"])
        #expect(result.unreadIDs.isEmpty)
        #expect(result.items["slow"]?.audioFiles.count == 1)
    }

    @Test("一直超时、服务端别的请求都答得上:跳过这一本")
    func aBookThatAlwaysTimesOutIsSkipped() async throws {
        let server = Server()
        server.state.withLock { $0.answers["huge"] = .fails(.timedOut) }
        let result = try await Self.client(server).expandedCatalogItems(ids: ["huge"])
        #expect(result.unreadIDs == ["huge"])
        #expect(result.unreadReason == "network \(URLError.Code.timedOut.rawValue)")
        #expect(server.state.withLock { $0.asked["huge"] ?? 0 } == 2)
    }

    @Test("同一页里别的书照常读到")
    func otherBooksOnThePageAreRead() async throws {
        let server = Server()
        server.state.withLock { $0.answers["b"] = .status(500) }
        let result = try await Self.client(server).expandedCatalogItems(ids: ["a", "b", "c"])
        #expect(Set(result.items.keys) == ["a", "c"])
        #expect(result.unreadIDs == ["b"])
        #expect(result.missingCount == 1)
    }

    @Test("服务端断了就停下,不把书当成读不出来")
    func aLostServerStopsTheWalk() async throws {
        let server = Server()
        server.state.withLock { $0.isGone = true }
        await #expect(throws: URLError.self) { _ = try await Self.client(server).expandedCatalogItems(ids: ["a"]) }
    }

    @Test("问到它服务端就整个退出:等服务端回来,认出是哪一本,同一页别的书照常读到", arguments: [false, true])
    func aBookThatStopsTheServerIsFoundAndSkipped(overPlainHTTP: Bool) async throws {
        let server = Server()
        server.state.withLock { $0.answers["bad"] = .stopsServer }
        let client = overPlainHTTP ? Self.plainClient(server) : Self.client(server)
        let result = try await client.expandedCatalogItems(ids: ["a", "bad", "b"])
        #expect(Set(result.items.keys) == ["a", "b"])
        #expect(result.unreadIDs == ["bad"])
        #expect(result.stoppingIDs == ["bad"])
        #expect(result.unreadReason == "server stopped")
        #expect(server.state.withLock { $0.stops["bad"] } == 2, "asking stops the server for everyone: twice is enough to know")
    }

    @Test("大书一页一本,正好是它:认出来以后走查接着往下走", arguments: [false, true])
    func aBookThatStopsTheServerAloneOnItsPage(overPlainHTTP: Bool) async throws {
        let server = Server()
        server.state.withLock { $0.answers["bad"] = .stopsServer }
        let client = overPlainHTTP ? Self.plainClient(server) : Self.client(server)
        let result = try await client.expandedCatalogItems(ids: ["bad"])
        #expect(result.items.isEmpty && result.stoppingIDs == ["bad"])
        #expect(server.state.withLock { $0.stops["bad"] } == 2)
        let next = try await client.expandedCatalogItems(ids: ["a"])
        #expect(next.unreadIDs.isEmpty)
    }

    @Test("服务端断了就停下,不管连接层抛的是哪种错误")
    func aLostServerStopsTheWalkOverPlainHTTP() async throws {
        let server = Server()
        server.state.withLock { $0.isGone = true }
        await #expect(throws: Dropped.self) { _ = try await Self.plainClient(server).expandedCatalogItems(ids: ["a"]) }
    }

    @Test("限流和暂时不可用说的是整个服务端,不能当成某一本坏了", arguments: [429, 503])
    func aBusyServerStopsTheWalk(status: Int) async throws {
        let server = Server()
        server.state.withLock { $0.answers["a"] = .status(status) }
        await #expect(throws: AudiobookshelfServiceError.badServerResponse(status)) {
            _ = try await Self.client(server).expandedCatalogItems(ids: ["a"])
        }
    }

    @Test("连着很多批一本都读不出来就报错;中间读到一本就重新数")
    func aServerThatFailsForEverythingIsReported() throws {
        let nothing = AudiobookshelfExpansion(items: [:], unreadIDs: ["x"], unreadError: AudiobookshelfServiceError.badServerResponse(500))
        let something = AudiobookshelfExpansion(items: [:], unreadIDs: [], unreadError: nil)
        var run = AudiobookshelfUnreadRun()
        for _ in 1..<AudiobookshelfUnreadRun.limit { try run.note(nothing) }
        try run.note(something)
        for _ in 1..<AudiobookshelfUnreadRun.limit { try run.note(nothing) }
        #expect(throws: AudiobookshelfServiceError.badServerResponse(500)) { try run.note(nothing) }
    }

    @Test("每一本都超时也一样停下:不当成网络断了隔一会儿再要,再要同一页还是停在这里", arguments: [
        URLError(.timedOut) as any Error, AudiobookshelfServiceError.badServerResponse(504), AudiobookshelfServiceError.badServerResponse(524),
    ])
    func aServerWhereEveryBookTimesOutIsReported(last error: any Error) throws {
        let nothing = AudiobookshelfExpansion(items: [:], unreadIDs: ["x"], unreadError: error)
        var run = AudiobookshelfUnreadRun()
        for _ in 1..<AudiobookshelfUnreadRun.limit { try run.note(nothing) }
        for _ in 0..<3 {
            do {
                try run.note(nothing)
                Issue.record("the walk has to stop here")
            } catch {
                #expect((error as? AudiobookshelfNoBookReadableError)?.reason == nothing.unreadReason)
                #expect(!ScanTemporaryFailurePolicy.isTemporary(error))
            }
        }
        #expect(PMString("error.audiobookshelf.noBookReadable") != "error.audiobookshelf.noBookReadable")
    }

    @Test("再问一次时只列出读得出来的")
    func readableAgain() async throws {
        let server = Server()
        server.state.withLock { $0.answers["bad"] = .status(500) }
        let readable = await Self.client(server).readableItemIDs(among: ["bad", "back"])
        #expect(readable == ["back"])
        #expect(server.state.withLock { $0.asked } == ["bad": 1, "back": 1])
    }

    // MARK: - 增量刷新

    @Test("增量刷新跳过已知异常和没有音轨的书，签名变化后从书单恢复，不请求详情")
    func aRefreshSkipsTheUnreadableBook() async throws {
        let server = Server()
        server.state.withLock { $0.answers["bad"] = .status(500); $0.answers["changed"] = .status(500) }
        let listed: [(id: String, tracks: Int)] = [("bad", 3), ("changed", 0), ("new", 1), ("same", 1)]
        let library = AudiobookshelfLibrary(id: "lib", name: "Books", mediaType: .book)
        let client = AudiobookshelfServiceClient(
            sourceID: "src", host: "books.invalid", port: nil, useSSL: true, basePath: nil,
            username: "", secret: "fixture", authType: .apiKey,
            transport: AudiobookshelfRequestTransport(data: { request in
                let url = try #require(request.url)
                guard url.path == "/api/libraries/lib/items" else { return try server.answer(request) }
                let rows = listed.map { row -> [String: Any] in
                    ["id": row.id, "libraryId": "lib", "mediaType": "book", "updatedAt": 1_700_000_000_000,
                     "media": ["numTracks": row.tracks, "metadata": ["title": "T-\(row.id)"]] as [String: Any]]
                }
                let data = try JSONSerialization.data(withJSONObject: ["results": rows, "total": rows.count] as [String: Any])
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, download: { _ in throw URLError(.unsupportedURL) })
        )
        // 本机的两行「changed」不能因为书单里暂时没有音轨就被清掉。
        let block = try await client.libraryItemBlock(libraryID: "lib", blockIndex: 0, blockSize: 10)
        let same = try #require(block.rows.first { $0.id == "same" })
        let signature = same.catalogSignature(in: library)
        let local: [(path: String, revision: String?)] = [
            ("/audiobookshelf/items/changed/files/1.mp3", "audiobookshelf:1:1000:abs2-old"),
            ("/audiobookshelf/items/changed/files/2.mp3", "audiobookshelf:1:1000:abs2-old"),
            ("/audiobookshelf/items/gone/files/1.mp3", "audiobookshelf:1:1000:abs2-old"),
            ("/audiobookshelf/items/same/catalog/book.m4b", "audiobookshelf-book:1:1:\(signature)"),
        ]
        // 「bad」以前让服务端退出过、书单里它没变:这一次连问都不问。
        let badRow = try #require(block.rows.first { $0.id == "bad" })
        let avoided = AudiobookshelfUnreadBooks.Book(id: "bad", title: "T-bad", avoidedSignature: badRow.catalogSignature(in: library))
        let careful = try await client.catalogDelta(libraries: [library], localCount: local.count, blockSize: 10, avoiding: [avoided]) { local[$0] }
        #expect(server.state.withLock { $0.asked["bad"] } == nil)
        #expect(careful.unreadBooks.first { $0.id == "bad" } == avoided)
        #expect(careful.replacements.map(\.item.id) == ["new"])
        #expect(careful.affectedItems == ["new", "gone"])
        #expect(Set(careful.unreadBooks.map(\.id)) == ["bad", "changed"])
        #expect(careful.trackCount == 3)

        // 书单签名变化后恢复书籍代表行，仍不展开章节。
        let outdated = AudiobookshelfUnreadBooks.Book(id: "bad", title: "T-bad", avoidedSignature: "abs2-before")
        let delta = try await client.catalogDelta(libraries: [library], localCount: local.count, blockSize: 10, avoiding: [outdated]) { local[$0] }
        #expect(server.state.withLock { $0.asked.isEmpty })
        #expect(Set(delta.replacements.map(\.item.id)) == ["new", "bad"])
        #expect(delta.affectedItems == ["new", "bad", "gone"])
        #expect(delta.unreadBooks.map(\.title) == ["T-changed"])
        #expect(delta.trackCount == 3)
    }

    // MARK: - 记录

    private static func defaults() throws -> UserDefaults {
        let name = "abs-unread-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("记录按源分开,隔一天才再问,读到了就清掉")
    func record() throws {
        let defaults = try Self.defaults()
        let first = AudiobookshelfUnreadBooks(sourceID: "one", defaults: defaults)
        let other = AudiobookshelfUnreadBooks(sourceID: "two", defaults: defaults)
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        first.add([], at: start)
        #expect(first.books.isEmpty)
        first.add([.init(id: "a", title: "甲")], at: start)
        first.add([.init(id: "a", title: "甲"), .init(id: "b", title: "乙")], at: start)
        other.replace(with: [.init(id: "z", title: "丁")], at: start)
        #expect(first.books.map(\.id) == ["a", "b"])
        #expect(first.dueForRetry(at: start.addingTimeInterval(3_600)).isEmpty)
        #expect(first.dueForRetry(at: start.addingTimeInterval(AudiobookshelfUnreadBooks.retryInterval)).map(\.id) == ["a", "b"])
        first.noteRetry(at: start.addingTimeInterval(AudiobookshelfUnreadBooks.retryInterval))
        #expect(first.dueForRetry(at: start.addingTimeInterval(AudiobookshelfUnreadBooks.retryInterval + 3_600)).isEmpty)
        first.add([.init(id: "stops", title: "丙", avoidedSignature: "abs2-x")], at: start)
        #expect(first.books.count == 3)
        #expect(first.dueForRetry(at: start.addingTimeInterval(200_000)).map(\.id) == ["a", "b"], "a book that stops the server is left alone")
        first.replace(with: [], at: start.addingTimeInterval(200_000))
        #expect(first.books.isEmpty)
        #expect(other.books.map(\.id) == ["z"])
    }

    @Test("没有读不出来的书就不写盘;多到离谱也只记有限的几本")
    func recordStaysSmall() throws {
        let defaults = try Self.defaults()
        let books = AudiobookshelfUnreadBooks(sourceID: "one", defaults: defaults)
        books.replace(with: [])
        books.noteRetry()
        #expect(defaults.data(forKey: "audiobookshelf.unreadBooks") == nil)
        books.add((0..<500).map { .init(id: "b\($0)", title: "") })
        #expect(books.books.count == AudiobookshelfUnreadBooks.maximumCount)
    }

    @Test("删掉的源留下的记录放久了会清掉")
    func recordOfADeletedSourceExpires() throws {
        let defaults = try Self.defaults()
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        AudiobookshelfUnreadBooks(sourceID: "deleted", defaults: defaults).replace(with: [.init(id: "a", title: "")], at: start)
        let later = start.addingTimeInterval(61 * 24 * 60 * 60)
        AudiobookshelfUnreadBooks(sourceID: "kept", defaults: defaults).replace(with: [.init(id: "b", title: "")], at: later)
        #expect(AudiobookshelfUnreadBooks(sourceID: "deleted", defaults: defaults).books.isEmpty)
        #expect(AudiobookshelfUnreadBooks(sourceID: "kept", defaults: defaults).books.count == 1)
    }
}
