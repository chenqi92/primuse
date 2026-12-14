import Foundation
import Network

public struct TVTuningLink: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let host: String
    public let port: UInt16
    private let pairing: LANPairLink

    public init?(host: String, port: UInt16, key: Data = LANSyncCrypto.randomKey()) {
        guard let ip = IPv4Address(host), ip.rawValue.first != 127,
              InsecureHTTPHostPolicy.isPrivateIPAddressLiteral(host),
              port >= 1024, key.count == 32 else { return nil }
        self.id = UUID()
        self.host = host
        self.port = port
        self.pairing = LANPairLink(host: host, port: Int(port), key: key)
    }

    public var qrContent: String {
        pairing.qrContent.replacingOccurrences(of: "primuse://pair?", with: "primuse://tune?")
    }

    public init?(url: URL) {
        guard url.scheme == "primuse", url.host == "tune", url.absoluteString.utf8.count < 512,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.host = "pair"
        guard let url = parts.url, let link = LANPairLink(url: url), let port = UInt16(exactly: link.port) else { return nil }
        self.init(host: link.host, port: port, key: link.key)
    }

    public enum Message: Sendable, Codable, Equatable {
        case join
        case ready(TVSoundProfile, rate: Double)
        case edit(TVSoundProfile)
        case applied
    }

    private struct Packet: Codable {
        let sequence: UInt64
        let message: Message
    }

    public static let limit = 16_384

    public func encode(_ message: Message, sequence: UInt64) -> Data? {
        guard let data = try? JSONEncoder().encode(Packet(sequence: sequence, message: message)),
              let sealed = LANSyncCrypto.seal(data, key: pairing.key), sealed.count <= Self.limit else { return nil }
        return sealed
    }

    public func decode(_ data: Data, sequence: UInt64) -> Message? {
        guard data.count <= Self.limit, let payload = LANSyncCrypto.open(data, key: pairing.key),
              let packet = try? JSONDecoder().decode(Packet.self, from: payload),
              packet.sequence == sequence else { return nil }
        return packet.message
    }
}

/// One encrypted, ordered stream per QR code. The server retires the key on disconnection.
@MainActor
public final class TVTuningChannel {
    private let connection: NWConnection
    private let link: TVTuningLink
    private var incoming: UInt64 = 0
    private var outgoing: UInt64 = 0
    private var closed = false
    private var receiveMessage: ((TVTuningLink.Message) -> Void)?
    private var onEnd: (() -> Void)?

    public init(link: TVTuningLink, incoming: NWConnection? = nil) {
        self.link = link
        connection = incoming ?? NWConnection(host: NWEndpoint.Host(link.host), port: NWEndpoint.Port(rawValue: link.port)!, using: .tcp)
    }

    public func start(receive: @escaping (TVTuningLink.Message) -> Void, ended: @escaping () -> Void) {
        receiveMessage = receive
        onEnd = ended
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { @MainActor in self?.stop() } }
        }
        connection.start(queue: .global(qos: .userInitiated))
        read(size: 2, header: true)
    }

    public func send(_ message: TVTuningLink.Message) {
        guard !closed, let payload = link.encode(message, sequence: outgoing) else { stop(); return }
        outgoing &+= 1
        var data = Data([UInt8(payload.count >> 8), UInt8(payload.count & 255)])
        data.append(payload)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { Task { @MainActor in self?.stop() } }
        })
    }

    public func stop() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        receiveMessage = nil
        let end = onEnd
        onEnd = nil
        end?()
    }

    private func read(size: Int, header: Bool) {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self] data, _, _, error in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                guard error == nil, let data, data.count == size else { self.stop(); return }
                if header {
                    let length = data.reduce(0) { ($0 << 8) | Int($1) }
                    guard (28...TVTuningLink.limit).contains(length) else { self.stop(); return }
                    self.read(size: length, header: false)
                } else {
                    guard let message = self.link.decode(data, sequence: self.incoming) else { self.stop(); return }
                    self.incoming &+= 1
                    self.receiveMessage?(message)
                    self.read(size: 2, header: true)
                }
            }
        }
    }
}
