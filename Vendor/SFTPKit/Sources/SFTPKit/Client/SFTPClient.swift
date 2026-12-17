import Foundation

/// Configuration for a pure-Swift 6 `SFTPClient`.
public struct SFTPClientConfiguration: Sendable {
    public var host: String
    public var port: Int
    public var authentication: SFTPAuthentication
    public var hostKeyValidator: SSHHostKeyValidator
    public var cipherPreference: SFTPCipherPreference
    /// Controls on-demand fallback to legacy DH / CBC / SHA-1 / DSA algorithms for 15+ year old routers & NAS devices.
    public var legacyAlgorithmPolicy: SFTPLegacyAlgorithmPolicy
    public var timeout: TimeInterval
    /// Maximum concurrent pipelined `SSH_FXP_READ` / `SSH_FXP_WRITE` chunks per file operation.
    public var maxConcurrentChunks: Int
    /// Preferred SFTP chunk size (64 KiB works across OpenSSH, Dropbear, ProFTPD mod_sftp, and Synology without short-read splits).
    public var chunkSize: Int

    public init(
        host: String,
        port: Int = 22,
        authentication: SFTPAuthentication,
        hostKeyValidator: @escaping SSHHostKeyValidator = { _ in },
        cipherPreference: SFTPCipherPreference = .automatic,
        legacyAlgorithmPolicy: SFTPLegacyAlgorithmPolicy = .modernWithLegacyFallback,
        timeout: TimeInterval = 20,
        maxConcurrentChunks: Int = 8,
        chunkSize: Int = 65_536
    ) {
        self.host = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        self.port = port
        self.authentication = authentication
        self.hostKeyValidator = hostKeyValidator
        self.cipherPreference = cipherPreference
        self.legacyAlgorithmPolicy = legacyAlgorithmPolicy
        self.timeout = max(1, timeout)
        self.maxConcurrentChunks = max(1, min(16, maxConcurrentChunks))
        self.chunkSize = max(4096, min(262_144, chunkSize))
    }
}

/// Pure-Swift 6 SFTP v3 (`draft-ietf-secsh-filexfer-02` + OpenSSH extensions) client actor
/// with concurrent `request-id` multiplexing, sliding-window pipelined I/O, and zero external dependencies.
public actor SFTPClient {
    // SFTP packet types
    static let fxpInit: UInt8          = 1
    static let fxpVersion: UInt8       = 2
    static let fxpOpen: UInt8          = 3
    static let fxpClose: UInt8         = 4
    static let fxpRead: UInt8          = 5
    static let fxpWrite: UInt8         = 6
    static let fxpLstat: UInt8         = 7
    static let fxpFstat: UInt8         = 8
    static let fxpSetstat: UInt8       = 9
    static let fxpFsetstat: UInt8      = 10
    static let fxpOpendir: UInt8       = 11
    static let fxpReaddir: UInt8       = 12
    static let fxpRemove: UInt8        = 13
    static let fxpMkdir: UInt8         = 14
    static let fxpRmdir: UInt8         = 15
    static let fxpRealpath: UInt8      = 16
    static let fxpStat: UInt8          = 17
    static let fxpRename: UInt8        = 18
    static let fxpStatus: UInt8        = 101
    static let fxpHandle: UInt8        = 102
    static let fxpData: UInt8          = 103
    static let fxpName: UInt8          = 104
    static let fxpAttrs: UInt8         = 105
    static let fxpExtended: UInt8      = 200
    static let fxpExtendedReply: UInt8 = 201

    public let configuration: SFTPClientConfiguration
    private let transportFactory: SSHTransportFactory

    var connection: SSHConnection?
    private var demuxTask: Task<Void, Never>?
    private var nextRequestID: UInt32 = 1
    private var pendingRequests: [UInt32: CheckedContinuation<Data, Error>] = [:]
    private var terminalError: Error?

    public private(set) var serverProtocolVersion: UInt32 = 3
    public private(set) var serverExtensions: [String: String] = [:]
    public private(set) var negotiatedAlgorithms: SSHNegotiatedAlgorithms?

    public init(
        configuration: SFTPClientConfiguration,
        transportFactory: SSHTransportFactory? = nil
    ) {
        self.configuration = configuration
        let connectTimeout = configuration.timeout
        self.transportFactory = transportFactory ?? { host, port in
            NWConnectionSSHTransport(host: host, port: port, connectTimeout: connectTimeout)
        }
    }

    public var isActive: Bool {
        get async {
            guard let connection, terminalError == nil else { return false }
            return await connection.isActive
        }
    }

    public var supportsPOSIXRename: Bool {
        serverExtensions["posix-rename@openssh.com"] == "1"
    }

    public func connect() async throws {
        if await isActive { return }
        await close()

        guard !configuration.host.isEmpty, (1...65_535).contains(configuration.port) else {
            throw SFTPError.invalidConfiguration("Invalid SFTP endpoint \(configuration.host):\(configuration.port)")
        }

        let initialAllowLegacy = (configuration.legacyAlgorithmPolicy == .legacyEnabled)
        do {
            try await establishOnce(allowLegacyAlgorithms: initialAllowLegacy, usedLegacyFallback: false)
        } catch {
            guard configuration.legacyAlgorithmPolicy == .modernWithLegacyFallback,
                  !initialAllowLegacy,
                  let retryableError = error as? SSHLegacyFallbackSignal else {
                throw error
            }
            _ = retryableError
            try await establishOnce(allowLegacyAlgorithms: true, usedLegacyFallback: true)
        }
    }

    private func establishOnce(allowLegacyAlgorithms: Bool, usedLegacyFallback: Bool) async throws {
        let transport = transportFactory(configuration.host, UInt16(configuration.port))
        let ssh = SSHConnection(
            transport: transport,
            cipherPreference: configuration.cipherPreference,
            allowLegacyAlgorithms: allowLegacyAlgorithms,
            usedLegacyFallback: usedLegacyFallback,
            hostKeyValidator: configuration.hostKeyValidator
        )

        do {
            try await ssh.establishSFTPSubsystem(authentication: configuration.authentication)
            self.negotiatedAlgorithms = await ssh.negotiatedAlgorithms

            // SFTP protocol negotiation: SSH_FXP_INIT (version 3) -> SSH_FXP_VERSION
            var initPkt = SSHWriter(capacity: 5)
            initPkt.writeByte(Self.fxpInit)
            initPkt.writeUInt32(3)
            try await ssh.sendSFTPFrame(initPkt.data)

            let verFrame = try await ssh.receiveSFTPFrame()
            var vr = SSHReader(data: verFrame)
            let msgType = try vr.readByte()
            guard msgType == Self.fxpVersion else {
                throw SFTPError.protocolError("Expected SSH_FXP_VERSION (2), got \(msgType)")
            }
            self.serverProtocolVersion = try vr.readUInt32()
            var exts: [String: String] = [:]
            while !vr.isAtEnd {
                guard let name = try? vr.readString(maxLength: 256),
                      let data = try? vr.readString(maxLength: 1024) else { break }
                exts[name] = data
            }
            self.serverExtensions = exts
            self.terminalError = nil
            self.connection = ssh
            self.demuxTask = Task { [weak self] in
                guard let self else { return }
                await self.runDemuxLoop(ssh: ssh)
            }
        } catch {
            let canFallback = await ssh.canRetryWithLegacyAlgorithms(after: error)
            await ssh.close()
            if canFallback && !allowLegacyAlgorithms && configuration.legacyAlgorithmPolicy == .modernWithLegacyFallback {
                throw SSHLegacyFallbackSignal(underlyingError: error)
            }
            throw error
        }
    }

    public func close() async {
        demuxTask?.cancel()
        demuxTask = nil
        let ssh = connection
        connection = nil
        let err = terminalError ?? SFTPError.channelClosed
        failAllPending(with: err)
        if let ssh {
            await ssh.close()
        }
    }

    // MARK: - Concurrent Request Multiplexer

    func allocateRequestID() -> UInt32 {
        let id = nextRequestID
        nextRequestID &+= 1
        if nextRequestID == 0 { nextRequestID = 1 }
        return id
    }

    func sendRequest(type: UInt8, buildBody: (inout SSHWriter) -> Void) async throws -> Data {
        if let terminalError { throw terminalError }
        guard let ssh = connection else {
            throw SFTPError.channelClosed
        }
        let reqID = allocateRequestID()
        var writer = SSHWriter(capacity: 128)
        writer.writeByte(type)
        writer.writeUInt32(reqID)
        buildBody(&writer)
        let payload = writer.data

        let timeoutNanos = UInt64(max(1, configuration.timeout) * 1_000_000_000)
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanos)
            guard !Task.isCancelled else { return }
            await self?.cancelPendingRequest(reqID, error: SFTPError.timeout)
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                if let terminalError = self.terminalError {
                    cont.resume(throwing: terminalError)
                    return
                }
                self.pendingRequests[reqID] = cont
                Task { [weak self] in
                    do {
                        try await ssh.sendSFTPFrame(payload)
                    } catch {
                        await self?.cancelPendingRequest(reqID, error: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPendingRequest(reqID, error: CancellationError())
            }
        }
    }

    private func cancelPendingRequest(_ reqID: UInt32, error: Error) {
        if let cont = pendingRequests.removeValue(forKey: reqID) {
            cont.resume(throwing: error)
        }
    }

    private func runDemuxLoop(ssh: SSHConnection) async {
        do {
            while !Task.isCancelled {
                let frame = try await ssh.receiveSFTPFrame()
                guard frame.count >= 5 else {
                    throw SFTPError.protocolError("Truncated SFTP response frame (\(frame.count) bytes)")
                }
                var r = SSHReader(data: frame)
                _ = try r.readByte() // type
                let reqID = try r.readUInt32()
                if let cont = pendingRequests.removeValue(forKey: reqID) {
                    cont.resume(returning: frame)
                }
            }
        } catch {
            if terminalError == nil {
                terminalError = error
            }
            failAllPending(with: error)
        }
    }

    private func failAllPending(with error: Error) {
        let all = pendingRequests
        pendingRequests.removeAll()
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }
}
