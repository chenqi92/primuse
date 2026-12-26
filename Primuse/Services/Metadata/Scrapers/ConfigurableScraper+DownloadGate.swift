import Foundation
import Network
import PrimuseKit

extension HTTPEndpointConnectionGate {
    func withPermit<T>(
        endpoint: String,
        lane: Lane = .standard,
        operation: () async throws -> T
    ) async throws -> T {
        let permit = try await acquire(endpoint: endpoint, lane: lane)
        defer { permit.release() }
        return try await operation()
    }
}

extension PlainHTTPClient {
    static func data(
        for request: URLRequest,
        maxBytes: Int = defaultMaxBytes
    ) async throws -> (Data, URLResponse) {
        let first = try await singleDataExchange(for: request, maxBytes: maxBytes)
        guard let retryRequest = TrustedHTTPTransport.digestRetryRequest(
            for: request,
            response: first.1
        ) else {
            return first
        }
        return try await singleDataExchange(for: retryRequest, maxBytes: maxBytes)
    }

    /// Disk-backed download for large cleartext responses. Acquires a per-endpoint
    /// connection gate permit and refreshes an idle chunk timer on incoming bytes
    /// so redirected media streams with short request timeouts do not abort mid-file.
    static func download(
        for request: URLRequest,
        maximumRangedBodyBytes: Int? = nil,
        wholeResponsePrefixLimit: Int? = nil
    ) async throws -> (URL, URLResponse) {
        let first = try await gatedDownloadAttempt(
            for: request,
            maximumRangedBodyBytes: maximumRangedBodyBytes,
            wholeResponsePrefixLimit: wholeResponsePrefixLimit
        )
        guard let retryRequest = TrustedHTTPTransport.digestRetryRequest(
            for: request,
            response: first.1
        ) else {
            return first
        }
        try? FileManager.default.removeItem(at: first.0)
        return try await gatedDownloadAttempt(
            for: retryRequest,
            maximumRangedBodyBytes: maximumRangedBodyBytes,
            wholeResponsePrefixLimit: wholeResponsePrefixLimit
        )
    }

    private static func gatedDownloadAttempt(
        for request: URLRequest,
        maximumRangedBodyBytes: Int?,
        wholeResponsePrefixLimit: Int?
    ) async throws -> (URL, URLResponse) {
        try Task.checkCancellation()
        guard let url = request.url,
              url.scheme?.lowercased() == "http",
              let host = url.host,
              let rawPort = UInt16(exactly: url.port ?? 80),
              let port = NWEndpoint.Port(rawValue: rawPort) else {
            throw ScraperError.networkError("Invalid HTTP URL: \(request.url?.absoluteString ?? "nil")")
        }

        let endpoint = NetworkEndpointIdentity(url: url)?.key ?? "\(host):\(rawPort)"
        let lane: HTTPEndpointConnectionGate.Lane =
            request.value(forHTTPHeaderField: "Range") == nil ? .standard : .media
        return try await HTTPEndpointConnectionGate.shared.withPermit(endpoint: endpoint, lane: lane) {
            try await downloadSocketAttempt(
                for: request,
                url: url,
                host: host,
                port: port,
                maximumRangedBodyBytes: maximumRangedBodyBytes,
                wholeResponsePrefixLimit: wholeResponsePrefixLimit
            )
        }
    }

    private static func downloadSocketAttempt(
        for request: URLRequest,
        url: URL,
        host: String,
        port: NWEndpoint.Port,
        maximumRangedBodyBytes: Int?,
        wholeResponsePrefixLimit: Int?
    ) async throws -> (URL, URLResponse) {
        try Task.checkCancellation()
        let parameters = NWParameters.tcp
        parameters.prohibitExpensivePaths = !request.allowsExpensiveNetworkAccess
        parameters.prohibitConstrainedPaths = !request.allowsConstrainedNetworkAccess
        let connection = NWConnection(host: socketHost(host), port: port, using: parameters)
        let queue = DispatchQueue(label: "Primuse.PlainHTTPDownload.\(UUID().uuidString)")
        let idleTimeout = request.timeoutInterval > 0 && request.timeoutInterval.isFinite
            ? min(request.timeoutInterval, 24 * 60 * 60)
            : 60
        let stateBox = try DownloadStateBox(
            maximumRangedBodyBytes: maximumRangedBodyBytes,
            wholeResponsePrefixLimit: wholeResponsePrefixLimit
        )
        let progress = TrustedHTTPTransport.DownloadProgress.observer

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let idleTimer = DispatchSource.makeTimerSource(queue: queue)
                @Sendable func refreshIdleDeadline() {
                    idleTimer.schedule(deadline: .now() + idleTimeout)
                }

                @Sendable func finish(_ result: Result<(URL, URLResponse), Error>) {
                    guard stateBox.markResumed() else { return }
                    idleTimer.cancel()
                    connection.cancel()
                    if case .failure = result { stateBox.cleanup() }
                    continuation.resume(with: result)
                }

                idleTimer.setEventHandler {
                    finish(.failure(URLError(.timedOut)))
                }
                refreshIdleDeadline()
                idleTimer.resume()

                @Sendable func completeDownload() {
                    do {
                        finish(.success(try stateBox.finalize()))
                    } catch {
                        finish(.failure(error))
                    }
                }

                @Sendable func receiveLoop() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
                        if let error {
                            finish(.failure(error))
                            return
                        }
                        if let data, !data.isEmpty {
                            refreshIdleDeadline()
                            progress?(data.count)
                        }
                        do {
                            if let data, !data.isEmpty,
                               try stateBox.consume(data, responseURL: url) {
                                completeDownload()
                                return
                            }
                        } catch {
                            finish(.failure(error))
                            return
                        }

                        if isComplete || data?.isEmpty == true {
                            completeDownload()
                        } else {
                            receiveLoop()
                        }
                    }
                }

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        refreshIdleDeadline()
                        do {
                            let payload = try buildRequestData(for: request)
                            connection.send(content: payload, completion: .contentProcessed { error in
                                if let error {
                                    finish(.failure(error))
                                } else {
                                    refreshIdleDeadline()
                                    receiveLoop()
                                }
                            })
                        } catch {
                            finish(.failure(error))
                        }
                    case .failed(let error):
                        finish(.failure(error))
                    case .cancelled:
                        finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }
}
