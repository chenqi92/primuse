import Foundation
import Network

/// Pluggable transport abstraction for SMB2/3 Direct TCP (4-byte NetBIOS Session Service framing).
/// Allows connecting over standard `NWConnection` TCP sockets, virtual tunnels (e.g. Palveni Connect),
/// or deterministic in-memory test transports.
public protocol SMBTransport: Sendable {
    func connect() async throws
    func sendFrame(_ payload: Data) async throws
    func receiveFrame() async throws -> Data
    func close() async
}

/// Non-blocking `Network.NWConnection` TCP transport with `TCP_NODELAY` and NetBIOS Session Service framing.
public final class NWConnectionTransport: SMBTransport, @unchecked Sendable {
    private let host: String
    private let port: UInt16
    private let queue: DispatchQueue
    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private var isClosed = false

    public init(host: String, port: UInt16 = 445) {
        var normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedHost.hasPrefix("["), normalizedHost.hasSuffix("]"), normalizedHost.count >= 2 {
            normalizedHost = String(normalizedHost.dropFirst().dropLast())
        }
        if normalizedHost.contains("%25") {
            normalizedHost = normalizedHost.replacingOccurrences(of: "%25", with: "%")
        }
        self.host = normalizedHost
        self.port = port
        self.queue = DispatchQueue(label: "com.welape.smbkit.transport.\(UUID().uuidString.prefix(8))", qos: .userInitiated)
    }

    public func connect() async throws {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 30
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SMBError.invalidConfiguration("Invalid port \(port)")
        }
        let endpoint = NWEndpoint.Host(host)
        let conn = NWConnection(host: endpoint, port: nwPort, using: params)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.isClosed else {
                    cont.resume(throwing: SMBError.transportClosed)
                    return
                }
                self.connection = conn
                final class ResumeOnce: @unchecked Sendable {
                    var done = false
                }
                let gate = ResumeOnce()
                conn.stateUpdateHandler = { state in
                    guard !gate.done else { return }
                    switch state {
                    case .ready:
                        gate.done = true
                        cont.resume()
                    case .failed(let err):
                        gate.done = true
                        cont.resume(throwing: Self.mapNWError(err))
                    case .cancelled:
                        gate.done = true
                        cont.resume(throwing: SMBError.transportClosed)
                    default:
                        break
                    }
                }
                conn.start(queue: self.queue)
            }
        }
    }

    public func sendFrame(_ payload: Data) async throws {
        guard payload.count <= 0x00FF_FFFF else {
            throw SMBError.invalidConfiguration("SMB frame size \(payload.count) exceeds 16 MiB Direct TCP limit")
        }
        var packet = Data(capacity: 4 + payload.count)
        let len = UInt32(payload.count)
        packet.append(0x00) // NetBIOS Session Message type
        packet.append(UInt8((len >> 16) & 0xFF))
        packet.append(UInt8((len >> 8) & 0xFF))
        packet.append(UInt8(len & 0xFF))
        packet.append(payload)
        let framed = packet

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.isClosed, let conn = self.connection else {
                    cont.resume(throwing: SMBError.transportClosed)
                    return
                }
                conn.send(content: framed, completion: .contentProcessed { err in
                    if let err {
                        cont.resume(throwing: Self.mapNWError(err))
                    } else {
                        cont.resume()
                    }
                })
            }
        }
    }

    public func receiveFrame() async throws -> Data {
        while true {
            let header = try await readExact(byteCount: 4)
            let msgType = header[header.startIndex]
            let length = (Int(header[header.startIndex + 1]) << 16)
                | (Int(header[header.startIndex + 2]) << 8)
                | Int(header[header.startIndex + 3])

            if msgType == 0x85 && length == 0 {
                // NetBIOS Session Keepalive frame; skip transparently.
                continue
            }
            guard msgType == 0x00 else {
                throw SMBError.malformedPacket("Unexpected NetBIOS session frame type 0x\(String(msgType, radix: 16))")
            }
            if length == 0 {
                return Data()
            }
            return try await readExact(byteCount: length)
        }
    }

    public func close() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                self.isClosed = true
                self.receiveBuffer.removeAll(keepingCapacity: false)
                if let conn = self.connection {
                    self.connection = nil
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                }
                cont.resume()
            }
        }
    }

    private func readExact(byteCount: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            queue.async {
                self.fulfillRead(byteCount: byteCount, continuation: cont)
            }
        }
    }

    private func fulfillRead(byteCount: Int, continuation: CheckedContinuation<Data, Error>) {
        guard !isClosed, let conn = connection else {
            continuation.resume(throwing: SMBError.transportClosed)
            return
        }
        if receiveBuffer.count >= byteCount {
            let start = receiveBuffer.startIndex
            let chunk = Data(receiveBuffer[start..<(start + byteCount)])
            receiveBuffer.removeSubrange(start..<(start + byteCount))
            if receiveBuffer.isEmpty {
                receiveBuffer = Data()
            }
            continuation.resume(returning: chunk)
            return
        }
        let needed = byteCount - receiveBuffer.count
        conn.receive(minimumIncompleteLength: 1, maximumLength: max(needed, 262_144)) { data, _, isComplete, err in
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                if self.receiveBuffer.count >= byteCount {
                    let start = self.receiveBuffer.startIndex
                    let chunk = Data(self.receiveBuffer[start..<(start + byteCount)])
                    self.receiveBuffer.removeSubrange(start..<(start + byteCount))
                    if self.receiveBuffer.isEmpty {
                        self.receiveBuffer = Data()
                    }
                    continuation.resume(returning: chunk)
                    return
                }
            }
            if let err {
                continuation.resume(throwing: Self.mapNWError(err))
                return
            }
            if isComplete {
                continuation.resume(throwing: SMBError.transportClosed)
                return
            }
            self.fulfillRead(byteCount: byteCount, continuation: continuation)
        }
    }

    private static func mapNWError(_ error: NWError) -> SMBError {
        switch error {
        case .posix(let code):
            return .transportError(error.localizedDescription, posixCode: code.rawValue)
        default:
            return .transportError(error.localizedDescription, posixCode: nil)
        }
    }
}
