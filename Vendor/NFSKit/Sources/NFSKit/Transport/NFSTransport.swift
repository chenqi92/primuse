import Darwin
import Foundation
import Network

/// Pluggable transport abstraction for RFC 5531 Section 11 ONC RPC over TCP Record Marking.
public protocol NFSTransport: Sendable {
    func connect() async throws
    func sendRecord(_ rpcPayload: Data) async throws
    func receiveRecord() async throws -> Data
    func close() async
}

/// Factory creating a fresh `NFSTransport` for `(host, port)`.
public typealias NFSTransportFactory = @Sendable (String, UInt16) -> any NFSTransport

/// Production `Network.framework` TCP transport implementing RFC 5531 Record Marking framing.
public final class NWConnectionNFSTransport: NFSTransport, @unchecked Sendable {
    public static let maxRecordBytes = 32 * 1024 * 1024

    private let host: String
    private let port: UInt16
    private let connectTimeout: TimeInterval
    private let queue: DispatchQueue
    private let stateLock = NSLock()
    private var connection: NWConnection?
    private var isClosed = false

    public init(host: String, port: UInt16, connectTimeout: TimeInterval = 15) {
        self.host = host
        self.port = port
        self.connectTimeout = connectTimeout
        self.queue = DispatchQueue(label: "nfskit.nw.\(UUID().uuidString)")
    }

    public func connect() async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NFSError.invalidConfiguration("Invalid TCP port \(port)")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let params = NWParameters(tls: nil, tcp: tcp)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

        stateLock.withLock {
            self.connection = conn
        }

        let box = ConnectContinuationBox()
        let timeoutSeconds = max(1.0, connectTimeout)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                box.install(cont)
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        box.resumeOnce(.success(()))
                    case .failed(let err):
                        box.resumeOnce(.failure(Self.mapNWError(err)))
                    case .cancelled:
                        box.resumeOnce(.failure(NFSError.transportClosed))
                    case .waiting(let err):
                        // Note waiting reason; deadline timer fails fast if unreachable
                        _ = err
                    default:
                        break
                    }
                }
                conn.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                    if box.resumeOnce(.failure(NFSError.timeout("TCP connect \(self.host):\(self.port)"))) {
                        conn.cancel()
                    }
                }
            }
        } onCancel: {
            if box.resumeOnce(.failure(CancellationError())) {
                conn.cancel()
            }
        }
    }

    public func sendRecord(_ rpcPayload: Data) async throws {
        let conn = try requireConnection()
        let framed = ONCRPCMessage.frameRecord(rpcPayload)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: framed, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: Self.mapNWError(error))
                } else {
                    cont.resume(returning: ())
                }
            })
        }
    }

    public func receiveRecord() async throws -> Data {
        let conn = try requireConnection()
        var assembled = Data()
        while true {
            let header = try await readExact(byteCount: 4, from: conn)
            let rawHeader = (UInt32(header[header.startIndex]) << 24)
                | (UInt32(header[header.startIndex + 1]) << 16)
                | (UInt32(header[header.startIndex + 2]) << 8)
                | UInt32(header[header.startIndex + 3])
            let isLast = (rawHeader & 0x8000_0000) != 0
            let fragmentLength = Int(rawHeader & 0x7FFF_FFFF)

            guard fragmentLength >= 0, assembled.count + fragmentLength <= Self.maxRecordBytes else {
                throw NFSError.malformedPacket("RPC record exceeds \(Self.maxRecordBytes) bytes")
            }
            if fragmentLength > 0 {
                let fragment = try await readExact(byteCount: fragmentLength, from: conn)
                assembled.append(fragment)
            }
            if isLast {
                return assembled
            }
        }
    }

    public func close() async {
        let conn: NWConnection? = stateLock.withLock {
            isClosed = true
            let current = connection
            connection = nil
            return current
        }
        conn?.stateUpdateHandler = nil
        conn?.cancel()
    }

    private func requireConnection() throws -> NWConnection {
        try stateLock.withLock {
            if isClosed { throw NFSError.transportClosed }
            guard let connection else { throw NFSError.notConnected }
            return connection
        }
    }

    private func readExact(byteCount: Int, from conn: NWConnection) async throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(byteCount)
        while buffer.count < byteCount {
            let needed = byteCount - buffer.count
            let chunk = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                conn.receive(minimumIncompleteLength: 1, maximumLength: needed) { content, _, isComplete, error in
                    if let error {
                        cont.resume(throwing: Self.mapNWError(error))
                    } else if let content, !content.isEmpty {
                        cont.resume(returning: content)
                    } else if isComplete {
                        cont.resume(throwing: NFSError.transportClosed)
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    private static func mapNWError(_ error: NWError) -> NFSError {
        switch error {
        case .posix(let code):
            return .transportError(error.localizedDescription, posixCode: code.rawValue)
        case .dns(let dnsCode):
            return .transportError("DNS error \(dnsCode)", posixCode: EHOSTUNREACH)
        case .tls(let osStatus):
            return .transportError("TLS error \(osStatus)", posixCode: EIO)
        default:
            return .transportError(error.localizedDescription, posixCode: EIO)
        }
    }
}

private final class ConnectContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var earlyResult: Result<Void, Error>?

    func install(_ cont: CheckedContinuation<Void, Error>) {
        let immediate: Result<Void, Error>? = lock.withLock {
            if let earlyResult {
                self.earlyResult = nil
                return earlyResult
            }
            self.continuation = cont
            return nil
        }
        if let immediate {
            cont.resume(with: immediate)
        }
    }

    @discardableResult
    func resumeOnce(_ result: Result<Void, Error>) -> Bool {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            if let existing = continuation {
                continuation = nil
                return existing
            }
            if earlyResult == nil {
                earlyResult = result
            }
            return nil
        }
        guard let cont else { return false }
        cont.resume(with: result)
        return true
    }
}

/// Concurrent async XID multiplexer over a single `NFSTransport`.
/// Multiple tasks issue parallel RPC calls simultaneously over one TCP connection,
/// with immediate task cancellation and per-request timeout support.
public actor NFSRPCConnection {
    private let transport: any NFSTransport
    private var nextXID: UInt32
    private var pending: [UInt32: CheckedContinuation<ONCRPCMessage.DecodedReply, Error>] = [:]
    private var receiveTask: Task<Void, Never>?
    private var isConnected = false
    private var terminalError: Error?
    private var gssSession: RPCSECGSSSession?
    private var sendBusy = false
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []

    public init(transport: any NFSTransport) {
        self.transport = transport
        self.nextXID = UInt32.random(in: 1...0x7FFF_FFFF)
    }

    public func installGSSSession(_ session: RPCSECGSSSession?) {
        self.gssSession = session
    }

    public var activeGSSSession: RPCSECGSSSession? {
        gssSession
    }

    public func allocateNextXID() -> UInt32 {
        allocateXID()
    }

    public func connect() async throws {
        if isConnected { return }
        try await transport.connect()
        isConnected = true
        terminalError = nil
        let transportRef = transport
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let record = try await transportRef.receiveRecord()
                    guard let self else { return }
                    await self.handleInboundRecord(record)
                } catch {
                    guard let self else { return }
                    await self.failAllPending(with: error)
                    return
                }
            }
        }
    }

    public func call(
        program: UInt32,
        version: UInt32,
        procedure: UInt32,
        auth: RPCUnixAuth?,
        arguments: Data,
        timeout: TimeInterval = 20
    ) async throws -> Data {
        try Task.checkCancellation()
        if let terminalError {
            throw terminalError
        }
        if !isConnected {
            try await connect()
        }

        if let gss = gssSession {
            await gss.acquireWindowSlot()
            do {
                await acquireSendLock()
                let xid = allocateXID()
                let built: (seqNum: UInt32, encodedCall: Data)
                do {
                    built = try await gss.buildProtectedCall(
                        xid: xid,
                        program: program,
                        version: version,
                        procedure: procedure,
                        arguments: arguments
                    )
                } catch {
                    releaseSendLock()
                    await gss.releaseWindowSlot()
                    throw error
                }
                let reply = try await sendPrebuiltCallHoldingLock(
                    xid: xid,
                    encodedCall: built.encodedCall,
                    timeout: timeout,
                    operationLabel: "RPCSEC_GSS prog=\(program) v\(version) proc=\(procedure)"
                )
                let unwrapped = try await gss.verifyAndUnwrapReply(seqNum: built.seqNum, decodedReply: reply)
                await gss.releaseWindowSlot()
                return unwrapped
            } catch {
                await gss.releaseWindowSlot()
                throw error
            }
        }

        await acquireSendLock()
        let xid = allocateXID()
        let encoded = ONCRPCMessage.encodeCall(
            xid: xid,
            program: program,
            version: version,
            procedure: procedure,
            auth: auth,
            arguments: arguments
        )
        let reply = try await sendPrebuiltCallHoldingLock(
            xid: xid,
            encodedCall: encoded,
            timeout: timeout,
            operationLabel: "RPC prog=\(program) v\(version) proc=\(procedure)"
        )
        return reply.payload
    }

    public func callRawAuth(
        program: UInt32,
        version: UInt32,
        procedure: UInt32,
        credFlavor: UInt32,
        credBody: Data,
        verfFlavor: UInt32,
        verfBody: Data,
        arguments: Data,
        timeout: TimeInterval = 20
    ) async throws -> ONCRPCMessage.DecodedReply {
        try Task.checkCancellation()
        if let terminalError { throw terminalError }
        if !isConnected { try await connect() }

        await acquireSendLock()
        let xid = allocateXID()
        let encoded = ONCRPCMessage.encodeRawCall(
            xid: xid,
            program: program,
            version: version,
            procedure: procedure,
            credFlavor: credFlavor,
            credBody: credBody,
            verfFlavor: verfFlavor,
            verfBody: verfBody,
            arguments: arguments
        )
        return try await sendPrebuiltCallHoldingLock(
            xid: xid,
            encodedCall: encoded,
            timeout: timeout,
            operationLabel: "RPC raw prog=\(program) v\(version) proc=\(procedure)"
        )
    }

    public func sendPrebuiltCall(
        xid: UInt32,
        encodedCall: Data,
        timeout: TimeInterval
    ) async throws -> ONCRPCMessage.DecodedReply {
        if let terminalError { throw terminalError }
        if !isConnected { try await connect() }
        await acquireSendLock()
        return try await sendPrebuiltCallHoldingLock(
            xid: xid,
            encodedCall: encodedCall,
            timeout: timeout,
            operationLabel: "RPC prebuilt xid=\(xid)"
        )
    }

    /// Must be entered with `acquireSendLock()` already held; releases `sendLock` as soon as the TCP write completes
    /// so multiple pipelined replies remain multiplexed concurrently over `pending[xid]`.
    private func sendPrebuiltCallHoldingLock(
        xid: UInt32,
        encodedCall: Data,
        timeout: TimeInterval,
        operationLabel: String
    ) async throws -> ONCRPCMessage.DecodedReply {
        if let terminalError {
            releaseSendLock()
            throw terminalError
        }

        let timeoutTask = Task { [weak self] in
            let nanos = UInt64(max(0.5, timeout) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            await self.failRequest(
                xid: xid,
                error: NFSError.timeout(operationLabel)
            )
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ONCRPCMessage.DecodedReply, Error>) in
                if let terminalError {
                    releaseSendLock()
                    cont.resume(throwing: terminalError)
                    return
                }
                pending[xid] = cont
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.sendEncoded(encodedCall)
                        await self.releaseSendLock()
                    } catch {
                        await self.releaseSendLock()
                        await self.failRequest(xid: xid, error: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failRequest(xid: xid, error: CancellationError())
            }
        }
    }

    private func acquireSendLock() async {
        if !sendBusy {
            sendBusy = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sendWaiters.append(cont)
        }
    }

    private func releaseSendLock() {
        if !sendWaiters.isEmpty {
            let next = sendWaiters.removeFirst()
            next.resume()
        } else {
            sendBusy = false
        }
    }

    public func close() async {
        receiveTask?.cancel()
        receiveTask = nil
        isConnected = false
        gssSession = nil
        let err = terminalError ?? NFSError.transportClosed
        terminalError = err
        let waiters = Array(pending.values)
        pending.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: err)
        }
        await transport.close()
    }

    private func sendEncoded(_ data: Data) async throws {
        try await transport.sendRecord(data)
    }

    private func allocateXID() -> UInt32 {
        nextXID &+= 1
        if nextXID == 0 { nextXID = 1 }
        return nextXID
    }

    private func handleInboundRecord(_ record: Data) {
        guard record.count >= 8 else { return }
        let s = record.startIndex
        let xid = (UInt32(record[s]) << 24)
            | (UInt32(record[s + 1]) << 16)
            | (UInt32(record[s + 2]) << 8)
            | UInt32(record[s + 3])
        guard let waiter = pending.removeValue(forKey: xid) else {
            return
        }
        do {
            let decoded = try ONCRPCMessage.decodeReply(record)
            waiter.resume(returning: decoded)
        } catch {
            waiter.resume(throwing: error)
        }
    }

    private func failRequest(xid: UInt32, error: Error) {
        if let waiter = pending.removeValue(forKey: xid) {
            waiter.resume(throwing: error)
        }
    }

    private func failAllPending(with error: Error) {
        isConnected = false
        terminalError = error
        let waiters = Array(pending.values)
        pending.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }
}
