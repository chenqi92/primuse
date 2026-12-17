import Foundation
import Testing
@testable import PrimuseKit

@Suite("Audiobookshelf live library updates")
struct AudiobookshelfLiveUpdatesTests {
    @Test func endpointAndHandshake() throws {
        let url = try #require(URL(string: "https://books.invalid:9443/my%20books/"))
        #expect(try AudiobookshelfSocketProtocol.endpoint(base: url).absoluteString ==
                "wss://books.invalid:9443/my%20books/socket.io/?EIO=4&transport=websocket")
        let address = try AudiobookshelfSocketProtocol.endpoint(base: url)
        #expect(AudiobookshelfSocketProtocol.matchesEndpoint(url.appendingPathComponent("socket.io"), address: address))
        #expect(!AudiobookshelfSocketProtocol.matchesEndpoint(URL(string: "http://books.invalid:9443/my%20books/socket.io/"), address: address))
        #expect(!AudiobookshelfSocketProtocol.matchesEndpoint(URL(string: "https://other.invalid:9443/my%20books/socket.io/"), address: address))
        var socket = AudiobookshelfSocketProtocol()
        #expect(try socket.receive("42[\"item_updated\",{}]") == .ignore)
        #expect(try socket.receive(#"0{"sid":"abc","pingInterval":25000,"pingTimeout":20000}"#) == .send("40"))
        #expect(try socket.receive("40{}") == .authenticate)
        #expect(try socket.receive("2") == .send("3"))
        #expect(try socket.receive(#"42["init",{}]"#) == .deliver(.connected))
        #expect(try socket.receive(#"42["user_item_progress_updated",{}]"#) == .ignore)
        #expect(try socket.receive(#"42["items_updated",[{"id":"a"},{"id":"b"},{"id":"a"}]]"#) == .deliver(.changed(["a","b"])))
        #expect(try socket.receive(#"42["item_removed",{"id":"a"}]"#) == .deliver(.changed(["a"])))
        #expect(try socket.receive(#"42["scan_complete",{}]"#) == .deliver(.changed([])))
        #expect(throws: AudiobookshelfSocketProtocol.Failure.self) { try socket.receive(#"42["invalid_token"]"#) }
    }

    @MainActor @Test func reconnectAndBusyRefreshKeepTrailingEvents() async throws {
        let sync = AudiobookshelfLiveUpdates(delay: .milliseconds(15), retryDelay: .milliseconds(25))
        var connects = 0
        var signals = [AudiobookshelfLibraryEvent]()
        var emit: AudiobookshelfLiveUpdates.Receive?
        sync.start(sourceID: "one", identity: "endpoint") { receive in
            connects += 1
            emit = receive
            await receive(.connected)
            if connects == 1 { throw URLError(.networkConnectionLost) }
            try await Task.sleep(for: .seconds(30))
        } refresh: { signal in
            signals.append(signal)
            if signals.count == 1 { return false }
            if signal == .changed(["a", "b"]) { await emit?(.changed(["c"])) }
            return true
        }
        defer { sync.retainSources([]) }
        let deadline = ContinuousClock.now + .seconds(3)
        while (connects < 2 || signals.count < 2) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(connects == 2)
        #expect(signals.first == .connected)
        await emit?(.changed(["a"]))
        await emit?(.changed(["b"]))
        while signals.last != .changed(["c"]) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(signals.suffix(2) == [.changed(["a", "b"]), .changed(["c"])])
        sync.retainSources([])
        await emit?(.changed(["inactive"]))
        try await Task.sleep(for: .milliseconds(40))
        #expect(signals.last == .changed(["c"]))
    }
}
