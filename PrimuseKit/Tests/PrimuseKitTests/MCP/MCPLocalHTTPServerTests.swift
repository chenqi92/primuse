#if os(macOS)
import Foundation
import Network
import Testing
@testable import PrimuseKit

private struct LoopbackStubBridge: MCPBridge {
    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        MCPSearchResponse(
            totalMatched: 1,
            items: [MCPSearchItem(id: "s1", kind: request.kind, title: "Autumn Leaves", subtitle: "Bill Evans")],
            offset: request.offset
        )
    }

    func fetch(_ request: MCPFetchRequest) async throws -> MCPFetchResponse {
        MCPFetchResponse(id: request.id, kind: request.kind, title: "Autumn Leaves")
    }

    func status(sections: Set<MCPStatusSection>) async throws -> MCPStatusResponse {
        MCPStatusResponse(playback: MCPPlaybackStateSnapshot(isPlaying: false))
    }

    func history(_ request: MCPHistoryRequest) async throws -> MCPHistoryResponse {
        MCPHistoryResponse(view: request.view, range: request.range, totalPlayCount: 0, totalListeningSeconds: 0, items: [])
    }

    func modifyQueue(_ request: MCPQueueRequest) async throws -> MCPQueueResponse {
        MCPQueueResponse(action: request.action, affectedCount: 0, summary: "ok", playback: MCPPlaybackStateSnapshot())
    }

    func controlPlayback(_ request: MCPPlaybackRequest) async throws -> MCPPlaybackResponse {
        MCPPlaybackResponse(playback: MCPPlaybackStateSnapshot())
    }

    func editPlaylist(_ request: MCPPlaylistEditRequest) async throws -> MCPPlaylistEditResponse {
        MCPPlaylistEditResponse(playlistID: "p1", name: "Test", songCount: 0, appliedCount: 0)
    }

    func setFavorite(_ request: MCPFavoriteRequest) async throws -> MCPFavoriteResponse {
        MCPFavoriteResponse(targetType: request.targetType, id: request.id, title: "Autumn Leaves", liked: request.liked)
    }

    func performAdmin(_ request: MCPAdminRequest) async throws -> MCPAdminResponse {
        MCPAdminResponse(action: request.action, applied: true, detail: "ok")
    }
}

@Suite("MCP Local HTTP Server")
struct MCPLocalHTTPServerTests {

    @Test("HTTP parser decodes both Content-Length and multi-chunk Transfer-Encoding: chunked")
    func httpParserChunkedAndContentLength() throws {
        let json = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        let clWire = Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:18460\r\nContent-Length: \(json.utf8.count)\r\n\r\n\(json)".utf8)
        guard case .complete(let clReq) = try MCPHTTPRequestParser.parse(clWire) else {
            Issue.record("Expected complete Content-Length request")
            return
        }
        #expect(clReq.method == "POST")
        #expect(clReq.path == "/mcp")
        #expect(String(data: clReq.body, encoding: .utf8) == json)

        let part1 = #"{"jsonrpc":"2.0","#
        let part2 = #""id":1,"method":"ping"}"#
        let chunkedWire = Data((
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:18460\r\nTransfer-Encoding: chunked\r\n\r\n"
            + "\(String(part1.utf8.count, radix: 16))\r\n\(part1)\r\n"
            + "\(String(part2.utf8.count, radix: 16))\r\n\(part2)\r\n"
            + "0\r\n\r\n"
        ).utf8)
        guard case .complete(let chunkedReq) = try MCPHTTPRequestParser.parse(chunkedWire) else {
            Issue.record("Expected complete chunked request")
            return
        }
        #expect(String(data: chunkedReq.body, encoding: .utf8) == json)

        // Incomplete chunked body returns .incomplete instead of throwing.
        let partial = chunkedWire.prefix(chunkedWire.count - 5)
        #expect(try MCPHTTPRequestParser.parse(Data(partial)) == .incomplete)
        let tooLarge = Data("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
            + Data(String(MCPHTTPRequestParser.maxBodyBytes + 1, radix: 16).utf8) + Data("\r\n".utf8)
        #expect(throws: MCPHTTPRequestParser.ParseError.bodyTooLarge) {
            try MCPHTTPRequestParser.parse(tooLarge)
        }
    }

    @Test("Bearer authorizer enforces constant-time match and brute-force lockout")
    func bearerAuthorizerRateLimit() {
        var auth = MCPBearerAuthorizer(token: "secret-token-value")
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)

        #expect(auth.validate(authorizationHeader: "Bearer secret-token-value", now: t0) == .authorized)
        for _ in 0..<5 {
            #expect(auth.validate(authorizationHeader: "Bearer wrong", now: t0) == .unauthorized)
        }
        #expect(auth.validate(authorizationHeader: "Bearer secret-token-value", now: t0.addingTimeInterval(5)) == .rateLimited)
        #expect(auth.validate(authorizationHeader: "Bearer secret-token-value", now: t0.addingTimeInterval(31)) == .authorized)
    }

    @Test("End-to-end loopback Streamable HTTP enforces auth, origin, host, chunked POST, and session deletion")
    func endToEndLoopbackServer() async throws {
        let token = "test_token_loopback_12345"
        let config = MCPServerConfiguration(isEnabled: true, port: 0, allowedTiers: [.read], authToken: token)
        let engine = MCPServerEngine(bridge: LoopbackStubBridge(), configuration: config)

        let port = try await startAndAwaitPort(engine: engine, token: token)
        let server = port.server
        defer { server.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(port.port)/mcp"))

        // 1. Missing auth -> 401
        var unauthReq = URLRequest(url: url)
        unauthReq.httpMethod = "POST"
        unauthReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        unauthReq.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        let (_, unauthResp) = try await URLSession.shared.data(for: unauthReq)
        #expect((unauthResp as? HTTPURLResponse)?.statusCode == 401)

        // 2. Cross-origin browser attempt -> 403
        var crossOriginReq = unauthReq
        crossOriginReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        crossOriginReq.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        let (_, crossResp) = try await URLSession.shared.data(for: crossOriginReq)
        #expect((crossResp as? HTTPURLResponse)?.statusCode == 403)

        // 3. Spoofed Host header (DNS rebinding) over raw TCP -> 403
        let rawHostSpoof = try await sendRawHTTP(
            port: port.port,
            payload: "POST /mcp HTTP/1.1\r\nHost: evil.example\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
        )
        #expect(rawHostSpoof.contains("HTTP/1.1 403 Forbidden"))

        // 4. GET /mcp -> 405, incompatible Accept header -> 406
        var getReq = URLRequest(url: url)
        getReq.httpMethod = "GET"
        getReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, getResp) = try await URLSession.shared.data(for: getReq)
        #expect((getResp as? HTTPURLResponse)?.statusCode == 405)

        var badAcceptReq = unauthReq
        badAcceptReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        badAcceptReq.setValue("text/plain", forHTTPHeaderField: "Accept")
        let (_, badAcceptResp) = try await URLSession.shared.data(for: badAcceptReq)
        #expect((badAcceptResp as? HTTPURLResponse)?.statusCode == 406)

        // 5. POST /mcp initialize -> 200 + Mcp-Session-Id (with standard Streamable HTTP Accept header)
        var initReq = URLRequest(url: url)
        initReq.httpMethod = "POST"
        initReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        initReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        initReq.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        initReq.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#.utf8)
        let (initData, initResp) = try await URLSession.shared.data(for: initReq)
        let initHTTP = try #require(initResp as? HTTPURLResponse)
        #expect(initHTTP.statusCode == 200)
        let sessionID = try #require(initHTTP.value(forHTTPHeaderField: "Mcp-Session-Id"))
        let initDecoded = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: initData)
        #expect(initDecoded.result?["protocolVersion"] == .string("2025-06-18"))

        // 6. Chunked POST /mcp tools/call over raw TCP -> 200 with structuredContent
        let callBody = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search","arguments":{"kind":"song","query":"Autumn"}}}"#
        let chunkedPayload =
            "POST /mcp HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port.port)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "Content-Type: application/json\r\n"
            + "Connection: close\r\n"
            + "Mcp-Session-Id: \(sessionID)\r\n"
            + "Transfer-Encoding: chunked\r\n\r\n"
            + "\(String(callBody.utf8.count, radix: 16))\r\n\(callBody)\r\n0\r\n\r\n"
        let chunkedReply = try await sendRawHTTP(port: port.port, payload: chunkedPayload)
        #expect(chunkedReply.contains("HTTP/1.1 200 OK"))
        #expect(chunkedReply.contains("Autumn Leaves"))

        // 6b. HTTP/1.1 Keep-Alive serves two sequential requests on a single TCP connection
        let ping1 = #"{"jsonrpc":"2.0","id":10,"method":"ping"}"#
        let ping2 = #"{"jsonrpc":"2.0","id":11,"method":"ping"}"#
        let pipelined =
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port.port)\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: \(ping1.utf8.count)\r\n\r\n\(ping1)"
            + "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port.port)\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: \(ping2.utf8.count)\r\n\r\n\(ping2)"
        let keepAliveReply = try await sendRawHTTP(port: port.port, payload: pipelined)
        #expect(keepAliveReply.contains("Connection: keep-alive"))
        #expect(keepAliveReply.contains("\"id\":10"))
        #expect(keepAliveReply.contains("\"id\":11"))

        // 6c. localhost URL works cleanly (IPv4 or IPv6 ::1 loopback)
        let localhostURL = try #require(URL(string: "http://localhost:\(port.port)/mcp"))
        var localhostReq = URLRequest(url: localhostURL)
        localhostReq.httpMethod = "POST"
        localhostReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        localhostReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        localhostReq.httpBody = Data(ping1.utf8)
        let (_, localhostResp) = try await URLSession.shared.data(for: localhostReq)
        #expect((localhostResp as? HTTPURLResponse)?.statusCode == 200)

        // 7. DELETE /mcp closes session -> 204, subsequent call -> 404
        var delReq = URLRequest(url: url)
        delReq.httpMethod = "DELETE"
        delReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        delReq.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        let (_, delResp) = try await URLSession.shared.data(for: delReq)
        #expect((delResp as? HTTPURLResponse)?.statusCode == 204)

        var afterDelReq = initReq
        afterDelReq.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        afterDelReq.httpBody = Data(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#.utf8)
        let (_, afterDelResp) = try await URLSession.shared.data(for: afterDelReq)
        #expect((afterDelResp as? HTTPURLResponse)?.statusCode == 404)
    }

    @Test("Slow tool calls time out with HTTP 504 and propagate cancellation")
    func requestTimeoutPropagatesCancellation() async throws {
        actor SlowBridge: MCPBridge {
            var observedCancellation = false

            func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch is CancellationError {
                    observedCancellation = true
                    throw CancellationError()
                }
                return MCPSearchResponse(totalMatched: 0, items: [], offset: 0)
            }
            func fetch(_ request: MCPFetchRequest) async throws -> MCPFetchResponse { MCPFetchResponse(id: request.id, kind: request.kind, title: "t") }
            func status(sections: Set<MCPStatusSection>) async throws -> MCPStatusResponse { MCPStatusResponse() }
            func history(_ request: MCPHistoryRequest) async throws -> MCPHistoryResponse { MCPHistoryResponse(view: request.view, range: request.range, totalPlayCount: 0, totalListeningSeconds: 0, items: []) }
            func modifyQueue(_ request: MCPQueueRequest) async throws -> MCPQueueResponse { MCPQueueResponse(action: request.action, affectedCount: 0, summary: "", playback: MCPPlaybackStateSnapshot()) }
            func controlPlayback(_ request: MCPPlaybackRequest) async throws -> MCPPlaybackResponse { MCPPlaybackResponse(playback: MCPPlaybackStateSnapshot()) }
            func editPlaylist(_ request: MCPPlaylistEditRequest) async throws -> MCPPlaylistEditResponse { MCPPlaylistEditResponse(playlistID: "p", name: "p", songCount: 0, appliedCount: 0) }
            func setFavorite(_ request: MCPFavoriteRequest) async throws -> MCPFavoriteResponse { MCPFavoriteResponse(targetType: request.targetType, id: request.id, title: "t", liked: request.liked) }
            func performAdmin(_ request: MCPAdminRequest) async throws -> MCPAdminResponse { MCPAdminResponse(action: request.action, applied: true, detail: "") }
        }

        let token = "timeout_test_token"
        let slowBridge = SlowBridge()
        let engine = MCPServerEngine(bridge: slowBridge, configuration: MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: token))
        let bound = try await startAndAwaitPort(engine: engine, token: token, requestTimeout: .milliseconds(150))
        defer { bound.server.stop() }

        let url = try #require(URL(string: "http://127.0.0.1:\(bound.port)/mcp"))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":99,"method":"tools/call","params":{"name":"search","arguments":{"kind":"song"}}}"#.utf8)
        let (_, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 504)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await slowBridge.observedCancellation == true)
    }

    @Test("Port conflict fails fast with clear EADDRINUSE state")
    func portConflictFailsFast() async throws {
        let token = "conflict_test_token"
        let engine = MCPServerEngine(bridge: LoopbackStubBridge(), configuration: MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: token))
        let first = try await startAndAwaitPort(engine: engine, token: token)
        defer { first.server.stop() }

        final class FailureBox: @unchecked Sendable {
            var server: MCPLocalHTTPServer?
            var resumed = false
            let lock = NSLock()
        }
        let box = FailureBox()
        let failureMessage: String = try await withCheckedThrowingContinuation { continuation in
            let second = MCPLocalHTTPServer(engine: engine, port: first.port, authToken: token) { state in
                box.lock.lock()
                defer { box.lock.unlock() }
                guard !box.resumed else { return }
                if case .failed(let message) = state {
                    box.resumed = true
                    continuation.resume(returning: message)
                } else if case .running = state {
                    box.resumed = true
                    continuation.resume(throwing: MCPToolError(code: .unavailable, message: "Unexpectedly bound occupied port"))
                }
            }
            box.server = second
            second.start()
        }
        defer { box.server?.stop() }
        #expect(failureMessage.lowercased().contains("already in use"))
    }

    private func startAndAwaitPort(
        engine: MCPServerEngine,
        token: String,
        requestTimeout: Duration = .seconds(30)
    ) async throws -> (server: MCPLocalHTTPServer, port: UInt16) {
        final class Box: @unchecked Sendable {
            var server: MCPLocalHTTPServer?
            var resumed = false
            let lock = NSLock()
        }
        let box = Box()
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let server = MCPLocalHTTPServer(
                engine: engine,
                port: 0,
                authToken: token,
                requestTimeout: requestTimeout
            ) { state in
                box.lock.lock()
                defer { box.lock.unlock() }
                guard !box.resumed else { return }
                switch state {
                case .running(let bound):
                    box.resumed = true
                    continuation.resume(returning: bound)
                case .failed(let message):
                    box.resumed = true
                    continuation.resume(throwing: MCPToolError(code: .unavailable, message: message))
                default:
                    break
                }
            }
            box.server = server
            server.start()
        }
        return (try #require(box.server), port)
    }

    private func sendRawHTTP(port: UInt16, payload: String) async throws -> String {
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: try #require(NWEndpoint.Port(rawValue: port)))
        let connection = NWConnection(to: endpoint, using: .tcp)
        let queue = DispatchQueue(label: "test.mcp.raw-client")

        return try await withCheckedThrowingContinuation { continuation in
            final class RawHTTPClient: @unchecked Sendable {
                let connection: NWConnection
                let payload: Data
                var data = Data()
                var done = false
                var continuation: CheckedContinuation<String, Error>?

                init(connection: NWConnection, payload: Data, continuation: CheckedContinuation<String, Error>) {
                    self.connection = connection
                    self.payload = payload
                    self.continuation = continuation
                }

                func finish(_ result: Result<String, Error>) {
                    guard !done else { return }
                    done = true
                    connection.cancel()
                    continuation?.resume(with: result)
                    continuation = nil
                }

                func readMore() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] chunk, _, isComplete, error in
                        if let chunk { self.data.append(chunk) }
                        if isComplete || error != nil {
                            self.finish(.success(String(data: self.data, encoding: .utf8) ?? ""))
                        } else {
                            self.readMore()
                        }
                    }
                }

                func start(on queue: DispatchQueue) {
                    connection.stateUpdateHandler = { [self] state in
                        switch state {
                        case .ready:
                            self.connection.send(content: self.payload, completion: .contentProcessed { [self] error in
                                if let error { self.finish(.failure(error)); return }
                                self.readMore()
                            })
                        case .failed(let error):
                            self.finish(.failure(error))
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            }
            let client = RawHTTPClient(connection: connection, payload: Data(payload.utf8), continuation: continuation)
            client.start(on: queue)
        }
    }
}
#endif
