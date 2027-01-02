import Foundation

/// High-level, thread-safe pure-Swift SMB 2.0.2–3.1.1 client shared across Primuse, Viozi, and LineBy.
/// Multiplexes concurrent operations over a single `SMBConnection` per server with automatic reconnect recovery,
/// Kerberos (`GSS.framework`) / NTLMv2 / Guest negotiation, and Unicode `NFC ↔ NFD` path fallback.
public actor SMBClient {
    public let configuration: SMBClientConfiguration
    internal let transportFactory: (@Sendable () -> any SMBTransport)?
    internal var connection: SMBConnection?
    internal var connectedShares: [String: SMBConnection.ConnectedTree] = [:]
    internal var serverSupportsCompound = true
    private var sessionFlight: SMBSharedFlight<SMBConnection>?
    private var treeFlights: [String: SMBSharedFlight<SMBConnection.ConnectedTree>] = [:]

    public init(
        configuration: SMBClientConfiguration,
        transportFactory: (@Sendable () -> any SMBTransport)? = nil
    ) {
        self.configuration = configuration
        self.transportFactory = transportFactory
    }

    /// Formats an `smb://` URL's host and port into a canonical authority string (bracketing IPv6 literals).
    public nonisolated static func serverAddress(for url: URL) -> String? {
        guard let rawHost = url.host, !rawHost.isEmpty else { return nil }
        let host: String
        if rawHost.contains(":"), !(rawHost.hasPrefix("[") && rawHost.hasSuffix("]")) {
            host = "[\(rawHost)]"
        } else {
            host = rawHost
        }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    /// Returns the alternate Unicode normalization form (`NFD` if `path` is `NFC`, or `NFC` if `path` is `NFD`),
    /// comparing raw UTF-16 code units (since Swift `String.==` treats NFC and NFD as canonically equal).
    public nonisolated static func alternateUnicodeNormalization(of path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let nfd = path.decomposedStringWithCanonicalMapping
        if !nfd.utf16.elementsEqual(path.utf16) {
            return nfd
        }
        let nfc = path.precomposedStringWithCanonicalMapping
        if !nfc.utf16.elementsEqual(path.utf16) {
            return nfc
        }
        return nil
    }

    public nonisolated static func alternateFileName(in path: String) -> String? {
        let whole = path as NSString
        return alternateUnicodeNormalization(of: whole.lastPathComponent).map { (whole.deletingLastPathComponent as NSString).appendingPathComponent($0) }
    }

    internal nonisolated static func isNotFoundError(_ error: Error) -> Bool {
        guard case let SMBError.serverStatus(status, _) = error else { return false }
        return status == .objectNameNotFound || status == .objectPathNotFound || status == .noSuchFile
    }

    /// Establishes (or returns existing) authenticated SMB2/3 session.
    @discardableResult
    public func connect() async throws -> SMBNegotiatedSessionInfo {
        let conn = try await ensureConnection()
        guard let info = await conn.sessionInfo, connection === conn else {
            throw SMBError.transportClosed
        }
        return info
    }

    /// Gracefully disconnects all shares and logs off the SMB session.
    /// A sign-in still in progress is abandoned and its callers get `transportClosed`.
    public func disconnect() async {
        sessionFlight?.cancel()
        sessionFlight = nil
        guard let conn = connection else { return }
        await discard(conn)
    }

    /// Tears down `conn` only while it is current, so a late failure cannot close its replacement.
    private func discard(_ conn: SMBConnection) async {
        guard connection === conn else { return }
        let trees = forgetSession()
        for tree in trees {
            try? await conn.treeDisconnect(treeID: tree.treeID)
        }
        await conn.close()
    }

    /// Drops the current session and everything opened on it without suspending.
    @discardableResult
    private func forgetSession() -> [SMBConnection.ConnectedTree] {
        let trees = Array(connectedShares.values)
        let pending = Array(treeFlights.values)
        connection = nil
        connectedShares.removeAll()
        treeFlights.removeAll()
        for flight in pending {
            flight.cancel()
        }
        return trees
    }

    /// Sends `SMB2_ECHO` keepalive probe.
    public func echo() async throws {
        let conn = try await ensureConnection()
        try await conn.echo()
    }

    /// Enumerates shares exported by the SMB server via `IPC$\srvsvc` `NetrShareEnum` (Level 1).
    public func listShares(includeHidden: Bool = false) async throws -> [SMBShareInfo] {
        let conn = try await ensureConnection()
        let all = try await SMBSRVSVCShareEnumerator.listShares(on: conn, serverHost: configuration.host)
        if includeHidden {
            return all
        }
        return all.filter { $0.kind == .disk && !$0.isSpecialOrHidden }
    }

    /// Connects to a specific share (idempotent if already connected).
    @discardableResult
    public func connectShare(_ shareName: String) async throws -> UInt32 {
        let conn = try await ensureConnection()
        return try await openTree(shareName, on: conn).treeID
    }

    public func disconnectShare(_ shareName: String) async throws {
        let key = shareName.lowercased()
        treeFlights.removeValue(forKey: key)?.cancel()
        guard let tree = connectedShares.removeValue(forKey: key), let conn = connection else { return }
        try await conn.treeDisconnect(treeID: tree.treeID)
    }

    /// Returns the share's tree on `conn`, joining an open already in progress.
    private func openTree(
        _ shareName: String,
        on conn: SMBConnection
    ) async throws -> SMBConnection.ConnectedTree {
        try Task.checkCancellation()
        guard connection === conn else { throw SMBError.transportClosed }
        let key = shareName.lowercased()
        if let tree = connectedShares[key] {
            return tree
        }
        if let flight = treeFlights[key], flight.join() {
            return try await flight.value()
        }
        let flight = SMBSharedFlight<SMBConnection.ConnectedTree> { current in
            try await self.connectTree(shareName, key: key, on: conn, for: current)
        }
        treeFlights[key] = flight
        return try await flight.value()
    }

    private func connectTree(
        _ shareName: String,
        key: String,
        on conn: SMBConnection,
        for flight: SMBSharedFlight<SMBConnection.ConnectedTree>
    ) async throws -> SMBConnection.ConnectedTree {
        defer { if treeFlights[key] === flight { treeFlights[key] = nil } }
        let tree = try await conn.treeConnect(shareName: shareName)
        guard treeFlights[key] === flight, connection === conn, !Task.isCancelled else {
            // This task is already cancelled, so release the unused tree from a fresh one.
            Task { try? await conn.treeDisconnect(treeID: tree.treeID) }
            throw SMBError.transportClosed
        }
        connectedShares[key] = tree
        return tree
    }

    // MARK: - Stat / Metadata (`attributesOfItem` via 1-RTT Related Compound `CREATE + CLOSE`)

    public func attributesOfItem(share: String, path: String, checkAAPL: Bool = false) async throws -> SMBFileAttributes {
        try await withUnicodePathFallback(path: path) { candidatePath in
            try await self.attributesOfExactPath(share: share, path: candidatePath, checkAAPL: checkAAPL)
        }
    }

    internal func attributesOfExactPath(share: String, path: String, checkAAPL: Bool) async throws -> SMBFileAttributes {
        try await withShareRetry(share: share) { conn, treeID, _ in
            if self.serverSupportsCompound && !checkAAPL {
                let createBody = SMBTreeOperations.buildCreateBody(
                    path: path,
                    desiredAccess: SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
                    fileAttributes: 0,
                    disposition: SMBTreeOperations.open
                )
                let closeBody = SMBTreeOperations.buildCloseBody(fileID: .compoundRelated)
                let responses = try await conn.sendCompound([
                    SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256),
                    SMBPendingRequestSpec(command: .close, treeID: treeID, flags: [.relatedOperations], body: closeBody, expectedMaxResponsePayload: 128),
                ])
                if responses.count == 2 {
                    let cResp = responses[0]
                    if cResp.header.status == .notSupported || cResp.header.status == .invalidParameter {
                        self.disableCompoundFallback()
                    } else {
                        guard cResp.header.status.isSuccess else {
                            throw SMBError.serverStatus(cResp.header.status, command: .create)
                        }
                        return try SMBTreeOperations.parseCreateResponse(cResp.rawPDU).attributes
                    }
                }
            }

            let createBody = SMBTreeOperations.buildCreateBody(
                path: path,
                desiredAccess: SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
                fileAttributes: 0,
                disposition: SMBTreeOperations.open,
                includeAppleAAPLContext: checkAAPL && self.configuration.enableAppleExtensions
            )
            let cResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 512)
            )
            guard cResp.header.status.isSuccess else {
                throw SMBError.serverStatus(cResp.header.status, command: .create)
            }
            let created = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU)
            let closeBody = SMBTreeOperations.buildCloseBody(fileID: created.fileID)
            _ = try? await conn.sendSingle(
                SMBPendingRequestSpec(command: .close, treeID: treeID, body: closeBody, expectedMaxResponsePayload: 128)
            )
            return created.attributes
        }
    }

    /// Probes whether the server supports Apple `AAPL` SMB2 extensions (macOS / Samba `vfs_fruit`).
    public func probeAppleExtensions(share: String) async throws -> Bool {
        try await withShareRetry(share: share) { conn, treeID, _ in
            let createBody = SMBTreeOperations.buildCreateBody(
                path: "",
                desiredAccess: SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
                fileAttributes: 0,
                disposition: SMBTreeOperations.open,
                createOptions: SMBTreeOperations.directoryFile,
                includeAppleAAPLContext: true
            )
            let cResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 512)
            )
            guard cResp.header.status.isSuccess else {
                throw SMBError.serverStatus(cResp.header.status, command: .create)
            }
            let parsed = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU)
            let closeBody = SMBTreeOperations.buildCloseBody(fileID: parsed.fileID)
            _ = try? await conn.sendSingle(
                SMBPendingRequestSpec(command: .close, treeID: treeID, body: closeBody, expectedMaxResponsePayload: 128)
            )
            return parsed.serverSupportsAAPL
        }
    }

    // MARK: - Directory Enumeration (`listDirectory` with multi-page `QUERY_DIRECTORY`)

    public func listDirectory(share: String, path: String = "", pattern: String = "*") async throws -> [SMBDirectoryEntry] {
        try await withUnicodePathFallback(path: path) { candidatePath in
            try await self.listDirectoryExactPath(share: share, path: candidatePath, pattern: pattern)
        }
    }

    internal func listDirectoryExactPath(share: String, path: String, pattern: String) async throws -> [SMBDirectoryEntry] {
        try await withShareRetry(share: share) { conn, treeID, info in
            let createBody = SMBTreeOperations.buildCreateBody(
                path: path,
                desiredAccess: SMBTreeOperations.fileListDirectory | SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
                fileAttributes: SMBTreeOperations.attrDirectory,
                disposition: SMBTreeOperations.open,
                createOptions: SMBTreeOperations.directoryFile
            )
            let cResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256)
            )
            guard cResp.header.status.isSuccess else {
                throw SMBError.serverStatus(cResp.header.status, command: .create)
            }
            let dirID = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU).fileID
            defer {
                let closeBody = SMBTreeOperations.buildCloseBody(fileID: dirID)
                Task {
                    _ = try? await conn.sendSingle(
                        SMBPendingRequestSpec(command: .close, treeID: treeID, body: closeBody, expectedMaxResponsePayload: 128)
                    )
                }
            }

            let pageBufSize = min(info.maxTransactSize, info.dialect == .v2_0_2 ? 65_536 : 262_144)
            var infoClass: SMBTreeOperations.DirectoryInfoClass = .fileIdBothDirectoryInformation
            var allEntries: [SMBDirectoryEntry] = []
            var firstPage = true

            while true {
                try Task.checkCancellation()
                let flags: UInt8 = firstPage ? 0x01 : 0x00
                let qBody = SMBTreeOperations.buildQueryDirectoryBody(
                    fileID: dirID,
                    infoClass: infoClass,
                    flags: flags,
                    pattern: pattern,
                    outputBufferLength: pageBufSize
                )
                let qResp = try await conn.sendSingle(
                    SMBPendingRequestSpec(
                        command: .queryDirectory,
                        treeID: treeID,
                        body: qBody,
                        expectedMaxResponsePayload: Int(pageBufSize) + 128
                    )
                )

                if qResp.header.status == .noMoreFiles {
                    break
                }
                if firstPage && (qResp.header.status == .notSupported || qResp.header.status == .invalidParameter) {
                    if infoClass == .fileIdBothDirectoryInformation {
                        infoClass = .fileBothDirectoryInformation
                        continue
                    } else if infoClass == .fileBothDirectoryInformation {
                        infoClass = .fileDirectoryInformation
                        continue
                    }
                }
                guard qResp.header.status.isSuccess else {
                    if !firstPage && qResp.header.status == .noSuchFile {
                        break
                    }
                    throw SMBError.serverStatus(qResp.header.status, command: .queryDirectory)
                }

                let page = try SMBTreeOperations.parseQueryDirectoryResponse(
                    qResp.rawPDU,
                    infoClass: infoClass,
                    parentPath: path
                )
                firstPage = false
                if page.isEmpty {
                    break
                }
                allEntries.append(contentsOf: page)
            }
            return allEntries
        }
    }

    // MARK: - Reading Files (1-RTT Compound `CREATE+READ+CLOSE` for small reads; Pipelined Multi-Credit for large reads)

    public func openReader(share: String, path: String) async throws -> SMBFileReader {
        try await withUnicodePathFallback(path: path) { candidatePath in
            try await self.openReaderExactPath(share: share, path: candidatePath)
        }
    }

    private func openReaderExactPath(share: String, path: String) async throws -> SMBFileReader {
        try await withShareRetry(share: share) { conn, treeID, info in
            let createBody = SMBTreeOperations.buildCreateBody(
                path: path,
                desiredAccess: SMBTreeOperations.genericReadAccess,
                fileAttributes: SMBTreeOperations.attrNormal,
                disposition: SMBTreeOperations.open,
                createOptions: SMBTreeOperations.nonDirectoryFile
            )
            let cResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256)
            )
            guard cResp.header.status.isSuccess else {
                throw SMBError.serverStatus(cResp.header.status, command: .create)
            }
            let created = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU)
            let chunkCap = info.dialect == .v2_0_2
                ? min(65_536, Int(info.maxReadSize))
                : min(self.configuration.preferredChunkSize, Int(info.maxReadSize))
            return SMBFileReader(
                connection: conn,
                treeID: treeID,
                path: path,
                fileID: created.fileID,
                attributes: created.attributes,
                maxReadChunk: chunkCap,
                pipelineConcurrency: self.configuration.maxPipelineConcurrency
            )
        }
    }

    /// Reads either the entire file (`range == nil`) or a specific byte range (`offset ..< end`).
    /// Automatically chooses **1-RTT Related Compound `[CREATE + READ + CLOSE]`** when the range fits in a single PDU.
    public func readFile(
        share: String,
        path: String,
        range: Range<UInt64>? = nil,
        useCompoundIfEligible: Bool = true,
        progress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Data {
        if let range {
            guard !range.isEmpty else { return Data() }
            let length = Int(range.upperBound - range.lowerBound)
            let (conn, treeID, info) = try await resolveShareContext(share: share)
            let maxSingle = info.dialect == .v2_0_2
                ? min(65_536, Int(info.maxReadSize))
                : min(configuration.preferredChunkSize, Int(info.maxReadSize))

            if useCompoundIfEligible && serverSupportsCompound && length <= maxSingle {
                let fastResult = try await withUnicodePathFallback(path: path) { candidatePath in
                    try await self.tryCompoundSingleRead(
                        connection: conn,
                        treeID: treeID,
                        path: candidatePath,
                        offset: range.lowerBound,
                        length: UInt32(length)
                    )
                }
                if let fast = fastResult {
                    progress?(Int64(fast.count))
                    return fast
                }
            }

            let reader = try await openReader(share: share, path: path)
            defer { Task { await reader.close() } }
            return try await reader.read(offset: Int64(range.lowerBound), length: length, progress: progress)
        }

        let reader = try await openReader(share: share, path: path)
        defer { Task { await reader.close() } }
        let total = await reader.fileSize
        guard total > 0 else { return Data() }
        return try await reader.read(offset: 0, length: Int(total), progress: progress)
    }

    private func tryCompoundSingleRead(
        connection: SMBConnection,
        treeID: UInt32,
        path: String,
        offset: UInt64,
        length: UInt32
    ) async throws -> Data? {
        let createBody = SMBTreeOperations.buildCreateBody(
            path: path,
            desiredAccess: SMBTreeOperations.genericReadAccess,
            disposition: SMBTreeOperations.open,
            createOptions: SMBTreeOperations.nonDirectoryFile
        )
        let readBody = SMBTreeOperations.buildReadBody(fileID: .compoundRelated, offset: offset, length: length)
        let closeBody = SMBTreeOperations.buildCloseBody(fileID: .compoundRelated)

        let responses = try await connection.sendCompound([
            SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256),
            SMBPendingRequestSpec(command: .read, treeID: treeID, flags: [.relatedOperations], body: readBody, expectedMaxResponsePayload: Int(length) + 128),
            SMBPendingRequestSpec(command: .close, treeID: treeID, flags: [.relatedOperations], body: closeBody, expectedMaxResponsePayload: 128),
        ])
        guard responses.count == 3 else { return nil }
        let cResp = responses[0]
        let rResp = responses[1]

        if cResp.header.status == .notSupported || cResp.header.status == .invalidParameter
            || rResp.header.status == .notSupported || rResp.header.status == .invalidParameter {
            serverSupportsCompound = false
            return nil
        }
        guard cResp.header.status.isSuccess else {
            throw SMBError.serverStatus(cResp.header.status, command: .create)
        }
        let created = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU)
        if rResp.header.status == .endOfFile {
            return Data()
        }
        guard rResp.header.status.isSuccess else {
            throw SMBError.serverStatus(rResp.header.status, command: .read)
        }
        let data = try SMBTreeOperations.parseReadResponse(rResp.rawPDU)
        let expected = created.attributes.size > Int64(offset)
            ? Int(min(Int64(length), created.attributes.size - Int64(offset)))
            : 0
        guard data.count >= expected else {
            // Compound READ returned a short read before EOF; fall back to openReader + looped reads.
            return nil
        }
        return data
    }

    // MARK: - Connection, Unicode Fallback & Reconnect Helpers

    internal func withUnicodePathFallback<T: Sendable>(
        path: String,
        operation: (String) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(path)
        } catch {
            if Self.isNotFoundError(error), let altPath = Self.alternateUnicodeNormalization(of: path) {
                return try await operation(altPath)
            }
            throw error
        }
    }

    internal func disableCompoundFallback() {
        serverSupportsCompound = false
    }

    internal func ensureConnection() async throws -> SMBConnection {
        try Task.checkCancellation()
        if let conn = connection {
            let isSignedIn = await conn.sessionInfo != nil
            guard connection === conn else { throw SMBError.transportClosed }
            if isSignedIn { return conn }
            forgetSession()
        }
        // No suspension from here until the flight is stored, so concurrent callers share it.
        if let flight = sessionFlight, flight.join() {
            return try await flight.value()
        }
        let flight = SMBSharedFlight<SMBConnection> { current in
            try await self.openSession(for: current)
        }
        sessionFlight = flight
        return try await flight.value()
    }

    private func openSession(for flight: SMBSharedFlight<SMBConnection>) async throws -> SMBConnection {
        defer { if sessionFlight === flight { sessionFlight = nil } }
        let conn = try await authenticateNewConnection()
        guard sessionFlight === flight, !Task.isCancelled else {
            await conn.close()
            throw SMBError.transportClosed
        }
        connection = conn
        return conn
    }

    private func authenticateNewConnection() async throws -> SMBConnection {
        let conn = SMBConnection(configuration: configuration, transport: transportFactory?())
        do {
            try await signIn(conn)
            return conn
        } catch {
            // If `.automatic` mode obtained a KDC ticket and sent a wire Kerberos token that the SMB server
            // rejected (e.g. missing server keytab), fall back once to NTLMv2 on a fresh TCP connection.
            if configuration.authentication == .automatic, !Task.isCancelled, await conn.attemptedWireKerberos {
                var ntlmConfig = configuration
                ntlmConfig.authentication = .ntlmv2Only
                let fallbackConn = SMBConnection(configuration: ntlmConfig, transport: transportFactory?())
                try await signIn(fallbackConn)
                return fallbackConn
            }
            throw error
        }
    }

    /// Closes the connection on cancellation, in case the transport's `connect()` ignores it.
    private func signIn(_ conn: SMBConnection) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            _ = try await conn.connectAndAuthenticate()
        } onCancel: {
            Task { await conn.close() }
        }
    }

    internal func resolveShareContext(share: String) async throws -> (SMBConnection, UInt32, SMBNegotiatedSessionInfo) {
        let conn = try await ensureConnection()
        let tree = try await openTree(share, on: conn)
        guard let info = await conn.sessionInfo, connection === conn,
              connectedShares[share.lowercased()]?.treeID == tree.treeID else {
            throw SMBError.transportClosed
        }
        return (conn, tree.treeID, info)
    }

    internal func withShareRetry<T: Sendable>(
        share: String,
        operation: (SMBConnection, UInt32, SMBNegotiatedSessionInfo) async throws -> T
    ) async throws -> T {
        var retried = false
        while true {
            let (conn, treeID, info) = try await resolveShareContext(share: share)
            do {
                return try await operation(conn, treeID, info)
            } catch let err as SMBError {
                let shouldReconnect: Bool
                switch err {
                case .transportClosed, .transportError:
                    shouldReconnect = true
                case .serverStatus(let st, _):
                    shouldReconnect = st.isTransientSessionDrop
                default:
                    shouldReconnect = false
                }
                if shouldReconnect && !retried {
                    retried = true
                    await discard(conn)
                    continue
                }
                throw err
            }
        }
    }
}

/// One async operation shared by several callers. A cancelled caller leaves immediately without affecting
/// the others. The last caller and explicit disconnects cancel the underlying work.
private final class SMBSharedFlight<Value: Sendable>: @unchecked Sendable {
    // `lock` guards every property except `task`, which is only written in `init`.
    private let lock = NSLock()
    private var callers = 1 // the creator
    private var outcome: Result<Value, Error>?
    private var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]
    private var task: Task<Void, Never>?

    init(_ operation: @escaping @Sendable (SMBSharedFlight<Value>) async throws -> Value) {
        task = Task {
            do {
                try Task.checkCancellation()
                let value = try await operation(self)
                self.finish(.success(value))
            } catch {
                self.finish(.failure(error))
            }
        }
    }

    /// Reserves a place for one `value()` call. Returns false once finished, so the caller starts afresh.
    func join() -> Bool {
        lock.withLock {
            guard outcome == nil else { return false }
            callers += 1
            return true
        }
    }

    /// Call exactly once per creation or successful `join()`.
    func value() async throws -> Value {
        let id = UUID()
        defer { leave() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                let ready: Result<Value, Error>? = lock.withLock {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if let outcome { return outcome }
                    waiters[id] = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter = lock.withLock { waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func cancel() {
        finish(.failure(SMBError.transportClosed))
        task?.cancel()
    }

    private func finish(_ result: Result<Value, Error>) {
        let pending: [CheckedContinuation<Value, Error>] = lock.withLock {
            guard outcome == nil else { return [] }
            outcome = result
            let all = Array(waiters.values)
            waiters.removeAll()
            return all
        }
        for waiter in pending {
            waiter.resume(with: result)
        }
    }

    private func leave() {
        let isAbandoned: Bool = lock.withLock {
            callers -= 1
            guard callers == 0, outcome == nil else { return false }
            outcome = .failure(CancellationError())
            return true
        }
        if isAbandoned { task?.cancel() }
    }
}
