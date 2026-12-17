import Darwin
import Foundation
import Network

/// Abstract byte-stream transport for `SSHConnection` (enables deterministic in-memory testing & `NWConnection` production sockets).
public protocol SSHTransport: Sendable {
    func connect() async throws
    func send(_ data: Data) async throws
    func receive(maxBytes: Int) async throws -> Data
    func close() async
}

public typealias SSHTransportFactory = @Sendable (_ host: String, _ port: UInt16) -> any SSHTransport

/// Production `Network.framework` TCP transport for SSHv2 / SFTP.
public final class NWConnectionSSHTransport: SSHTransport, @unchecked Sendable {
    private let host: String
    private let port: UInt16
    private let connectTimeout: TimeInterval
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var connection: NWConnection?
    private var isClosed = false

    public init(host: String, port: UInt16, connectTimeout: TimeInterval = 15) {
        self.host = host
        self.port = port
        self.connectTimeout = max(1, connectTimeout)
        self.queue = DispatchQueue(label: "com.sftpkit.nw.\(host):\(port)")
    }

    public func connect() async throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let params = NWParameters(tls: nil, tcp: tcp)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SFTPError.invalidConfiguration("Invalid SSH TCP port \(port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        lock.withLock {
            self.connection = conn
        }

        let gate = ConnectGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                gate.install(cont)
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        gate.resume(.success(()))
                    case .failed(let err):
                        gate.resume(.failure(Self.mapNWError(err)))
                    case .waiting(let err):
                        if case .posix(let code) = err, code == .ECONNREFUSED {
                            gate.resume(.failure(Self.mapNWError(err)))
                        }
                    case .cancelled:
                        gate.resume(.failure(SFTPError.channelClosed))
                    default:
                        break
                    }
                }
                conn.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + self.connectTimeout) {
                    if gate.resume(.failure(SFTPError.timeout)) {
                        conn.cancel()
                    }
                }
            }
        } onCancel: {
            if gate.resume(.failure(CancellationError())) {
                conn.cancel()
            }
        }
    }

    public func send(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let conn = try activeConnection()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: Self.mapNWError(err))
                } else {
                    cont.resume()
                }
            })
        }
    }

    public func receive(maxBytes: Int = 262_144) async throws -> Data {
        let conn = try activeConnection()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: max(4096, maxBytes)) { content, _, isComplete, err in
                if let err {
                    cont.resume(throwing: Self.mapNWError(err))
                    return
                }
                if let content, !content.isEmpty {
                    cont.resume(returning: content)
                    return
                }
                if isComplete {
                    cont.resume(throwing: SFTPError.channelClosed)
                    return
                }
                cont.resume(returning: Data())
            }
        }
    }

    public func close() async {
        let conn: NWConnection? = lock.withLock {
            guard !isClosed else { return nil }
            isClosed = true
            let c = connection
            connection = nil
            return c
        }
        conn?.stateUpdateHandler = nil
        conn?.cancel()
    }

    private func activeConnection() throws -> NWConnection {
        try lock.withLock {
            guard !isClosed, let connection else {
                throw SFTPError.channelClosed
            }
            return connection
        }
    }

    private static func mapNWError(_ error: NWError) -> SFTPError {
        switch error {
        case .posix(let code):
            return .transportError(error.localizedDescription, posixCode: code.rawValue)
        case .dns(let dns):
            return .transportError("DNS failure (\(dns))", posixCode: EHOSTUNREACH)
        case .tls(let tls):
            return .transportError("TLS failure (\(tls))", posixCode: EIO)
        default:
            return .transportError(error.localizedDescription, posixCode: EIO)
        }
    }
}

private final class ConnectGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Error>?
    private var early: Result<Void, Error>?

    func install(_ c: CheckedContinuation<Void, Error>) {
        let pending: Result<Void, Error>? = lock.withLock {
            if let early {
                self.early = nil
                return early
            }
            self.cont = c
            return nil
        }
        if let pending {
            c.resume(with: pending)
        }
    }

    @discardableResult
    func resume(_ result: Result<Void, Error>) -> Bool {
        let target: CheckedContinuation<Void, Error>? = lock.withLock {
            if let c = cont {
                cont = nil
                return c
            }
            if early == nil {
                early = result
                return nil
            }
            return nil
        }
        if let target {
            target.resume(with: result)
            return true
        }
        return false
    }
}
