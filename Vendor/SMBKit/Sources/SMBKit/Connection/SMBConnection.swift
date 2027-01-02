import CryptoKit
import Foundation

/// Single sub-request inside a standalone or compound SMB2/3 transmission.
public struct SMBPendingRequestSpec: Sendable {
    public var command: SMBCommand
    public var treeID: UInt32
    public var flags: SMBHeaderFlags
    public var body: Data
    public var expectedMaxResponsePayload: Int
    public var forceSigning: Bool

    public init(
        command: SMBCommand,
        treeID: UInt32 = 0,
        flags: SMBHeaderFlags = [],
        body: Data,
        expectedMaxResponsePayload: Int = 65_536,
        forceSigning: Bool = false
    ) {
        self.command = command
        self.treeID = treeID
        self.flags = flags
        self.body = body
        self.expectedMaxResponsePayload = expectedMaxResponsePayload
        self.forceSigning = forceSigning
    }
}

/// Decoded SMB2/3 response packet (header + full raw PDU starting at the 64-byte SMB2 header).
public struct SMBResponsePDU: Sendable {
    public let header: SMB2Header
    public let rawPDU: Data

    public var body: Data {
        guard rawPDU.count > 64 else { return Data() }
        return Data(rawPDU[(rawPDU.startIndex + 64)..<rawPDU.endIndex])
    }
}

/// Swift 6 actor managing a single multiplexed SMB 2.0.2–3.1.1 TCP connection:
/// - Negotiate & Kerberos (`GSS.framework`) / NTLMv2 / Guest Session Setup
/// - Rolling SHA-512 Preauth Integrity Hash (SMB 3.1.1)
/// - Credit window scheduler & multi-credit charge computation
/// - Per-PDU HMAC-SHA256 / AES-128-CMAC / AES-128-GMAC signing & verification
/// - Session/Share AES-128/256-CCM & AES-128/256-GCM Transform encryption
/// - Related Compound request chaining
/// - `STATUS_PENDING` async tracking & structured Task cancellation via `SMB2_CANCEL`
public actor SMBConnection {
    public let configuration: SMBClientConfiguration
    internal let transport: any SMBTransport
    internal let clientGUID = UUID()

    private var readerTask: Task<Void, Never>?
    private var isConnected = false
    private var isClosed = false

    // Credit & sequence window
    private var nextMessageID: UInt64 = 0
    private var availableCredits: Int = 1
    internal var multiCreditEnabled = false
    private var creditWaiters: [(needed: Int, continuation: CheckedContinuation<Void, Error>)] = []

    // Pending in-flight requests keyed by MessageId (registered synchronously before wire send)
    private struct InFlightEntry {
        var command: SMBCommand
        var treeID: UInt32
        var asyncID: UInt64?
        var verifySignature: Bool
        var requireEncryption: Bool
        var completedResult: Result<SMBResponsePDU, Error>?
        var continuation: CheckedContinuation<SMBResponsePDU, Error>?
    }
    private var inFlight: [UInt64: InFlightEntry] = [:]

    // Session & crypto state
    public private(set) var sessionInfo: SMBNegotiatedSessionInfo?
    public private(set) var sessionID: UInt64 = 0
    internal private(set) var attemptedWireKerberos = false
    internal var preauthHash = Data(count: 64)
    internal var signingAlgorithm: SMBSigningAlgorithm = .hmacSHA256
    internal var cipher: SMBCipher?
    internal var signingRequired = false
    internal var sessionEncrypted = false
    internal var isGuestSession = false
    internal var signingKey: Data?
    internal var encryptionKey: Data?
    internal var decryptionKey: Data?
    internal var encryptedTrees: Set<UInt32> = []

    public init(configuration: SMBClientConfiguration, transport: (any SMBTransport)? = nil) {
        self.configuration = configuration
        self.transport = transport ?? NWConnectionTransport(host: configuration.host, port: configuration.port)
    }

    deinit {
        readerTask?.cancel()
    }

    internal func markAttemptedWireKerberos() {
        attemptedWireKerberos = true
    }

    internal func setSessionID(_ id: UInt64) {
        sessionID = id
    }

    internal func setSessionInfo(_ info: SMBNegotiatedSessionInfo) {
        sessionInfo = info
    }

    // MARK: - Lifecycle: Connect, Negotiate, Authenticate, Close

    public func connectAndAuthenticate() async throws -> SMBNegotiatedSessionInfo {
        if let info = sessionInfo, isConnected, !isClosed {
            return info
        }
        guard !isClosed else { throw SMBError.transportClosed }

        try await transport.connect()
        isConnected = true
        startReceiveLoop()

        do {
            let neg = try await performNegotiate()
            try await performSessionSetup(negotiated: neg)
            guard let info = sessionInfo else {
                throw SMBError.protocolViolation("Session setup completed without session info")
            }
            return info
        } catch {
            await close()
            throw error
        }
    }

    public func close() async {
        guard !isClosed else { return }
        if isConnected && sessionID != 0 {
            // Best-effort graceful LOGOFF with short deadline
            var w = BinaryWriter(capacity: 4)
            w.writeUInt16LE(4)
            w.writeUInt16LE(0)
            let spec = SMBPendingRequestSpec(command: .logoff, body: w.data, expectedMaxResponsePayload: 64)
            _ = try? await withTimeout(.seconds(2)) {
                try await self.sendSingle(spec)
            }
        }
        markDisconnected(error: SMBError.transportClosed)
        readerTask?.cancel()
        readerTask = nil
        await transport.close()
    }

    private func markDisconnected(error: Error) {
        isClosed = true
        isConnected = false
        sessionInfo = nil
        let waiters = creditWaiters
        creditWaiters.removeAll()
        for w in waiters {
            w.continuation.resume(throwing: error)
        }
        let pending = inFlight
        inFlight.removeAll()
        for (_, entry) in pending {
            entry.continuation?.resume(throwing: error)
        }
    }

    // MARK: - Tree Connect & Disconnect

    public struct ConnectedTree: Sendable {
        public let treeID: UInt32
        public let shareType: UInt8
        public let shareFlags: UInt32
        public let capabilities: UInt32
        public let maximalAccess: UInt32
        public let isEncrypted: Bool
    }

    public func treeConnect(shareName: String) async throws -> ConnectedTree {
        let cleanShare = shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let cleanHost = Self.formatUNCHost(configuration.host)
        let uncPath = "\\\\\(cleanHost)\\\(cleanShare)"
        let pathUTF16 = uncPath.data(using: .utf16LittleEndian) ?? Data()

        var body = BinaryWriter(capacity: 8 + pathUTF16.count)
        body.writeUInt16LE(9) // StructureSize
        body.writeUInt16LE(0) // Flags / Reserved
        body.writeUInt16LE(UInt16(64 + 8)) // PathOffset from SMB2 header start
        body.writeUInt16LE(UInt16(pathUTF16.count))
        body.writeBytes(pathUTF16)

        // Per [MS-SMB2] 3.3.5.7: SMB 3.1.1 servers MUST disconnect if unencrypted TREE_CONNECT is unsigned!
        let mustSignTreeConnect = !isGuestSession && signingKey != nil
        let resp = try await sendSingle(
            SMBPendingRequestSpec(
                command: .treeConnect,
                body: body.data,
                expectedMaxResponsePayload: 256,
                forceSigning: mustSignTreeConnect
            )
        )
        guard resp.header.status.isSuccess else {
            throw SMBError.serverStatus(resp.header.status, command: .treeConnect)
        }
        var r = BinaryReader(resp.body)
        let structSize = try r.readUInt16LE()
        guard structSize == 16 else {
            throw SMBError.malformedPacket("Expected TREE_CONNECT response size 16, got \(structSize)")
        }
        let shareType = try r.readUInt8()
        _ = try r.readUInt8()
        let shareFlags = try r.readUInt32LE()
        let capabilities = try r.readUInt32LE()
        let maxAccess = try r.readUInt32LE()

        // SMB2_SHAREFLAG_ENCRYPT_DATA = 0x00008000
        let treeNeedsEncrypt = (shareFlags & 0x0000_8000) != 0
        if treeNeedsEncrypt {
            guard cipher != nil, encryptionKey != nil, decryptionKey != nil else {
                throw SMBError.encryptionFailed("Share '\(cleanShare)' requires SMB3 encryption, but no cipher was negotiated")
            }
            encryptedTrees.insert(resp.header.treeID)
        }
        return ConnectedTree(
            treeID: resp.header.treeID,
            shareType: shareType,
            shareFlags: shareFlags,
            capabilities: capabilities,
            maximalAccess: maxAccess,
            isEncrypted: sessionEncrypted || treeNeedsEncrypt
        )
    }

    public func treeDisconnect(treeID: UInt32) async throws {
        var body = BinaryWriter(capacity: 4)
        body.writeUInt16LE(4)
        body.writeUInt16LE(0)
        let resp = try await sendSingle(
            SMBPendingRequestSpec(command: .treeDisconnect, treeID: treeID, body: body.data, expectedMaxResponsePayload: 64)
        )
        encryptedTrees.remove(treeID)
        guard resp.header.status.isSuccess else {
            throw SMBError.serverStatus(resp.header.status, command: .treeDisconnect)
        }
    }

    public func echo() async throws {
        var body = BinaryWriter(capacity: 4)
        body.writeUInt16LE(4)
        body.writeUInt16LE(0)
        let resp = try await sendSingle(
            SMBPendingRequestSpec(command: .echo, body: body.data, expectedMaxResponsePayload: 64)
        )
        guard resp.header.status.isSuccess else {
            throw SMBError.serverStatus(resp.header.status, command: .echo)
        }
    }

    // MARK: - Multiplexed Single & Compound Request Dispatch

    public func sendSingle(_ spec: SMBPendingRequestSpec, allowEncrypt: Bool = true) async throws -> SMBResponsePDU {
        let responses = try await sendCompound([spec], allowEncrypt: allowEncrypt)
        guard let first = responses.first else {
            throw SMBError.protocolViolation("Missing response for \(spec.command)")
        }
        return first
    }

    public func sendCompound(
        _ specs: [SMBPendingRequestSpec],
        allowEncrypt: Bool = true,
        recordPreauthTranscript: Bool = false
    ) async throws -> [SMBResponsePDU] {
        guard !specs.isEmpty else { return [] }
        guard isConnected, !isClosed else { throw SMBError.transportClosed }
        try Task.checkCancellation()

        // Calculate credit charge for each sub-request
        let charges: [Int] = specs.map { spec in
            guard multiCreditEnabled else { return 1 }
            let maxBytes = max(spec.body.count, spec.expectedMaxResponsePayload)
            return max(1, (maxBytes + 65_535) / 65_536)
        }
        let totalCharge = charges.reduce(0, +)

        try await acquireCredits(totalCharge)

        let needsEncrypt = allowEncrypt
            && (sessionEncrypted || configuration.requireEncryption || specs.contains { encryptedTrees.contains($0.treeID) })
        if needsEncrypt {
            guard !isGuestSession, encryptionKey != nil, decryptionKey != nil, cipher != nil else {
                throw SMBError.encryptionFailed("SMB encryption is required but session cipher/keys are unavailable")
            }
        }
        let shouldEncrypt = needsEncrypt

        if allowEncrypt && !shouldEncrypt && (signingRequired || configuration.requireSigning) {
            guard !isGuestSession, signingKey != nil else {
                throw SMBError.signatureVerificationFailed
            }
        }

        var compoundWriter = BinaryWriter(capacity: specs.reduce(0) { $0 + 64 + $1.body.count + 8 })
        var assignedMsgIDs: [UInt64] = []
        assignedMsgIDs.reserveCapacity(specs.count)

        let deficit = max(0, Int(configuration.targetCreditWindow) - availableCredits)

        for (index, spec) in specs.enumerated() {
            let isLast = (index == specs.count - 1)
            let charge = charges[index]
            let msgID = nextMessageID
            nextMessageID &+= UInt64(charge)
            assignedMsgIDs.append(msgID)

            let creditReq: UInt16 = index == 0
                ? UInt16(clamping: charge + min(64, deficit))
                : UInt16(clamping: charge)

            let shouldSignThis = !shouldEncrypt
                && !isGuestSession
                && signingKey != nil
                && (signingRequired || configuration.requireSigning || spec.forceSigning)

            var flags = spec.flags
            if shouldSignThis {
                flags.insert(.signed)
            }

            var subPDU = BinaryWriter(capacity: 64 + spec.body.count + 8)
            let header = SMB2Header(
                creditCharge: multiCreditEnabled ? UInt16(charge) : 0,
                status: .success,
                command: spec.command,
                creditRequestResponse: creditReq,
                flags: flags,
                nextCommand: 0,
                messageID: msgID,
                treeID: spec.treeID,
                sessionID: sessionID
            )
            header.encode(into: &subPDU)
            subPDU.writeBytes(spec.body)
            if !isLast {
                subPDU.align(to: 8)
                subPDU.patchUInt32LE(at: 20, value: UInt32(subPDU.count)) // NextCommand offset
            }

            var rawSubPDU = subPDU.data
            if recordPreauthTranscript {
                updatePreauthHash(with: rawSubPDU)
            }
            if shouldSignThis, let key = signingKey {
                let sig = try SMBCrypto.signPDU(rawSubPDU, algorithm: signingAlgorithm, signingKey: key)
                rawSubPDU.replaceSubrange(48..<64, with: sig)
            }
            compoundWriter.writeBytes(rawSubPDU)
        }

        let wireFrame: Data
        if shouldEncrypt, let cipher, let encKey = encryptionKey {
            wireFrame = try SMBCrypto.encryptTransform(
                plaintext: compoundWriter.data,
                sessionID: sessionID,
                cipher: cipher,
                key: encKey
            )
        } else {
            wireFrame = compoundWriter.data
        }

        // Pre-register every MessageId slot synchronously BEFORE transmitting over the wire so fast replies can never race.
        let verifySig = !shouldEncrypt && !isGuestSession && signingKey != nil && (signingRequired || configuration.requireSigning)
        for (idx, msgID) in assignedMsgIDs.enumerated() {
            let spec = specs[idx]
            inFlight[msgID] = InFlightEntry(
                command: spec.command,
                treeID: spec.treeID,
                asyncID: nil,
                verifySignature: verifySig,
                requireEncryption: shouldEncrypt || (allowEncrypt && encryptedTrees.contains(spec.treeID)),
                completedResult: nil,
                continuation: nil
            )
        }

        do {
            try await transport.sendFrame(wireFrame)
        } catch {
            failInFlight(messageIDs: assignedMsgIDs, error: error)
            throw error
        }

        let idsToWait = assignedMsgIDs
        return try await withTaskCancellationHandler {
            var responses: [SMBResponsePDU] = []
            responses.reserveCapacity(idsToWait.count)
            for msgID in idsToWait {
                let pdu = try await self.waitForResponse(messageID: msgID)
                responses.append(pdu)
            }
            return responses
        } onCancel: {
            Task {
                await self.cancelRequests(messageIDs: idsToWait)
            }
        }
    }

    private func waitForResponse(messageID: UInt64) async throws -> SMBResponsePDU {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SMBResponsePDU, Error>) in
            guard var entry = inFlight[messageID] else {
                cont.resume(throwing: SMBError.transportClosed)
                return
            }
            if let done = entry.completedResult {
                inFlight.removeValue(forKey: messageID)
                cont.resume(with: done)
                return
            }
            guard !isClosed else {
                inFlight.removeValue(forKey: messageID)
                cont.resume(throwing: SMBError.transportClosed)
                return
            }
            entry.continuation = cont
            inFlight[messageID] = entry
        }
    }

    private func resolveSlot(messageID: UInt64, with result: Result<SMBResponsePDU, Error>) {
        guard var entry = inFlight[messageID] else { return }
        if let cont = entry.continuation {
            inFlight.removeValue(forKey: messageID)
            cont.resume(with: result)
        } else {
            entry.completedResult = result
            inFlight[messageID] = entry
        }
    }

    private func failInFlight(messageIDs: [UInt64], error: Error) {
        for id in messageIDs {
            resolveSlot(messageID: id, with: .failure(error))
            if inFlight[id]?.continuation == nil {
                inFlight.removeValue(forKey: id)
            }
        }
    }

    /// Sends `SMB2_CANCEL` for cancelled Swift Tasks ([MS-SMB2] 2.2.30).
    /// Note: `SMB2_CANCEL` consumes 0 credits and receives no dedicated response of its own;
    /// the server responds to the original request with `STATUS_CANCELLED` (or completes it).
    private func cancelRequests(messageIDs: [UInt64]) async {
        guard isConnected, !isClosed else { return }
        for id in messageIDs {
            guard let entry = inFlight[id] else { continue }
            var flags: SMBHeaderFlags = []
            var asyncID: UInt64 = 0
            if let aid = entry.asyncID {
                flags.insert(.asyncCommand)
                asyncID = aid
            }
            let needsEncrypt = sessionEncrypted || configuration.requireEncryption || encryptedTrees.contains(entry.treeID)
            if needsEncrypt {
                guard !isGuestSession, encryptionKey != nil, cipher != nil else { continue }
            }
            let shouldEncrypt = needsEncrypt
            let shouldSign = !shouldEncrypt && !isGuestSession && signingKey != nil

            if shouldSign { flags.insert(.signed) }

            var pdu = BinaryWriter(capacity: 68)
            let hdr = SMB2Header(
                creditCharge: 0,
                status: .success,
                command: .cancel,
                creditRequestResponse: 0,
                flags: flags,
                nextCommand: 0,
                messageID: id,
                treeID: entry.treeID,
                asyncID: asyncID,
                sessionID: sessionID
            )
            hdr.encode(into: &pdu)
            pdu.writeUInt16LE(4) // StructureSize = 4
            pdu.writeUInt16LE(0) // Reserved

            var raw = pdu.data
            if shouldSign, let key = signingKey,
               let sig = try? SMBCrypto.signPDU(raw, algorithm: signingAlgorithm, signingKey: key) {
                raw.replaceSubrange(48..<64, with: sig)
            }
            if shouldEncrypt, let cipher, let encKey = encryptionKey,
               let enc = try? SMBCrypto.encryptTransform(plaintext: raw, sessionID: sessionID, cipher: cipher, key: encKey) {
                try? await transport.sendFrame(enc)
            } else {
                try? await transport.sendFrame(raw)
            }
        }
    }

    // MARK: - Credit Window Management

    private func acquireCredits(_ needed: Int) async throws {
        if availableCredits >= needed && creditWaiters.isEmpty {
            availableCredits -= needed
            return
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            guard !isClosed else {
                cont.resume(throwing: SMBError.transportClosed)
                return
            }
            creditWaiters.append((needed, cont))
            drainCreditWaiters()
        }
    }

    private func grantCredits(_ count: Int) {
        guard count > 0 else { return }
        availableCredits += count
        drainCreditWaiters()
    }

    private func drainCreditWaiters() {
        while let first = creditWaiters.first, availableCredits >= first.needed {
            availableCredits -= first.needed
            creditWaiters.removeFirst()
            first.continuation.resume()
        }
    }

    // MARK: - Background Receive Loop

    private func startReceiveLoop() {
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let frame = try await self.transport.receiveFrame()
                    await self.handleIncomingFrame(frame)
                } catch {
                    await self.markDisconnected(error: error)
                    return
                }
            }
        }
    }

    private func handleIncomingFrame(_ frame: Data) {
        guard frame.count >= 4 else { return }
        let magic = Array(frame.prefix(4))

        var decryptedPayload = frame
        var wasEncrypted = false

        if magic == SMB2TransformHeader.protocolMagic {
            guard let cipher, let decKey = decryptionKey else {
                markDisconnected(error: SMBError.encryptionFailed("Received encrypted frame before decryption key ready"))
                return
            }
            do {
                let (_, pt) = try SMBCrypto.decryptTransform(frame: frame, cipher: cipher, key: decKey)
                decryptedPayload = pt
                wasEncrypted = true
            } catch {
                markDisconnected(error: error)
                return
            }
        }

        if sessionEncrypted && !wasEncrypted {
            markDisconnected(error: SMBError.protocolViolation("Received unencrypted SMB frame on an encrypted session"))
            return
        }

        let slices: [(header: SMB2Header, rawPDU: Data)]
        do {
            slices = try SMB2Header.splitCompoundChain(decryptedPayload)
        } catch {
            markDisconnected(error: error)
            return
        }

        for (header, rawPDU) in slices {
            grantCredits(Int(header.creditRequestResponse))

            if header.messageID == 0xFFFF_FFFF_FFFF_FFFF {
                // Unsolicited server notification (e.g. oplock/lease break)
                continue
            }

            if let entry = inFlight[header.messageID],
               !wasEncrypted && (entry.requireEncryption || encryptedTrees.contains(entry.treeID)) {
                let err = SMBError.protocolViolation("Received unencrypted SMB frame for encrypted share (treeID=\(entry.treeID))")
                resolveSlot(messageID: header.messageID, with: .failure(err))
                markDisconnected(error: err)
                return
            }

            // Interim async response (`STATUS_PENDING` with `SMB2_FLAGS_ASYNC_COMMAND`)
            if header.status == .pending && header.flags.contains(.asyncCommand) {
                if var entry = inFlight[header.messageID] {
                    entry.asyncID = header.asyncID
                    inFlight[header.messageID] = entry
                }
                continue
            }

            guard let entry = inFlight[header.messageID] else {
                continue
            }

            if !wasEncrypted {
                if entry.verifySignature {
                    guard header.flags.contains(.signed), let key = signingKey else {
                        resolveSlot(messageID: header.messageID, with: .failure(SMBError.signatureVerificationFailed))
                        continue
                    }
                    let valid = (try? SMBCrypto.verifyPDUSignature(rawPDU, algorithm: signingAlgorithm, signingKey: key)) ?? false
                    if !valid {
                        resolveSlot(messageID: header.messageID, with: .failure(SMBError.signatureVerificationFailed))
                        continue
                    }
                } else if header.flags.contains(.signed), let key = signingKey {
                    let valid = (try? SMBCrypto.verifyPDUSignature(rawPDU, algorithm: signingAlgorithm, signingKey: key)) ?? false
                    if !valid {
                        resolveSlot(messageID: header.messageID, with: .failure(SMBError.signatureVerificationFailed))
                        continue
                    }
                }
            }

            resolveSlot(messageID: header.messageID, with: .success(SMBResponsePDU(header: header, rawPDU: rawPDU)))
        }
    }
}
