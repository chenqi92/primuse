import Foundation

public enum AudiobookshelfLibraryEvent: Sendable, Equatable {
    case connected
    case changed(Set<String>)
}

/// Only the default Socket.IO namespace and text events are used. Event payloads are hints:
/// the authenticated HTTP listing, never a socket packet, authorizes removals.
struct AudiobookshelfSocketProtocol {
    enum Action: Equatable {
        case send(String)
        case authenticate
        case deliver(AudiobookshelfLibraryEvent)
        case ignore
    }
    enum Failure: Error { case disconnected, rejected, unexpectedPacket }

    private var opened = false
    private var authenticating = false
    private var ready = false
    private(set) var timeout: Duration = .seconds(20)

    static func endpoint(base: URL) throws -> URL {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, ["http", "https"].contains(parts.scheme) else {
            throw URLError(.badURL)
        }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        parts.percentEncodedPath += "socket.io/"
        parts.query = "EIO=4&transport=websocket"
        guard let url = parts.url else { throw URLError(.badURL) }
        return url
    }

    /// Foundation exposes the HTTP(S) upgrade request on Apple platforms.
    static func matchesEndpoint(_ request: URL?, address: URL) -> Bool {
        guard let request, request.host == address.host, request.port == address.port,
              request.path == address.path else { return false }
        return request.scheme == address.scheme || request.scheme == (address.scheme == "wss" ? "https" : "http")
    }

    mutating func receive(_ text: String) throws -> Action {
        if text.first == "0", !opened {
            let data = Data(text.dropFirst().utf8)
            guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  payload["sid"] is String else { throw Failure.unexpectedPacket }
            let interval = min(180_000, max(1_000, payload["pingInterval"] as? Int ?? 25_000))
            let grace = min(120_000, max(1_000, payload["pingTimeout"] as? Int ?? 20_000))
            timeout = .milliseconds(interval + grace + 2_000)
            opened = true
            return .send("40")
        }
        if text.first == "2" { return .send("3" + text.dropFirst()) }
        if text == "1" || text.hasPrefix("41") || text.hasPrefix("44") { throw Failure.disconnected }
        if text.hasPrefix("40"), opened, !authenticating {
            authenticating = true
            return .authenticate
        }
        guard text.hasPrefix("42["), authenticating else { return .ignore }
        guard let packet = try JSONSerialization.jsonObject(with: Data(text.dropFirst(2).utf8)) as? [Any],
              let event = packet.first as? String else { throw Failure.unexpectedPacket }
        if event == "invalid_token" { throw Failure.rejected }
        if event == "init" {
            ready = true
            return .deliver(.connected)
        }
        guard ready else { return .ignore }
        switch event {
        case "item_added", "item_updated", "item_removed", "items_added", "items_updated", "items_removed":
            let payload = packet.dropFirst().first
            let rows = payload as? [[String: Any]] ?? (payload as? [String: Any]).map { [$0] } ?? []
            return .deliver(.changed(Set(rows.prefix(256).compactMap { $0["id"] as? String })))
        case "library_added", "library_updated", "library_removed", "scan_complete",
             "podcast_episode_downloaded", "podcast_episode_removed", "author_updated", "series_updated":
            return .deliver(.changed([]))
        default:
            return .ignore
        }
    }
}

extension AudiobookshelfServiceClient {
    public func listenForLibraryEvents(
        using session: URLSession? = nil,
        receive: @escaping @Sendable (AudiobookshelfLibraryEvent) async -> Void
    ) async throws {
        guard let baseURL else { throw URLError(.badURL) }
        let address = try AudiobookshelfSocketProtocol.endpoint(base: baseURL)
        let token = try await socketBearer()
        let transport = session ?? URLSession(configuration: .ephemeral)
        defer { if session == nil { transport.invalidateAndCancel() } }
        let socket = transport.webSocketTask(with: address)
        socket.maximumMessageSize = 16 * 1024 * 1024
        defer { socket.cancel(with: .goingAway, reason: nil) }
        try Task.checkCancellation()
        socket.resume()
        do {
            try await withTaskCancellationHandler {
                var state = AudiobookshelfSocketProtocol()
                while !Task.isCancelled {
                    let timeout = state.timeout
                    let timer = Task {
                        try await Task.sleep(for: timeout)
                        socket.cancel(with: .goingAway, reason: nil)
                    }
                    defer { timer.cancel() }
                    let message = try await socket.receive()
                    try Task.checkCancellation()
                    guard case let .string(text) = message else { continue }
                    switch try state.receive(text) {
                    case .send(let reply): try await socket.send(.string(reply))
                    case .authenticate:
                        guard AudiobookshelfSocketProtocol.matchesEndpoint(socket.currentRequest?.url, address: address),
                              AudiobookshelfSocketProtocol.matchesEndpoint(socket.response?.url, address: address) else {
                            throw URLError(.badURL)
                        }
                        let payload = try JSONEncoder().encode(["auth", token])
                        try await socket.send(.string("42" + String(decoding: payload, as: UTF8.self)))
                    case .deliver(let event): await receive(event)
                    case .ignore: break
                    }
                }
            } onCancel: {
                socket.cancel(with: .goingAway, reason: nil)
            }
        } catch AudiobookshelfSocketProtocol.Failure.rejected {
            if try await socketBearer() == token { invalidateSession() }
            throw AudiobookshelfServiceError.authenticationFailed
        }
    }
}
