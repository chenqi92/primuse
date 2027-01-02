#if os(macOS)
import CryptoKit
import Foundation
import Network
import os

/// Parses HTTP/1.1 requests with either `Content-Length` or `Transfer-Encoding: chunked`
/// within strict header and body limits.
public enum MCPHTTPRequestParser {
    public static let maxHeaderBytes = 16 * 1024
    public static let maxBodyBytes = 1 * 1024 * 1024

    public struct Request: Equatable, Sendable {
        public let method: String
        public let path: String
        public let httpVersion: String
        public let headers: [String: String]
        public let body: Data
        public let consumedBytes: Int

        public init(
            method: String,
            path: String,
            httpVersion: String = "HTTP/1.1",
            headers: [String: String],
            body: Data,
            consumedBytes: Int = 0
        ) {
            self.method = method
            self.path = path
            self.httpVersion = httpVersion
            self.headers = headers
            self.body = body
            self.consumedBytes = consumedBytes
        }
    }

    public enum ParseState: Equatable, Sendable {
        case incomplete
        case complete(Request)
    }

    public enum ParseError: Error, Equatable, Sendable {
        case headerTooLarge
        case bodyTooLarge
        case malformedRequest
        case unsupportedTransferEncoding
    }

    public static func parse(_ buffer: Data) throws -> ParseState {
        let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let delimiterRange = buffer.range(of: headerDelimiter) else {
            if buffer.count > maxHeaderBytes { throw ParseError.headerTooLarge }
            return .incomplete
        }
        let headerData = buffer[buffer.startIndex..<delimiterRange.lowerBound]
        guard headerData.count <= maxHeaderBytes else { throw ParseError.headerTooLarge }
        guard let headerText = String(data: headerData, encoding: .isoLatin1) else {
            throw ParseError.malformedRequest
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw ParseError.malformedRequest }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0",
              parts[1].hasPrefix("/") else {
            throw ParseError.malformedRequest
        }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        let httpVersion = String(parts[2])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else {
                throw ParseError.malformedRequest
            }
            let name = String(line[..<colon]).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }

        let headerEndOffset = buffer.distance(from: buffer.startIndex, to: delimiterRange.upperBound)
        let remainder = Data(buffer[delimiterRange.upperBound..<buffer.endIndex])
        if let transferEncoding = headers["transfer-encoding"]?.lowercased() {
            guard transferEncoding == "chunked" else { throw ParseError.unsupportedTransferEncoding }
            guard let decoded = try decodeChunkedBody(remainder) else { return .incomplete }
            return .complete(Request(
                method: method,
                path: path,
                httpVersion: httpVersion,
                headers: headers,
                body: decoded.body,
                consumedBytes: headerEndOffset + decoded.consumed
            ))
        }

        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard let parsed = Int(rawLength), parsed >= 0 else { throw ParseError.malformedRequest }
            guard parsed <= maxBodyBytes else { throw ParseError.bodyTooLarge }
            contentLength = parsed
        } else {
            contentLength = 0
        }
        guard remainder.count >= contentLength else { return .incomplete }
        let body = contentLength == 0 ? Data() : Data(remainder.prefix(contentLength))
        return .complete(Request(
            method: method,
            path: path,
            httpVersion: httpVersion,
            headers: headers,
            body: body,
            consumedBytes: headerEndOffset + contentLength
        ))
    }

    private static func decodeChunkedBody(_ data: Data) throws -> (body: Data, consumed: Int)? {
        let crlf = Data([0x0D, 0x0A])
        guard data.count <= maxBodyBytes * 2 else { throw ParseError.bodyTooLarge }
        var cursor = data.startIndex
        var output = Data()

        while true {
            guard let lineRange = data.range(of: crlf, in: cursor..<data.endIndex) else {
                return nil
            }
            let sizeLineData = data[cursor..<lineRange.lowerBound]
            guard let rawSizeLine = String(data: sizeLineData, encoding: .ascii) else {
                throw ParseError.malformedRequest
            }
            let hexPart = rawSizeLine.split(separator: ";", maxSplits: 1).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard !hexPart.isEmpty, let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                throw ParseError.malformedRequest
            }
            cursor = lineRange.upperBound
            if chunkSize == 0 {
                // Trailer section ends with an empty line ("\r\n" immediately or after trailer headers).
                if data[cursor...].starts(with: crlf) {
                    let consumed = data.distance(from: data.startIndex, to: cursor) + 2
                    return (output, consumed)
                }
                let trailerEnd = Data([0x0D, 0x0A, 0x0D, 0x0A])
                if let trailerRange = data.range(of: trailerEnd, in: cursor..<data.endIndex) {
                    let consumed = data.distance(from: data.startIndex, to: trailerRange.upperBound)
                    return (output, consumed)
                }
                return nil
            }
            guard chunkSize <= maxBodyBytes - output.count else { throw ParseError.bodyTooLarge }
            let chunkEnd = data.index(cursor, offsetBy: chunkSize, limitedBy: data.endIndex)
            guard let chunkEnd else { return nil }
            let trailingCRLFEnd = data.index(chunkEnd, offsetBy: 2, limitedBy: data.endIndex)
            guard let trailingCRLFEnd else { return nil }
            guard data[chunkEnd..<trailingCRLFEnd] == crlf else { throw ParseError.malformedRequest }
            output.append(data[cursor..<chunkEnd])
            cursor = trailingCRLFEnd
        }
    }
}

/// Constant-time Bearer token gate with brute-force backoff.
struct MCPBearerAuthorizer: Sendable {
    private var expectedDigest: Data
    private var failures = 0
    private var blockedUntil = Date.distantPast

    init(token: String) {
        self.expectedDigest = Data(SHA256.hash(data: Data(token.utf8)))
    }

    mutating func updateToken(_ token: String) {
        expectedDigest = Data(SHA256.hash(data: Data(token.utf8)))
        failures = 0
        blockedUntil = Date.distantPast
    }

    enum Verdict: Equatable, Sendable {
        case authorized
        case unauthorized
        case rateLimited
    }

    mutating func validate(authorizationHeader: String?, now: Date = Date()) -> Verdict {
        guard now.timeIntervalSinceReferenceDate >= blockedUntil.timeIntervalSinceReferenceDate else {
            return .rateLimited
        }
        let suppliedToken: String?
        if let header = authorizationHeader, header.lowercased().hasPrefix("bearer ") {
            suppliedToken = String(header.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        } else {
            suppliedToken = nil
        }
        if let suppliedToken, !suppliedToken.isEmpty {
            let candidate = Data(SHA256.hash(data: Data(suppliedToken.utf8)))
            if Self.constantTimeEqual(candidate, expectedDigest) {
                failures = 0
                return .authorized
            }
        }
        failures += 1
        if failures >= 5 {
            failures = 0
            blockedUntil = now.addingTimeInterval(30)
        }
        return .unauthorized
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { diff |= (a ^ b) }
        return diff == 0
    }
}

/// Localhost-only Streamable HTTP server for Primuse's MCP engine.
/// Listener state is confined to `queue`; read snapshots go through `stateLock`.
public final class MCPLocalHTTPServer: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)
    }

    private static let maxConnections = 16
    private static let maxRequestsPerConnection = 100
    private static let headerTimeoutSeconds: TimeInterval = 15
    private static let keepAliveIdleSeconds: TimeInterval = 30

    private struct RequestTimeoutError: Error {}

    private let engine: MCPServerEngine
    private let requestTimeout: Duration
    private let queue = DispatchQueue(label: "com.welape.primuse.mcp-http", qos: .userInitiated)
    private let onStateChange: @Sendable (State) -> Void
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: .stopped)

    private var listener: NWListener?
    private var ipv6Listener: NWListener?
    private var restartMachine = ListenerRestartStateMachine()
    private var retryWorkItem: DispatchWorkItem?
    private var activeConnections: [UUID: ActiveClient] = [:]
    private var authorizer: MCPBearerAuthorizer
    private var requestedPort: UInt16
    private var boundPort: UInt16 = 0
    private var isWantingRun = false
    private var isChangingAccess = false

    private final class ActiveClient {
        let id = UUID()
        let connection: NWConnection
        var buffer = Data()
        var timeoutItem: DispatchWorkItem?
        var inFlightTask: Task<Void, Never>?
        var isProcessing = false
        var isClosed = false
        var requestsServed = 0

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    public init(
        engine: MCPServerEngine,
        port: UInt16 = MCPServerConfiguration.defaultPort,
        authToken: String,
        requestTimeout: Duration = .seconds(30),
        onStateChange: @escaping @Sendable (State) -> Void = { _ in }
    ) {
        self.engine = engine
        self.requestedPort = port
        self.authorizer = MCPBearerAuthorizer(token: authToken)
        self.requestTimeout = requestTimeout
        self.onStateChange = onStateChange
    }

    public var state: State {
        stateLock.withLock { $0 }
    }

    public func start(port: UInt16? = nil, authToken: String? = nil) {
        queue.async { [self] in
            if let authToken { authorizer.updateToken(authToken) }
            isChangingAccess = false
            if let port, port != requestedPort {
                requestedPort = port
                retryWorkItem?.cancel()
                retryWorkItem = nil
                restartMachine.stop()
                stopListenerOnly()
            }
            isWantingRun = true
            if listener != nil {
                if boundPort != 0 { publishState(.running(port: boundPort)) }
                return
            }
            if case .startListener(let generation) = restartMachine.start() {
                startListenerOnQueue(generation: generation)
            }
        }
    }

    /// Keep the exclusive loopback bind while revoking all connections. Rebinding the
    /// same port immediately can race the kernel closing the previous connections.
    public func pauseForAccessChange() {
        queue.async { [self] in
            isChangingAccess = true
            publishState(.starting)
            for id in Array(activeConnections.keys) { finishClient(id) }
        }
    }

    public func stop() {
        queue.async { [self] in
            isWantingRun = false
            retryWorkItem?.cancel()
            retryWorkItem = nil
            restartMachine.stop()
            stopListenerOnly()
            publishState(.stopped)
        }
    }

    // MARK: - Listener Lifecycle

    private func startListenerOnQueue(generation: UInt64) {
        guard isWantingRun, listener == nil else { return }
        publishState(.starting)
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let nwPort: NWEndpoint.Port
        if requestedPort == 0 {
            nwPort = .any
        } else if let explicit = NWEndpoint.Port(rawValue: requestedPort) {
            nwPort = explicit
        } else {
            publishState(.failed("Invalid port \(requestedPort)"))
            return
        }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        do {
            let newListener = try NWListener(using: parameters)
            listener = newListener
            newListener.stateUpdateHandler = { [weak self, weak newListener] update in
                guard let self, let newListener, self.listener === newListener else { return }
                self.handleListenerState(update, generation: generation)
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            newListener.start(queue: queue)
        } catch {
            scheduleRestartOrFail(generation: generation, message: error.localizedDescription)
        }
    }

    private func handleListenerState(_ update: NWListener.State, generation: UInt64) {
        switch update {
        case .ready:
            guard let port = listener?.port?.rawValue, port != 0 else {
                scheduleRestartOrFail(generation: generation, message: "Loopback listener did not bind a port.")
                return
            }
            boundPort = port
            _ = restartMachine.listenerReady(generation: generation)
            startIPv6CompanionListener(port: port)
            if !isChangingAccess { publishState(.running(port: port)) }
        case .failed(let error):
            if Self.isAddressInUse(error) {
                failImmediately(message: "Port \(requestedPort) is already in use.")
            } else {
                scheduleRestartOrFail(generation: generation, message: error.localizedDescription)
            }
        case .waiting(let error):
            // Port-in-use often enters `.waiting(EADDRINUSE)` on macOS; fail fast instead of futilely backing off.
            if Self.isAddressInUse(error) {
                failImmediately(message: "Port \(requestedPort) is already in use.")
            } else {
                scheduleRestartOrFail(generation: generation, message: error.localizedDescription)
            }
        default:
            break
        }
    }

    private func startIPv6CompanionListener(port: UInt16) {
        guard ipv6Listener == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv6(.loopback), port: nwPort)
        guard let v6 = try? NWListener(using: parameters) else { return }
        ipv6Listener = v6
        v6.stateUpdateHandler = { [weak self, weak v6] state in
            guard let self, let v6, self.ipv6Listener === v6 else { return }
            switch state {
            case .failed, .waiting:
                // Best-effort companion for `localhost` (::1); never disrupt the primary IPv4 loopback listener.
                v6.stateUpdateHandler = nil
                v6.newConnectionHandler = nil
                v6.cancel()
                self.ipv6Listener = nil
            default:
                break
            }
        }
        v6.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        v6.start(queue: queue)
    }

    private func failImmediately(message: String) {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        restartMachine.stop()
        stopListenerOnly()
        publishState(.failed(message))
    }

    private static func isAddressInUse(_ error: NWError) -> Bool {
        if case .posix(let code) = error {
            return code == .EADDRINUSE
        }
        return false
    }

    private func scheduleRestartOrFail(generation: UInt64, message: String) {
        stopListenerOnly()
        guard isWantingRun else {
            publishState(.stopped)
            return
        }
        switch restartMachine.listenerFailed(generation: generation, jitterUnit: Double.random(in: 0...1)) {
        case .ignore:
            return
        case .startListener(let nextGeneration):
            startListenerOnQueue(generation: nextGeneration)
        case .scheduleRetry(let delay, let failedGeneration):
            publishState(.failed(message))
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.isWantingRun else { return }
                self.retryWorkItem = nil
                if case .startListener(let nextGeneration) = self.restartMachine.retryDue(generation: failedGeneration) {
                    self.startListenerOnQueue(generation: nextGeneration)
                }
            }
            retryWorkItem?.cancel()
            retryWorkItem = item
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        case .enterDegraded:
            publishState(.failed(message))
        }
    }

    private func stopListenerOnly() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        ipv6Listener?.stateUpdateHandler = nil
        ipv6Listener?.newConnectionHandler = nil
        ipv6Listener?.cancel()
        ipv6Listener = nil
        boundPort = 0
        for id in Array(activeConnections.keys) {
            finishClient(id)
        }
    }

    private func publishState(_ next: State) {
        let changed = stateLock.withLock { current -> Bool in
            guard current != next else { return false }
            current = next
            return true
        }
        if changed { onStateChange(next) }
    }

    // MARK: - Connection Handling

    private func armTimeout(for id: UUID, seconds: TimeInterval) {
        guard let client = activeConnections[id], !client.isClosed else { return }
        client.timeoutItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishClient(id)
        }
        client.timeoutItem = timeout
        queue.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    private func accept(_ connection: NWConnection) {
        guard isWantingRun, !isChangingAccess, activeConnections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let client = ActiveClient(connection: connection)
        activeConnections[client.id] = client
        let id = client.id
        armTimeout(for: id, seconds: Self.headerTimeoutSeconds)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.finishClient(id)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(id)
    }

    private func receive(_ id: UUID) {
        guard let client = activeConnections[id], !client.isClosed, !client.isProcessing else { return }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, let client = self.activeConnections[id], !client.isClosed, !client.isProcessing else { return }
            if let data, !data.isEmpty {
                client.buffer.append(data)
            }
            self.processBufferedRequest(id, streamEnded: isComplete || error != nil)
        }
    }

    private func processBufferedRequest(_ id: UUID, streamEnded: Bool) {
        guard let client = activeConnections[id], !client.isClosed, !client.isProcessing else { return }
        do {
            switch try MCPHTTPRequestParser.parse(client.buffer) {
            case .complete(let request):
                client.isProcessing = true
                client.timeoutItem?.cancel()
                client.timeoutItem = nil
                client.buffer.removeFirst(min(request.consumedBytes, client.buffer.count))
                client.requestsServed += 1
                let connectionHeader = request.headers["connection"]?.lowercased() ?? ""
                let keepAlive = request.httpVersion == "HTTP/1.1"
                    && !connectionHeader.contains("close")
                    && client.requestsServed < Self.maxRequestsPerConnection
                    && isWantingRun
                handleHTTPRequest(request, on: client, keepAlive: keepAlive)
            case .incomplete:
                if streamEnded {
                    finishClient(id)
                } else {
                    receive(id)
                }
            }
        } catch MCPHTTPRequestParser.ParseError.bodyTooLarge {
            sendResponse(client, status: "413 Payload Too Large", body: Self.jsonError("Request body exceeds 1 MiB limit."), keepAlive: false)
        } catch MCPHTTPRequestParser.ParseError.headerTooLarge {
            sendResponse(client, status: "431 Request Header Fields Too Large", body: Self.jsonError("Request headers too large."), keepAlive: false)
        } catch MCPHTTPRequestParser.ParseError.unsupportedTransferEncoding {
            sendResponse(client, status: "501 Not Implemented", body: Self.jsonError("Only chunked Transfer-Encoding is supported."), keepAlive: false)
        } catch {
            sendResponse(client, status: "400 Bad Request", body: Self.jsonError("Malformed HTTP request."), keepAlive: false)
        }
    }

    private func handleHTTPRequest(_ request: MCPHTTPRequestParser.Request, on client: ActiveClient, keepAlive: Bool) {
        guard isAllowedHost(request.headers["host"]) else {
            sendResponse(client, status: "403 Forbidden", body: Self.jsonError("Host header must target loopback."), keepAlive: false)
            return
        }
        guard isAllowedOrigin(request.headers["origin"], secFetchSite: request.headers["sec-fetch-site"]) else {
            sendResponse(client, status: "403 Forbidden", body: Self.jsonError("Cross-origin browser requests are blocked."), keepAlive: false)
            return
        }
        switch authorizer.validate(authorizationHeader: request.headers["authorization"]) {
        case .authorized:
            break
        case .rateLimited:
            sendResponse(
                client,
                status: "429 Too Many Requests",
                extraHeaders: ["Retry-After": "30"],
                body: Self.jsonError("Too many failed authentication attempts. Retry in 30 seconds."),
                keepAlive: false
            )
            return
        case .unauthorized:
            sendResponse(
                client,
                status: "401 Unauthorized",
                extraHeaders: ["WWW-Authenticate": "Bearer realm=\"Primuse MCP\""],
                body: Self.jsonError("Missing or invalid Bearer token."),
                keepAlive: false
            )
            return
        }

        guard request.path == MCPServerConfiguration.defaultEndpointPath else {
            sendResponse(client, status: "404 Not Found", body: Self.jsonError("Endpoint not found. Use POST /mcp."), keepAlive: keepAlive)
            return
        }

        let sessionID = request.headers["mcp-session-id"]
        let protocolVersion = request.headers["mcp-protocol-version"]

        let clientID = client.id
        switch request.method {
        case "POST":
            let contentType = request.headers["content-type"]?.lowercased() ?? ""
            guard contentType.contains("application/json") else {
                sendResponse(client, status: "415 Unsupported Media Type", body: Self.jsonError("Content-Type must be application/json."), keepAlive: keepAlive)
                return
            }
            guard isAcceptableMediaType(request.headers["accept"]) else {
                sendResponse(client, status: "406 Not Acceptable", body: Self.jsonError("Accept header must permit application/json."), keepAlive: keepAlive)
                return
            }
            let timeout = requestTimeout
            client.inFlightTask = Task { [engine, weak self] in
                do {
                    let result = try await Self.dispatchWithTimeout(timeout: timeout) {
                        await engine.handleHTTPPost(
                            body: request.body,
                            sessionID: sessionID,
                            protocolVersionHeader: protocolVersion
                        )
                    }
                    guard !Task.isCancelled else { return }
                    self?.queue.async { [weak self] in
                        guard let self, let liveClient = self.activeConnections[clientID], !liveClient.isClosed else { return }
                        liveClient.inFlightTask = nil
                        var headers: [String: String] = [:]
                        if let sid = result.sessionID { headers["Mcp-Session-Id"] = sid }
                        if let version = result.negotiatedProtocolVersion { headers["MCP-Protocol-Version"] = version }
                        self.sendResponse(
                            liveClient,
                            status: Self.statusLine(for: result.statusCode),
                            extraHeaders: headers,
                            body: result.body,
                            keepAlive: keepAlive
                        )
                    }
                } catch is RequestTimeoutError {
                    guard !Task.isCancelled else { return }
                    self?.queue.async { [weak self] in
                        guard let self, let liveClient = self.activeConnections[clientID], !liveClient.isClosed else { return }
                        liveClient.inFlightTask = nil
                        let timeoutResponse = MCPJSONRPCResponse(
                            id: nil,
                            error: MCPJSONRPCError(code: MCPJSONRPCError.internalError, message: "MCP request timed out.")
                        )
                        let payload = (try? JSONEncoder.mcpEncoder.encode(timeoutResponse)) ?? Self.jsonError("MCP request timed out.")
                        self.sendResponse(liveClient, status: "504 Gateway Timeout", body: payload, keepAlive: false)
                    }
                } catch {
                    // Cancelled by client disconnect or server stop.
                }
            }

        case "DELETE":
            guard let sessionID, !sessionID.isEmpty else {
                sendResponse(client, status: "400 Bad Request", body: Self.jsonError("DELETE /mcp requires Mcp-Session-Id header."), keepAlive: keepAlive)
                return
            }
            client.inFlightTask = Task { [engine, weak self] in
                let removed = await engine.closeSession(sessionID)
                guard !Task.isCancelled else { return }
                self?.queue.async { [weak self] in
                    guard let self, let liveClient = self.activeConnections[clientID], !liveClient.isClosed else { return }
                    liveClient.inFlightTask = nil
                    if removed {
                        self.sendResponse(liveClient, status: "204 No Content", body: nil, keepAlive: keepAlive)
                    } else {
                        self.sendResponse(liveClient, status: "404 Not Found", body: Self.jsonError("Session not found."), keepAlive: keepAlive)
                    }
                }
            }

        case "GET":
            sendResponse(
                client,
                status: "405 Method Not Allowed",
                extraHeaders: ["Allow": "POST, DELETE"],
                body: Self.jsonError("This MCP server handles Streamable HTTP requests via POST /mcp."),
                keepAlive: keepAlive
            )

        default:
            sendResponse(
                client,
                status: "405 Method Not Allowed",
                extraHeaders: ["Allow": "POST, DELETE"],
                body: Self.jsonError("Method not allowed."),
                keepAlive: keepAlive
            )
        }
    }

    private static func dispatchWithTimeout(
        timeout: Duration,
        operation: @escaping @Sendable () async -> MCPHTTPDispatchResult
    ) async throws -> MCPHTTPDispatchResult {
        try await withThrowingTaskGroup(of: MCPHTTPDispatchResult.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw RequestTimeoutError()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            return first
        }
    }

    private func sendResponse(
        _ client: ActiveClient,
        status: String,
        extraHeaders: [String: String] = [:],
        body: Data?,
        keepAlive: Bool
    ) {
        let payload = body ?? Data()
        var lines = [
            "HTTP/1.1 \(status)",
            "Cache-Control: no-store",
            keepAlive ? "Connection: keep-alive" : "Connection: close",
            "Content-Length: \(payload.count)",
        ]
        if keepAlive {
            lines.append("Keep-Alive: timeout=\(Int(Self.keepAliveIdleSeconds)), max=\(Self.maxRequestsPerConnection)")
        }
        if !payload.isEmpty {
            lines.append("Content-Type: application/json; charset=utf-8")
        }
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        let headerBlock = lines.joined(separator: "\r\n") + "\r\n\r\n"
        var wire = Data(headerBlock.utf8)
        wire.append(payload)
        let id = client.id
        client.connection.send(content: wire, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            guard error == nil, keepAlive, let liveClient = self.activeConnections[id], !liveClient.isClosed else {
                self.finishClient(id)
                return
            }
            liveClient.isProcessing = false
            self.armTimeout(for: id, seconds: Self.keepAliveIdleSeconds)
            if !liveClient.buffer.isEmpty {
                self.processBufferedRequest(id, streamEnded: false)
            } else {
                self.receive(id)
            }
        })
    }

    private func finishClient(_ id: UUID) {
        guard let client = activeConnections.removeValue(forKey: id) else { return }
        client.isClosed = true
        client.isProcessing = true
        client.timeoutItem?.cancel()
        client.timeoutItem = nil
        client.inFlightTask?.cancel()
        client.inFlightTask = nil
        client.connection.cancel()
    }

    // MARK: - Security Validation

    func isAllowedHost(_ rawHost: String?) -> Bool {
        guard let rawHost else { return false }
        let host = rawHost.lowercased().trimmingCharacters(in: .whitespaces)
        let allowed = Set([
            "127.0.0.1:\(boundPort)",
            "localhost:\(boundPort)",
            "[::1]:\(boundPort)",
            "127.0.0.1",
            "localhost",
            "[::1]",
        ])
        return allowed.contains(host)
    }

    func isAllowedOrigin(_ origin: String?, secFetchSite: String?) -> Bool {
        if let secFetchSite, secFetchSite.lowercased() == "cross-site" {
            return false
        }
        guard let origin, !origin.isEmpty else { return true }
        guard let url = URL(string: origin),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    func isAcceptableMediaType(_ rawAccept: String?) -> Bool {
        guard let rawAccept, !rawAccept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        let lowered = rawAccept.lowercased()
        return lowered.contains("application/json") || lowered.contains("*/*") || lowered.contains("application/*")
    }

    private static func jsonError(_ message: String) -> Data {
        let payload: [String: String] = ["error": message]
        return (try? JSONEncoder().encode(payload)) ?? Data()
    }

    private static func statusLine(for code: Int) -> String {
        switch code {
        case 200: return "200 OK"
        case 202: return "202 Accepted"
        case 204: return "204 No Content"
        case 400: return "400 Bad Request"
        case 404: return "404 Not Found"
        case 504: return "504 Gateway Timeout"
        default: return "\(code) Error"
        }
    }
}
#endif
