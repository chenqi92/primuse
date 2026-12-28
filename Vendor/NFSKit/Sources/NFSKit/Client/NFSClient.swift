import Darwin
import Foundation

/// Configuration for a pure-Swift 6 `NFSClient` instance.
public struct NFSClientConfiguration: Sendable {
    public var host: String
    /// Explicit NFS TCP port (used for NFSv4, or for NFSv3 when `rpcbind` is bypassed; defaults to `nil`).
    public var port: Int?
    /// Explicit MOUNTv3 TCP port (optional; defaults to `nil`, which queries `rpcbind` on port 111).
    public var mountPort: Int?
    public var version: NFSProtocolVersion
    /// Per-RPC request deadline in seconds.
    public var timeout: TimeInterval
    /// Maximum concurrent pipelined RPC `READ` chunks per `read(...)` call.
    public var maxConcurrentReadChunks: Int
    /// Optional enterprise Kerberos v5 (`RPCSEC_GSS`: `krb5`, `krb5i`, `krb5p`) credentials.
    public var kerberos: NFSKerberosCredentials?

    public init(
        host: String,
        port: Int? = nil,
        mountPort: Int? = nil,
        version: NFSProtocolVersion = .v3,
        timeout: TimeInterval = 20,
        maxConcurrentReadChunks: Int = 6,
        kerberos: NFSKerberosCredentials? = nil
    ) {
        self.host = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        self.port = port
        self.mountPort = mountPort
        self.version = version
        self.timeout = max(1, timeout)
        self.maxConcurrentReadChunks = max(1, min(16, maxConcurrentReadChunks))
        self.kerberos = kerberos
    }
}

/// Pure-Swift 6 asynchronous NFSv3 & NFSv4 client supporting concurrent XID pipelining,
/// bounded path-to-filehandle caching, automatic root export uid/gid adoption, and instant task cancellation.
public actor NFSClient {
    private static let maximumTransferSize = 1_048_576
    private static let handleCacheCapacity = 512

    public let configuration: NFSClientConfiguration
    let transportFactory: NFSTransportFactory

    enum ActiveBackend {
        case v3(rpc: NFSRPCConnection, rootFH: Data, mountPort: UInt16, exportPath: String, auth: RPCUnixAuth, rtmax: Int, wtmax: Int)
        case v4(session: NFSv4Session, exportPath: String)
    }

    var active: ActiveBackend?
    var handleCache: [String: Data] = [:]
    var handleCacheOrder: [String] = []
    public internal(set) var negotiatedKerberosSecurity: NFSKerberosSecurity?

    public init(
        configuration: NFSClientConfiguration,
        transportFactory: NFSTransportFactory? = nil
    ) {
        self.configuration = configuration
        let connectTimeout = configuration.timeout
        self.transportFactory = transportFactory ?? { host, port in
            NWConnectionNFSTransport(host: host, port: port, connectTimeout: connectTimeout)
        }
    }

    /// Enumerates NFSv3 exported directories via `MOUNTPROC3_EXPORT` in server order.
    public static func listExports(
        host: String,
        mountPort: UInt16? = nil,
        timeout: TimeInterval = 15,
        transportFactory: NFSTransportFactory? = nil
    ) async throws -> [String] {
        let cleanHost = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !cleanHost.isEmpty else {
            throw NFSError.invalidConfiguration("Empty NFS host")
        }
        let factory = transportFactory ?? { h, p in
            NWConnectionNFSTransport(host: h, port: p, connectTimeout: timeout)
        }
        return try await MountV3Client.listExports(
            host: cleanHost,
            mountPort: mountPort,
            timeout: timeout,
            transportFactory: factory
        )
    }

    public func mount(exportPath: String) async throws {
        let normalizedExport = Self.normalizePath(exportPath)
        if let active {
            switch active {
            case .v3(_, _, _, let mounted, _, _, _) where mounted == normalizedExport:
                return
            case .v4(_, let mounted) where mounted == normalizedExport:
                return
            default:
                await unmount()
            }
        }

        switch configuration.version {
        case .v3:
            try await mountV3(exportPath: normalizedExport)
        case .v4:
            try await mountV4(exportPath: normalizedExport)
        }
    }

    public func unmount() async {
        let current = active
        active = nil
        negotiatedKerberosSecurity = nil
        clearHandleCache()
        guard let current else { return }
        switch current {
        case .v3(let rpc, _, let mountPort, let exportPath, let auth, _, _):
            if let gss = await rpc.activeGSSSession {
                await gss.destroy(
                    on: rpc,
                    program: NFSv3Operations.program,
                    version: NFSv3Operations.version,
                    timeout: min(3, configuration.timeout)
                )
            }
            await rpc.close()
            if mountPort > 0 {
                await MountV3Client.unmount(
                    host: configuration.host,
                    mountPort: mountPort,
                    exportPath: exportPath,
                    auth: auth,
                    timeout: min(5, configuration.timeout),
                    transportFactory: transportFactory
                )
            }
        case .v4(let session, _):
            await session.close()
        }
    }

    // MARK: - Directory & File Inspection

    public func listDirectory(_ path: String) async throws -> [NFSDirectoryEntry] {
        let normalized = Self.normalizePath(path)
        let backend = try requireBackend()

        switch backend {
        case .v3(let rpc, let rootFH, _, _, let auth, _, _):
            let dirFH = try await resolveV3Handle(path: normalized, rpc: rpc, rootFH: rootFH, auth: auth)
            let listed = try await NFSv3Operations.listDirectory(
                rpc: rpc,
                dirFH: dirFH,
                auth: auth,
                timeout: configuration.timeout
            )
            for item in listed {
                if let childFH = item.fileHandle {
                    cacheHandle(childFH, for: Self.joinPath(normalized, item.entry.name))
                }
            }
            return listed.map(\.entry)

        case .v4(let session, _):
            let dirFH = try await resolveV4Handle(path: normalized, session: session)
            let listed = try await session.listDirectory(dirFH: dirFH)
            for item in listed {
                if let childFH = item.fileHandle {
                    cacheHandle(childFH, for: Self.joinPath(normalized, item.entry.name))
                }
            }
            return listed.map(\.entry)
        }
    }

    public func attributes(_ path: String) async throws -> NFSFileAttributes {
        let normalized = Self.normalizePath(path)
        let backend = try requireBackend()

        switch backend {
        case .v3(let rpc, let rootFH, _, _, let auth, _, _):
            let fh = try await resolveV3Handle(path: normalized, rpc: rpc, rootFH: rootFH, auth: auth)
            do {
                return try await NFSv3Operations.getattr(rpc: rpc, fh: fh, auth: auth, timeout: configuration.timeout)
            } catch let err as NFSError where err.isStaleHandleOrState {
                evictHandle(for: normalized)
                let fresh = try await resolveV3Handle(path: normalized, rpc: rpc, rootFH: rootFH, auth: auth)
                return try await NFSv3Operations.getattr(rpc: rpc, fh: fresh, auth: auth, timeout: configuration.timeout)
            }

        case .v4(let session, _):
            if let cached = cachedHandle(for: normalized),
               let attrs = try? await session.getattr(fh: cached) {
                return attrs
            }
            evictHandle(for: normalized)
            let (fh, attrs) = try await session.resolveFH(relativePath: normalized)
            cacheHandle(fh, for: normalized)
            return attrs
        }
    }

    public func fileSize(_ path: String) async throws -> UInt64 {
        try await attributes(path).size
    }

    // MARK: - Concurrent Pipelined Range Read & Streaming Transfer

    public func read(
        _ path: String,
        offset: UInt64,
        length: Int,
        shouldContinue: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Data {
        guard length > 0 else { return Data() }
        let normalized = Self.normalizePath(path)
        let backend = try requireBackend()

        switch backend {
        case .v3(let rpc, let rootFH, _, _, let auth, let rtmax, _):
            let fh = try await resolveV3Handle(path: normalized, rpc: rpc, rootFH: rootFH, auth: auth)
            let attrs = try await NFSv3Operations.getattr(rpc: rpc, fh: fh, auth: auth, timeout: configuration.timeout)
            guard attrs.size > offset else { return Data() }
            let total = Int(min(UInt64(length), attrs.size - offset, UInt64(Int.max)))
            let chunkSize = min(Self.maximumTransferSize, max(16_384, rtmax))
            return try await pipelinedReadChunks(
                totalBytes: total,
                baseOffset: offset,
                chunkSize: chunkSize,
                shouldContinue: shouldContinue
            ) { chunkOffset, chunkLen in
                try await NFSv3Operations.readChunk(
                    rpc: rpc,
                    fh: fh,
                    offset: chunkOffset,
                    count: chunkLen,
                    auth: auth,
                    timeout: self.configuration.timeout
                )
            }

        case .v4(let session, _):
            let (parentPath, name) = try Self.splitParentAndName(normalized)
            let parentFH = try await resolveV4Handle(path: parentPath, session: session)
            let attrs = try await attributes(normalized)
            guard attrs.size > offset else { return Data() }
            let total = Int(min(UInt64(length), attrs.size - offset, UInt64(Int.max)))
            let chunkSize = min(Self.maximumTransferSize, max(16_384, await session.maxReadBytes))

            let opened = try await session.openForRead(parentDirFH: parentFH, fileName: name)
            do {
                let data = try await pipelinedReadChunks(
                    totalBytes: total,
                    baseOffset: offset,
                    chunkSize: chunkSize,
                    shouldContinue: shouldContinue
                ) { chunkOffset, chunkLen in
                    try await session.readChunk(opened: opened, offset: chunkOffset, count: chunkLen)
                }
                await session.closeFile(opened)
                return data
            } catch {
                await session.closeFile(opened)
                throw error
            }
        }
    }

    public func download(_ path: String, to localURL: URL) async throws {
        let normalized = Self.normalizePath(path)
        let backend = try requireBackend()
        let fm = FileManager.default
        try fm.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stagingURL = localURL.deletingLastPathComponent()
            .appendingPathComponent(".\(localURL.lastPathComponent).\(UUID().uuidString.prefix(8)).part")
        guard fm.createFile(atPath: stagingURL.path, contents: nil) else {
            throw NFSError.transportError("Failed to create NFS download staging file", posixCode: EIO)
        }
        let output = try FileHandle(forWritingTo: stagingURL)

        do {
            switch backend {
            case .v3(let rpc, let rootFH, _, _, let auth, let rtmax, _):
                let fh = try await resolveV3Handle(path: normalized, rpc: rpc, rootFH: rootFH, auth: auth)
                let chunkSize = min(Self.maximumTransferSize, max(16_384, rtmax))
                var offset: UInt64 = 0
                while true {
                    try Task.checkCancellation()
                    let (chunk, eof) = try await NFSv3Operations.readChunk(
                        rpc: rpc,
                        fh: fh,
                        offset: offset,
                        count: chunkSize,
                        auth: auth,
                        timeout: configuration.timeout
                    )
                    if !chunk.isEmpty {
                        try output.write(contentsOf: chunk)
                        offset += UInt64(chunk.count)
                    }
                    if eof { break }
                    if chunk.isEmpty {
                        throw NFSError.transportError(
                            "Unexpected zero-byte non-EOF NFSv3 read at offset \(offset)",
                            posixCode: EIO
                        )
                    }
                }

            case .v4(let session, _):
                let (parentPath, name) = try Self.splitParentAndName(normalized)
                let parentFH = try await resolveV4Handle(path: parentPath, session: session)
                let chunkSize = min(Self.maximumTransferSize, max(16_384, await session.maxReadBytes))
                let opened = try await session.openForRead(parentDirFH: parentFH, fileName: name)
                do {
                    var offset: UInt64 = 0
                    while true {
                        try Task.checkCancellation()
                        let (chunk, eof) = try await session.readChunk(opened: opened, offset: offset, count: chunkSize)
                        if !chunk.isEmpty {
                            try output.write(contentsOf: chunk)
                            offset += UInt64(chunk.count)
                        }
                        if eof { break }
                        if chunk.isEmpty {
                            throw NFSError.transportError(
                                "Unexpected zero-byte non-EOF NFSv4 read at offset \(offset)",
                                posixCode: EIO
                            )
                        }
                    }
                    await session.closeFile(opened)
                } catch {
                    await session.closeFile(opened)
                    throw error
                }
            }
            try output.synchronize()
            try output.close()
            if fm.fileExists(atPath: localURL.path) {
                _ = try fm.replaceItemAt(localURL, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: localURL)
            }
        } catch {
            try? output.close()
            try? fm.removeItem(at: stagingURL)
            throw error
        }
    }

    public func upload(
        from localURL: URL,
        to path: String,
        exclusive: Bool = false,
        mode: UInt32 = 0o644
    ) async throws {
        let normalized = Self.normalizePath(path)
        let (parentPath, fileName) = try Self.splitParentAndName(normalized)
        let backend = try requireBackend()
        let input = try FileHandle(forReadingFrom: localURL)
        defer { try? input.close() }
        evictHandle(for: normalized)

        switch backend {
        case .v3(let rpc, let rootFH, _, _, let auth, _, let wtmax):
            let dirFH = try await resolveV3Handle(path: parentPath, rpc: rpc, rootFH: rootFH, auth: auth)
            let fileFH = try await NFSv3Operations.createFile(
                rpc: rpc,
                dirFH: dirFH,
                name: fileName,
                mode: mode,
                exclusive: exclusive,
                auth: auth,
                timeout: configuration.timeout
            )
            if !exclusive {
                try? await NFSv3Operations.truncate(rpc: rpc, fh: fileFH, size: 0, auth: auth, timeout: configuration.timeout)
            }
            let chunkSize = min(Self.maximumTransferSize, max(16_384, wtmax))
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try input.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }
                var sliceOffset = 0
                while sliceOffset < chunk.count {
                    try Task.checkCancellation()
                    let remaining = chunk[(chunk.startIndex + sliceOffset)..<chunk.endIndex]
                    let written = try await NFSv3Operations.writeChunk(
                        rpc: rpc,
                        fh: fileFH,
                        offset: offset,
                        data: remaining,
                        auth: auth,
                        timeout: configuration.timeout
                    )
                    guard written > 0, written <= remaining.count else {
                        throw NFSError.transportError(
                            "Invalid short write count \(written) for \(remaining.count) remaining bytes on NFSv3",
                            posixCode: EIO
                        )
                    }
                    sliceOffset += written
                    offset += UInt64(written)
                }
            }
            cacheHandle(fileFH, for: normalized)

        case .v4(let session, _):
            let parentFH = try await resolveV4Handle(path: parentPath, session: session)
            let chunkSize = min(Self.maximumTransferSize, max(16_384, await session.maxWriteBytes))
            let opened = try await session.openForWrite(
                parentDirFH: parentFH,
                fileName: fileName,
                exclusive: exclusive,
                mode: mode
            )
            do {
                var offset: UInt64 = 0
                while true {
                    try Task.checkCancellation()
                    let chunk = try input.read(upToCount: chunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    var sliceOffset = 0
                    while sliceOffset < chunk.count {
                        try Task.checkCancellation()
                        let remaining = chunk[(chunk.startIndex + sliceOffset)..<chunk.endIndex]
                        let written = try await session.writeChunk(opened: opened, offset: offset, data: remaining)
                        guard written > 0, written <= remaining.count else {
                            throw NFSError.transportError(
                                "Invalid short write count \(written) for \(remaining.count) remaining bytes on NFSv4",
                                posixCode: EIO
                            )
                        }
                        sliceOffset += written
                        offset += UInt64(written)
                    }
                }
                await session.closeFile(opened)
                cacheHandle(opened.fh, for: normalized)
            } catch {
                await session.closeFile(opened)
                throw error
            }
        }
    }

    public func makeDirectory(_ path: String, mode: UInt32 = 0o755) async throws {
        let normalized = Self.normalizePath(path)
        let (parentPath, name) = try Self.splitParentAndName(normalized)
        let backend = try requireBackend()
        switch backend {
        case .v3(let rpc, let rootFH, _, _, let auth, _, _):
            let dirFH = try await resolveV3Handle(path: parentPath, rpc: rpc, rootFH: rootFH, auth: auth)
            let fh = try await NFSv3Operations.makeDirectory(
                rpc: rpc,
                dirFH: dirFH,
                name: name,
                mode: mode,
                auth: auth,
                timeout: configuration.timeout
            )
            cacheHandle(fh, for: normalized)
        case .v4(let session, _):
            let dirFH = try await resolveV4Handle(path: parentPath, session: session)
            let fh = try await session.makeDirectory(parentDirFH: dirFH, name: name, mode: mode)
            cacheHandle(fh, for: normalized)
        }
    }

    public func remove(_ path: String, isDirectory: Bool = false) async throws {
        let normalized = Self.normalizePath(path)
        let (parentPath, name) = try Self.splitParentAndName(normalized)
        let backend = try requireBackend()
        evictHandlePrefix(normalized)

        switch backend {
        case .v3(let rpc, let rootFH, _, _, let auth, _, _):
            let dirFH = try await resolveV3Handle(path: parentPath, rpc: rpc, rootFH: rootFH, auth: auth)
            try await NFSv3Operations.remove(
                rpc: rpc,
                dirFH: dirFH,
                name: name,
                isDirectory: isDirectory,
                auth: auth,
                timeout: configuration.timeout
            )
        case .v4(let session, _):
            let dirFH = try await resolveV4Handle(path: parentPath, session: session)
            try await session.removeItem(parentDirFH: dirFH, name: name)
        }
    }

    public func rename(_ path: String, to newPath: String) async throws {
        let srcNorm = Self.normalizePath(path)
        let dstNorm = Self.normalizePath(newPath)
        let (srcParent, srcName) = try Self.splitParentAndName(srcNorm)
        let (dstParent, dstName) = try Self.splitParentAndName(dstNorm)
        let backend = try requireBackend()
        evictHandlePrefix(srcNorm)
        evictHandlePrefix(dstNorm)

        switch backend {
        case .v3(let rpc, let rootFH, _, _, let auth, _, _):
            let srcDirFH = try await resolveV3Handle(path: srcParent, rpc: rpc, rootFH: rootFH, auth: auth)
            let dstDirFH = srcParent == dstParent
                ? srcDirFH
                : try await resolveV3Handle(path: dstParent, rpc: rpc, rootFH: rootFH, auth: auth)
            try await NFSv3Operations.rename(
                rpc: rpc,
                fromDirFH: srcDirFH,
                fromName: srcName,
                toDirFH: dstDirFH,
                toName: dstName,
                auth: auth,
                timeout: configuration.timeout
            )
        case .v4(let session, _):
            let srcDirFH = try await resolveV4Handle(path: srcParent, session: session)
            let dstDirFH = srcParent == dstParent
                ? srcDirFH
                : try await resolveV4Handle(path: dstParent, session: session)
            try await session.renameItem(
                fromDirFH: srcDirFH,
                fromName: srcName,
                toDirFH: dstDirFH,
                toName: dstName
            )
        }
    }
}
