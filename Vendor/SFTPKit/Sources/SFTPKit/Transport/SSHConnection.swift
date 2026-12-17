import CryptoKit
import Darwin
import Foundation

/// Internal signal raised when initial modern-only SSH KEX fails and `.modernWithLegacyFallback` is permitted to retry.
struct SSHLegacyFallbackSignal: Error {
    let underlyingError: Error
}

/// SSH authentication credentials supported by `SFTPKit`.
public enum SFTPAuthentication: Sendable {
    /// Tries RFC 4252 `"password"` and automatically answers RFC 4256 `"keyboard-interactive"` PAM prompts if requested by server.
    case password(username: String, password: String)
    /// Authenticates via parsed `SSHPrivateKey` (Ed25519, ECDSA P-256/384/521, RSA `rsa-sha2-512/256`/`ssh-rsa`, or legacy DSA `ssh-dss`).
    case privateKey(username: String, key: SSHPrivateKey)
}

/// Host key validation callback invoked synchronously during SSH key exchange before any user credentials are sent.
public typealias SSHHostKeyValidator = @Sendable (_ hostKey: SSHHostPublicKey) throws -> Void

/// Pure-Swift 6 SSHv2 connection actor managing version banner exchange, two-tier KEX negotiation,
/// mid-session rekeying, host-key TOFU verification, user authentication, and a flow-controlled `"sftp"` subsystem channel.
actor SSHConnection {
    static let clientBanner = "SSH-2.0-SFTPKit_1.0"
    static let initialLocalWindow: UInt32 = 4 * 1024 * 1024 // 4 MiB
    static let windowRefillThreshold: UInt32 = 2 * 1024 * 1024
    static let localMaxPacketSize: UInt32 = 262_144

    // SSH message numbers (RFC 4253 / 4252 / 4254 / 4256 / 4419 / 8308)
    static let msgDisconnect: UInt8          = 1
    static let msgIgnore: UInt8              = 2
    static let msgUnimplemented: UInt8       = 3
    static let msgDebug: UInt8               = 4
    static let msgServiceRequest: UInt8      = 5
    static let msgServiceAccept: UInt8       = 6
    static let msgExtInfo: UInt8             = 7
    static let msgKexInit: UInt8             = 20
    static let msgNewKeys: UInt8             = 21
    static let msgKexDHInit: UInt8           = 30 // also SSH_MSG_KEX_ECDH_INIT
    static let msgKexDHReply: UInt8          = 31 // also SSH_MSG_KEX_ECDH_REPLY & SSH_MSG_KEX_DH_GEX_GROUP
    static let msgKexDHGexInit: UInt8        = 32
    static let msgKexDHGexReply: UInt8       = 33
    static let msgKexDHGexRequest: UInt8     = 34
    static let msgUserAuthRequest: UInt8     = 50
    static let msgUserAuthFailure: UInt8     = 51
    static let msgUserAuthSuccess: UInt8     = 52
    static let msgUserAuthBanner: UInt8      = 53
    static let msgUserAuthPkOK: UInt8        = 60 // also SSH_MSG_USERAUTH_INFO_REQUEST
    static let msgUserAuthInfoResponse: UInt8 = 61
    static let msgGlobalRequest: UInt8       = 80
    static let msgRequestFailure: UInt8      = 82
    static let msgChannelOpen: UInt8         = 90
    static let msgChannelOpenConfirm: UInt8  = 91
    static let msgChannelOpenFailure: UInt8  = 92
    static let msgChannelWindowAdjust: UInt8 = 93
    static let msgChannelData: UInt8         = 94
    static let msgChannelExtendedData: UInt8 = 95
    static let msgChannelEOF: UInt8          = 96
    static let msgChannelClose: UInt8        = 97
    static let msgChannelRequest: UInt8      = 98
    static let msgChannelSuccess: UInt8      = 99
    static let msgChannelFailure: UInt8      = 100

    let transport: any SSHTransport
    let cipherPreference: SFTPCipherPreference
    let allowLegacyAlgorithms: Bool
    let usedLegacyFallback: Bool
    let hostKeyValidator: SSHHostKeyValidator

    var rawBuffer = Data()
    var inboundCipher: any SSHPacketCipher = PlaintextSSHCipher()
    var outboundCipher: any SSHPacketCipher = PlaintextSSHCipher()
    var inboundSeq: UInt32 = 0
    var outboundSeq: UInt32 = 0

    var serverBanner = ""
    var sessionID: Data?
    var strictKexActive = false
    var initialKexDone = false
    var hostKeyVerificationFailed = false
    var serverSigAlgs: [String]?
    var negotiatedAlgorithms: SSHNegotiatedAlgorithms?

    let localChannelID: UInt32 = 0
    var remoteChannelID: UInt32 = 0
    var remoteWindowBytes: UInt64 = 0
    var remoteMaxPacketSize: Int = 32_768
    var localWindowConsumedSinceAdjust: UInt32 = 0
    var windowWaiters: [CheckedContinuation<Void, Error>] = []

    var sftpStreamBuffer = Data()
    var sftpPacketWaiters: [CheckedContinuation<Data, Error>] = []
    var readySFTPPackets: [Data] = []
    private var frameSendBusy = false
    private var frameSendWaiters: [CheckedContinuation<Void, Never>] = []
    private var packetSendBusy = false
    private var packetSendWaiters: [CheckedContinuation<Void, Never>] = []
    private var readerLoopTask: Task<Void, Never>?
    private(set) var terminalError: Error?
    private(set) var isClosed = false

    init(
        transport: any SSHTransport,
        cipherPreference: SFTPCipherPreference,
        allowLegacyAlgorithms: Bool,
        usedLegacyFallback: Bool,
        hostKeyValidator: @escaping SSHHostKeyValidator
    ) {
        self.transport = transport
        self.cipherPreference = cipherPreference
        self.allowLegacyAlgorithms = allowLegacyAlgorithms
        self.usedLegacyFallback = usedLegacyFallback
        self.hostKeyValidator = hostKeyValidator
    }

    func establishSFTPSubsystem(authentication: SFTPAuthentication) async throws {
        try await transport.connect()
        try await exchangeBanners()
        try await performKeyExchange(serverKexInitPayload: nil)
        initialKexDone = true
        try await authenticate(authentication)
        try await openSFTPChannel()
        startBackgroundReader()
    }

    func canRetryWithLegacyAlgorithms(after error: Error) -> Bool {
        guard !allowLegacyAlgorithms, !initialKexDone, !hostKeyVerificationFailed else {
            return false
        }
        if let sftpErr = error as? SFTPError {
            switch sftpErr {
            case .hostKeyMismatch:
                return false
            case .keyExchangeFailed:
                return true
            case .channelClosed, .transportError, .protocolError:
                // Only retry if we already shook hands with a real SSHv2 banner and got dropped during KEX
                return !serverBanner.isEmpty
            default:
                return false
            }
        }
        return false
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        let err = terminalError ?? SFTPError.channelClosed
        terminalError = err
        readerLoopTask?.cancel()
        readerLoopTask = nil
        await transport.close()

        let wWaiters = windowWaiters
        windowWaiters.removeAll()
        for w in wWaiters { w.resume(throwing: err) }

        let pWaiters = sftpPacketWaiters
        sftpPacketWaiters.removeAll()
        for p in pWaiters { p.resume(throwing: err) }
    }

    var isActive: Bool {
        !isClosed && terminalError == nil
    }

    // MARK: - SFTP Frame Send & Receive over SSH Session Channel

    func sendSFTPFrame(_ sftpBody: Data) async throws {
        await acquireFrameSendLock()
        defer { releaseFrameSendLock() }

        if let terminalError { throw terminalError }
        guard !isClosed else { throw SFTPError.channelClosed }

        var framed = SSHWriter(capacity: 4 + sftpBody.count)
        framed.writeUInt32(UInt32(sftpBody.count))
        framed.writeRawBytes(sftpBody)
        let full = framed.data

        var offset = full.startIndex
        while offset < full.endIndex {
            while remoteWindowBytes == 0 {
                if let terminalError { throw terminalError }
                guard !isClosed else { throw SFTPError.channelClosed }
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    self.windowWaiters.append(cont)
                }
            }
            let allowed = min(
                full.endIndex - offset,
                max(1024, remoteMaxPacketSize - 64),
                Int(min(remoteWindowBytes, UInt64(Int.max)))
            )
            let chunk = full[offset..<(offset + allowed)]
            remoteWindowBytes -= UInt64(allowed)
            offset += allowed

            var pkt = SSHWriter(capacity: 9 + allowed)
            pkt.writeByte(Self.msgChannelData)
            pkt.writeUInt32(remoteChannelID)
            pkt.writeDataSliceString(chunk)
            try await sendPacket(pkt.data)
        }
    }

    private func acquireFrameSendLock() async {
        if !frameSendBusy {
            frameSendBusy = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            frameSendWaiters.append(cont)
        }
    }

    private func releaseFrameSendLock() {
        if !frameSendWaiters.isEmpty {
            let next = frameSendWaiters.removeFirst()
            next.resume()
        } else {
            frameSendBusy = false
        }
    }

    private func acquirePacketSendLock() async {
        if !packetSendBusy {
            packetSendBusy = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            packetSendWaiters.append(cont)
        }
    }

    private func releasePacketSendLock() {
        if !packetSendWaiters.isEmpty {
            let next = packetSendWaiters.removeFirst()
            next.resume()
        } else {
            packetSendBusy = false
        }
    }

    func receiveSFTPFrame() async throws -> Data {
        if !readySFTPPackets.isEmpty {
            return readySFTPPackets.removeFirst()
        }
        if let terminalError { throw terminalError }
        guard !isClosed else { throw SFTPError.channelClosed }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            self.sftpPacketWaiters.append(cont)
        }
    }

    // MARK: - Channel Open & SFTP Subsystem

    private func openSFTPChannel() async throws {
        var open = SSHWriter(capacity: 48)
        open.writeByte(Self.msgChannelOpen)
        open.writeString("session")
        open.writeUInt32(localChannelID)
        open.writeUInt32(Self.initialLocalWindow)
        open.writeUInt32(Self.localMaxPacketSize)
        try await sendPacket(open.data)

        while true {
            let pkt = try await readNextControlPacket()
            guard let msg = pkt.first else { continue }
            if msg == Self.msgChannelOpenConfirm {
                var r = SSHReader(data: pkt)
                _ = try r.readByte()
                let recipient = try r.readUInt32()
                guard recipient == localChannelID else { continue }
                self.remoteChannelID = try r.readUInt32()
                self.remoteWindowBytes = UInt64(try r.readUInt32())
                self.remoteMaxPacketSize = max(4096, Int(try r.readUInt32()))
                break
            } else if msg == Self.msgChannelOpenFailure {
                throw SFTPError.protocolError("SSH server rejected session channel open")
            }
        }

        var sub = SSHWriter(capacity: 48)
        sub.writeByte(Self.msgChannelRequest)
        sub.writeUInt32(remoteChannelID)
        sub.writeString("subsystem")
        sub.writeBool(true) // want_reply
        sub.writeString("sftp")
        try await sendPacket(sub.data)

        while true {
            let pkt = try await readNextControlPacket()
            guard let msg = pkt.first else { continue }
            if msg == Self.msgChannelSuccess {
                return
            } else if msg == Self.msgChannelFailure {
                throw SFTPError.protocolError("SSH server rejected SFTP subsystem request")
            } else if msg == Self.msgChannelWindowAdjust {
                try applyInboundWindowAdjust(pkt)
            } else if msg == Self.msgChannelData {
                try handleInboundChannelData(pkt)
            }
        }
    }

    // MARK: - Background Packet Multiplexer & Window Replenishment

    private func startBackgroundReader() {
        readerLoopTask = Task { [weak self] in
            guard let self else { return }
            await self.runBackgroundReader()
        }
    }

    private func runBackgroundReader() async {
        do {
            while !Task.isCancelled && !isClosed {
                let pkt = try await readRawTransportPacket()
                guard let msg = pkt.first else { continue }
                switch msg {
                case Self.msgChannelData:
                    try handleInboundChannelData(pkt)
                    try await replenishLocalWindowIfNeeded()
                case Self.msgChannelExtendedData:
                    var r = SSHReader(data: pkt)
                    _ = try r.readByte()
                    _ = try r.readUInt32()
                    _ = try r.readUInt32()
                    let stderrBytes = try r.readDataString()
                    localWindowConsumedSinceAdjust &+= UInt32(clamping: stderrBytes.count)
                    try await replenishLocalWindowIfNeeded()
                case Self.msgChannelWindowAdjust:
                    try applyInboundWindowAdjust(pkt)
                case Self.msgKexInit:
                    try await performKeyExchange(serverKexInitPayload: pkt)
                case Self.msgGlobalRequest:
                    try await replyGlobalRequestFailureIfNeeded(pkt)
                case Self.msgIgnore, Self.msgDebug, Self.msgUnimplemented:
                    continue
                case Self.msgChannelEOF, Self.msgChannelClose, Self.msgDisconnect:
                    throw SFTPError.channelClosed
                default:
                    continue
                }
            }
        } catch {
            if terminalError == nil {
                terminalError = error
            }
            await close()
        }
    }

    private func handleInboundChannelData(_ pkt: Data) throws {
        var r = SSHReader(data: pkt)
        _ = try r.readByte()
        let recipient = try r.readUInt32()
        guard recipient == localChannelID else { return }
        let chunk = try r.readDataString()
        localWindowConsumedSinceAdjust &+= UInt32(clamping: chunk.count)
        sftpStreamBuffer.append(chunk)

        while sftpStreamBuffer.count >= 4 {
            let s = sftpStreamBuffer.startIndex
            let frameLen = Int(
                (UInt32(sftpStreamBuffer[s]) << 24) |
                (UInt32(sftpStreamBuffer[s + 1]) << 16) |
                (UInt32(sftpStreamBuffer[s + 2]) << 8) |
                UInt32(sftpStreamBuffer[s + 3])
            )
            guard frameLen >= 1, frameLen <= 33_554_432 else {
                throw SFTPError.protocolError("Invalid SFTP packet length \(frameLen)")
            }
            guard sftpStreamBuffer.count >= 4 + frameLen else { break }
            let frame = sftpStreamBuffer.subdata(in: (s + 4)..<(s + 4 + frameLen))
            sftpStreamBuffer.removeSubrange(s..<(s + 4 + frameLen))
            if sftpStreamBuffer.isEmpty {
                sftpStreamBuffer = Data()
            }

            if !sftpPacketWaiters.isEmpty {
                let waiter = sftpPacketWaiters.removeFirst()
                waiter.resume(returning: frame)
            } else {
                readySFTPPackets.append(frame)
            }
        }
    }

    private func replenishLocalWindowIfNeeded() async throws {
        guard localWindowConsumedSinceAdjust >= Self.windowRefillThreshold else { return }
        let delta = localWindowConsumedSinceAdjust
        localWindowConsumedSinceAdjust = 0
        var adj = SSHWriter(capacity: 9)
        adj.writeByte(Self.msgChannelWindowAdjust)
        adj.writeUInt32(remoteChannelID)
        adj.writeUInt32(delta)
        try await sendPacket(adj.data)
    }

    private func applyInboundWindowAdjust(_ pkt: Data) throws {
        var r = SSHReader(data: pkt)
        _ = try r.readByte()
        let recipient = try r.readUInt32()
        guard recipient == localChannelID else { return }
        let added = UInt64(try r.readUInt32())
        remoteWindowBytes &+= added
        if remoteWindowBytes > 0 && !windowWaiters.isEmpty {
            let waiters = windowWaiters
            windowWaiters.removeAll()
            for w in waiters { w.resume() }
        }
    }

    func replyGlobalRequestFailureIfNeeded(_ pkt: Data) async throws {
        var r = SSHReader(data: pkt)
        _ = try r.readByte()
        _ = try r.readString()
        let wantReply = try r.readBool()
        if wantReply {
            try await sendPacket(Data([Self.msgRequestFailure]))
        }
    }

    // MARK: - Low-Level Packet Framing

    func sendPacket(_ payload: Data) async throws {
        await acquirePacketSendLock()
        defer { releasePacketSendLock() }

        let seq = outboundSeq
        outboundSeq &+= 1
        let encrypted = try outboundCipher.encryptPacket(payload: payload, sequenceNumber: seq)
        try await transport.send(encrypted)
    }

    func readRawTransportPacket() async throws -> Data {
        while true {
            if let (payload, consumed) = try inboundCipher.decryptPacket(from: rawBuffer, sequenceNumber: inboundSeq) {
                inboundSeq &+= 1
                rawBuffer.removeSubrange(rawBuffer.startIndex..<(rawBuffer.startIndex + consumed))
                if rawBuffer.isEmpty { rawBuffer = Data() }
                return payload
            }
            let chunk = try await transport.receive(maxBytes: 262_144)
            if chunk.isEmpty { throw SFTPError.channelClosed }
            rawBuffer.append(chunk)
        }
    }

    func readSpecificPacketDuringKex(expected: UInt8) async throws -> Data {
        while true {
            let pkt = try await readRawTransportPacket()
            guard let msg = pkt.first else { continue }
            if msg == expected { return pkt }
            if strictKexActive {
                throw SFTPError.protocolError("Unexpected packet \(msg) during strict KEX (expected \(expected))")
            }
            if msg == Self.msgIgnore || msg == Self.msgDebug { continue }
            if msg == Self.msgDisconnect {
                var r = SSHReader(data: pkt)
                _ = try? r.readByte()
                let code = (try? r.readUInt32()) ?? 0
                let desc = (try? r.readString()) ?? "SSH disconnected (\(code))"
                if code == 3 { // SSH_DISCONNECT_KEY_EXCHANGE_FAILED
                    throw SFTPError.keyExchangeFailed(desc)
                }
                throw SFTPError.channelClosed
            }
            throw SFTPError.protocolError("Unexpected SSH message \(msg) during KEX")
        }
    }

    func readNextControlPacket() async throws -> Data {
        while true {
            let pkt = try await readRawTransportPacket()
            guard let msg = pkt.first else { continue }
            switch msg {
            case Self.msgIgnore, Self.msgDebug, Self.msgUnimplemented:
                continue
            case Self.msgExtInfo:
                parseExtInfo(pkt)
                continue
            case Self.msgGlobalRequest:
                try await replyGlobalRequestFailureIfNeeded(pkt)
                continue
            case Self.msgKexInit:
                try await performKeyExchange(serverKexInitPayload: pkt)
                continue
            case Self.msgDisconnect:
                var r = SSHReader(data: pkt)
                _ = try? r.readByte()
                let code = (try? r.readUInt32()) ?? 0
                let desc = (try? r.readString()) ?? "SSH disconnected (\(code))"
                throw SFTPError.transportError(desc, posixCode: ECONNRESET)
            default:
                return pkt
            }
        }
    }

    private func parseExtInfo(_ pkt: Data) {
        var r = SSHReader(data: pkt)
        _ = try? r.readByte()
        guard let count = try? r.readUInt32() else { return }
        for _ in 0..<min(count, 32) {
            guard let name = try? r.readString(maxLength: 256),
                  let val = try? r.readString(maxLength: 16_384) else { break }
            if name == "server-sig-algs" {
                serverSigAlgs = val.split(separator: ",").map(String.init)
            }
        }
    }
}
