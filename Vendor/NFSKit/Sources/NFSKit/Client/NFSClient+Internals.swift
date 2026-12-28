import Darwin
import Foundation

extension NFSClient {
    func mountV3(exportPath: String) async throws {
        let host = configuration.host
        guard !host.isEmpty else {
            throw NFSError.invalidConfiguration("Empty NFS host")
        }

        let mountPort: UInt16
        if let configuredMountPort = configuration.mountPort, (1...65_535).contains(configuredMountPort) {
            mountPort = UInt16(configuredMountPort)
        } else {
            mountPort = try await PortmapClient.getTCPPort(
                host: host,
                targetProgram: MountV3Client.program,
                targetVersion: MountV3Client.version,
                timeout: configuration.timeout,
                transportFactory: transportFactory
            )
        }
        let nfsPort: UInt16
        if let configuredPort = configuration.port, (1...65_535).contains(configuredPort) {
            nfsPort = UInt16(configuredPort)
        } else if let queried = try? await PortmapClient.getTCPPort(
            host: host,
            targetProgram: NFSv3Operations.program,
            targetVersion: NFSv3Operations.version,
            timeout: configuration.timeout,
            transportFactory: transportFactory
        ) {
            nfsPort = queried
        } else {
            nfsPort = NFSv3Operations.defaultPort
        }

        var auth = RPCUnixAuth()
        let mountRes = try await MountV3Client.mountWithFlavors(
            host: host,
            mountPort: mountPort,
            exportPath: exportPath,
            auth: auth,
            kerberos: configuration.kerberos,
            timeout: configuration.timeout,
            transportFactory: transportFactory
        )
        let rootFH = mountRes.rootFH

        let serverKrbFlavors = mountRes.authFlavors.compactMap(RPCSECGSSSession.security(forPseudoFlavor:))
        let serverAllowsAuthSys = mountRes.authFlavors.isEmpty || mountRes.authFlavors.contains(ONCRPCMessage.authSys) || mountRes.authFlavors.contains(ONCRPCMessage.authNone)

        var chosenGSSSecurity: NFSKerberosSecurity?
        if let krb = configuration.kerberos {
            if krb.security != .auto {
                chosenGSSSecurity = krb.security
            } else {
                chosenGSSSecurity = serverKrbFlavors.first ?? .krb5
            }
        } else if !serverAllowsAuthSys, let firstKrb = serverKrbFlavors.first, RPCSECGSSSession.hasSystemKerberosTicket() {
            chosenGSSSecurity = firstKrb
        }

        let rpc = NFSRPCConnection(transport: transportFactory(host, nfsPort))
        do {
            try await rpc.connect()
            if let sec = chosenGSSSecurity {
                let gss = try RPCSECGSSSession(security: sec)
                try await gss.establish(
                    on: rpc,
                    nfsServerHost: host,
                    program: NFSv3Operations.program,
                    version: NFSv3Operations.version,
                    credentials: configuration.kerberos,
                    timeout: configuration.timeout,
                    transportFactory: transportFactory
                )
                await rpc.installGSSSession(gss)
                self.negotiatedKerberosSecurity = sec
            } else {
                do {
                    let rootAttrs = try await NFSv3Operations.getattr(
                        rpc: rpc,
                        fh: rootFH,
                        auth: auth,
                        timeout: configuration.timeout
                    )
                    auth.uid = rootAttrs.uid
                    auth.gid = rootAttrs.gid
                } catch let NFSError.rpcAuthError(stat) where stat == 5 && RPCSECGSSSession.hasSystemKerberosTicket() {
                    // Server rejected AUTH_SYS with AUTH_TOOWEAK (5); upgrade automatically via system Kerberos ticket
                    let fallbackSec = serverKrbFlavors.first ?? .krb5
                    let gss = try RPCSECGSSSession(security: fallbackSec)
                    try await gss.establish(
                        on: rpc,
                        nfsServerHost: host,
                        program: NFSv3Operations.program,
                        version: NFSv3Operations.version,
                        credentials: nil,
                        timeout: configuration.timeout,
                        transportFactory: transportFactory
                    )
                    await rpc.installGSSSession(gss)
                    self.negotiatedKerberosSecurity = fallbackSec
                } catch {
                    // Non-fatal on world-readable shares where root getattr might differ from child lookup
                }
            }

            let info = (try? await NFSv3Operations.fsinfo(
                rpc: rpc,
                rootFH: rootFH,
                auth: auth,
                timeout: configuration.timeout
            )) ?? NFSv3Operations.FSInfo(rtmax: 65_536, wtmax: 65_536)

            clearHandleCache()
            cacheHandle(rootFH, for: "/")
            self.active = .v3(
                rpc: rpc,
                rootFH: rootFH,
                mountPort: mountPort,
                exportPath: exportPath,
                auth: auth,
                rtmax: info.rtmax,
                wtmax: info.wtmax
            )
        } catch {
            await rpc.close()
            throw error
        }
    }

    func mountV4(exportPath: String) async throws {
        let host = configuration.host
        guard !host.isEmpty else {
            throw NFSError.invalidConfiguration("Empty NFS host")
        }
        let port: UInt16
        if let configured = configuration.port, (1...65_535).contains(configured) {
            port = UInt16(configured)
        } else {
            port = NFSv4Session.defaultPort
        }

        // 1. Explicit concrete Kerberos security (.krb5 / .krb5i / .krb5p)
        if let krb = configuration.kerberos, krb.security != .auto {
            try await mountV4WithSecurity(host: host, port: port, exportPath: exportPath, security: krb.security)
            return
        }

        // 2. Kerberos .auto: discover export security via SECINFO if possible, else try [.krb5p, .krb5i, .krb5]
        if configuration.kerberos != nil {
            var candidates: [NFSKerberosSecurity] = []
            let probeRPC = NFSRPCConnection(transport: transportFactory(host, port))
            let probeSession = NFSv4Session(rpc: probeRPC, auth: RPCUnixAuth(), timeout: configuration.timeout)
            if let discovered = try? await probeSession.querySecinfoKerberosFlavors(exportPath: exportPath), !discovered.isEmpty {
                candidates = discovered
            }
            await probeSession.close()

            for fallback in [NFSKerberosSecurity.krb5p, .krb5i, .krb5] where !candidates.contains(fallback) {
                candidates.append(fallback)
            }
            var lastErr: Error = NFSError.rpcAuthError(5)
            for candidate in candidates {
                do {
                    try await mountV4WithSecurity(host: host, port: port, exportPath: exportPath, security: candidate)
                    return
                } catch let NFSError.nfs4Status(code, _) where code == 10016 {
                    lastErr = NFSError.nfs4Status(code, operation: "mount_wrongsec")
                    continue
                } catch let NFSError.rpcAuthError(stat) where stat == 5 {
                    lastErr = NFSError.rpcAuthError(stat)
                    continue
                }
            }
            throw lastErr
        }

        // 3. Default AUTH_SYS with automatic system-GSS upgrade on NFS4ERR_WRONGSEC (10016) / AUTH_TOOWEAK (5)
        let rpc = NFSRPCConnection(transport: transportFactory(host, port))
        let session = NFSv4Session(rpc: rpc, auth: RPCUnixAuth(), timeout: configuration.timeout)
        do {
            try await session.mount(exportPath: exportPath)
            clearHandleCache()
            if let rootFH = await session.exportFH {
                cacheHandle(rootFH, for: "/")
            }
            self.negotiatedKerberosSecurity = nil
            self.active = .v4(session: session, exportPath: exportPath)
        } catch {
            var shouldUpgrade = false
            if case .nfs4Status(let code, _) = error as? NFSError, code == 10016 {
                shouldUpgrade = RPCSECGSSSession.hasSystemKerberosTicket()
            } else if case .rpcAuthError(let stat) = error as? NFSError, stat == 5 {
                shouldUpgrade = RPCSECGSSSession.hasSystemKerberosTicket()
            }

            if shouldUpgrade {
                let secinfoFlavors = (try? await session.querySecinfoKerberosFlavors(exportPath: exportPath)) ?? []
                await session.close()
                var candidates = secinfoFlavors
                for f in [NFSKerberosSecurity.krb5p, .krb5i, .krb5] where !candidates.contains(f) {
                    candidates.append(f)
                }
                for candidate in candidates {
                    if (try? await mountV4WithSecurity(host: host, port: port, exportPath: exportPath, security: candidate)) != nil {
                        return
                    }
                }
            } else {
                await session.close()
            }
            throw error
        }
    }

    private func mountV4WithSecurity(
        host: String,
        port: UInt16,
        exportPath: String,
        security: NFSKerberosSecurity
    ) async throws {
        let rpc = NFSRPCConnection(transport: transportFactory(host, port))
        let session = NFSv4Session(rpc: rpc, auth: RPCUnixAuth(), timeout: configuration.timeout)
        do {
            try await rpc.connect()
            let gss = try RPCSECGSSSession(security: security)
            try await gss.establish(
                on: rpc,
                nfsServerHost: host,
                program: NFSv4Session.program,
                version: NFSv4Session.version,
                credentials: configuration.kerberos,
                timeout: configuration.timeout,
                transportFactory: transportFactory
            )
            await rpc.installGSSSession(gss)
            try await session.mount(exportPath: exportPath)
            clearHandleCache()
            if let rootFH = await session.exportFH {
                cacheHandle(rootFH, for: "/")
            }
            self.negotiatedKerberosSecurity = security
            self.active = .v4(session: session, exportPath: exportPath)
        } catch {
            await session.close()
            throw error
        }
    }

    func requireBackend() throws -> ActiveBackend {
        guard let active else {
            throw NFSError.notConnected
        }
        return active
    }

    func resolveV3Handle(
        path: String,
        rpc: NFSRPCConnection,
        rootFH: Data,
        auth: RPCUnixAuth
    ) async throws -> Data {
        let normalized = Self.normalizePath(path)
        if normalized == "/" { return rootFH }
        if let cached = cachedHandle(for: normalized) { return cached }

        let comps = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var currentFH = rootFH
        var currentPath = ""
        for comp in comps {
            currentPath += "/" + comp
            if let cached = cachedHandle(for: currentPath) {
                currentFH = cached
                continue
            }
            let (nextFH, _) = try await NFSv3Operations.lookup(
                rpc: rpc,
                dirFH: currentFH,
                name: comp,
                auth: auth,
                timeout: configuration.timeout
            )
            cacheHandle(nextFH, for: currentPath)
            currentFH = nextFH
        }
        return currentFH
    }

    func resolveV4Handle(path: String, session: NFSv4Session) async throws -> Data {
        let normalized = Self.normalizePath(path)
        if normalized == "/" {
            return try await session.requireExportFH()
        }
        if let cached = cachedHandle(for: normalized) {
            return cached
        }
        let (fh, _) = try await session.resolveFH(relativePath: normalized)
        cacheHandle(fh, for: normalized)
        return fh
    }

    func pipelinedReadChunks(
        totalBytes: Int,
        baseOffset: UInt64,
        chunkSize: Int,
        shouldContinue: @escaping @Sendable () -> Bool,
        fetchChunk: @escaping @Sendable (UInt64, Int) async throws -> (data: Data, eof: Bool)
    ) async throws -> Data {
        guard totalBytes > 0 else { return Data() }
        var specs: [(index: Int, offset: UInt64, length: Int)] = []
        var cursor = 0
        var index = 0
        while cursor < totalBytes {
            let len = min(chunkSize, totalBytes - cursor)
            specs.append((index, baseOffset + UInt64(cursor), len))
            cursor += len
            index += 1
        }

        if specs.count == 1 {
            try Task.checkCancellation()
            return try await Self.readExactChunk(
                offset: specs[0].offset,
                length: specs[0].length,
                shouldContinue: shouldContinue,
                fetchChunk: fetchChunk
            ).data
        }

        let concurrency = min(configuration.maxConcurrentReadChunks, specs.count)
        var results = [(data: Data, reachedEOF: Bool)?](repeating: nil, count: specs.count)
        var nextSpecIndex = 0

        try await withThrowingTaskGroup(of: (Int, Data, Bool).self) { group in
            while nextSpecIndex < concurrency {
                let spec = specs[nextSpecIndex]
                nextSpecIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    let chunk = try await Self.readExactChunk(
                        offset: spec.offset,
                        length: spec.length,
                        shouldContinue: shouldContinue,
                        fetchChunk: fetchChunk
                    )
                    return (spec.index, chunk.data, chunk.reachedEOF)
                }
            }

            while let (idx, chunk, reachedEOF) = try await group.next() {
                results[idx] = (chunk, reachedEOF)
                if nextSpecIndex < specs.count, shouldContinue(), !Task.isCancelled {
                    let spec = specs[nextSpecIndex]
                    nextSpecIndex += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let nextChunk = try await Self.readExactChunk(
                            offset: spec.offset,
                            length: spec.length,
                            shouldContinue: shouldContinue,
                            fetchChunk: fetchChunk
                        )
                        return (spec.index, nextChunk.data, nextChunk.reachedEOF)
                    }
                }
            }
        }

        var assembled = Data()
        assembled.reserveCapacity(totalBytes)
        for (i, part) in results.enumerated() {
            guard let part else { break }
            assembled.append(part.data)
            if part.reachedEOF || part.data.count < specs[i].length {
                break
            }
        }
        return assembled
    }

    private static func readExactChunk(
        offset: UInt64,
        length: Int,
        shouldContinue: @escaping @Sendable () -> Bool,
        fetchChunk: @escaping @Sendable (UInt64, Int) async throws -> (data: Data, eof: Bool)
    ) async throws -> (data: Data, reachedEOF: Bool) {
        guard length > 0 else { return (Data(), false) }
        let first = try await fetchChunk(offset, length)
        if first.data.count >= length {
            let exact = first.data.count == length ? first.data : Data(first.data.prefix(length))
            return (exact, first.eof)
        }
        if first.eof {
            return (first.data, true)
        }
        guard !first.data.isEmpty else {
            throw NFSError.transportError(
                "Unexpected zero-byte non-EOF NFS read at offset \(offset)",
                posixCode: EIO
            )
        }
        var buffer = Data(capacity: length)
        buffer.append(first.data)
        while buffer.count < length {
            try Task.checkCancellation()
            guard shouldContinue() else {
                return (buffer, false)
            }
            let remaining = length - buffer.count
            let next = try await fetchChunk(offset + UInt64(buffer.count), remaining)
            if !next.data.isEmpty {
                let take = min(next.data.count, remaining)
                buffer.append(next.data.prefix(take))
            }
            if next.eof {
                return (buffer, true)
            }
            if next.data.isEmpty {
                throw NFSError.transportError(
                    "Unexpected zero-byte non-EOF NFS read at offset \(offset + UInt64(buffer.count))",
                    posixCode: EIO
                )
            }
        }
        return (buffer, false)
    }

    // MARK: - Bounded LRU FileHandle Cache

    func cachedHandle(for path: String) -> Data? {
        handleCache[path]
    }

    func cacheHandle(_ fh: Data, for path: String) {
        if handleCache[path] == nil {
            if handleCacheOrder.count >= 512, let evicted = handleCacheOrder.first {
                handleCacheOrder.removeFirst()
                handleCache.removeValue(forKey: evicted)
            }
            handleCacheOrder.append(path)
        }
        handleCache[path] = fh
    }

    func evictHandle(for path: String) {
        if handleCache.removeValue(forKey: path) != nil {
            handleCacheOrder.removeAll { $0 == path }
        }
    }

    func evictHandlePrefix(_ prefix: String) {
        let slashPrefix = prefix == "/" ? "/" : prefix + "/"
        let keys = handleCache.keys.filter { $0 == prefix || $0.hasPrefix(slashPrefix) }
        for k in keys {
            handleCache.removeValue(forKey: k)
        }
        if !keys.isEmpty {
            let set = Set(keys)
            handleCacheOrder.removeAll { set.contains($0) }
        }
    }

    func clearHandleCache() {
        handleCache.removeAll()
        handleCacheOrder.removeAll()
    }

    // MARK: - Path Helpers

    static func normalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return "/" }
        let comps = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return comps.isEmpty ? "/" : "/" + comps.joined(separator: "/")
    }

    static func joinPath(_ parent: String, _ name: String) -> String {
        parent == "/" ? "/\(name)" : "\(parent)/\(name)"
    }

    static func splitParentAndName(_ normalizedPath: String) throws -> (parent: String, name: String) {
        guard normalizedPath != "/" else {
            throw NFSError.invalidConfiguration("Cannot mutate NFS export root '/'")
        }
        let ns = normalizedPath as NSString
        let parentRaw = ns.deletingLastPathComponent
        let parent = (parentRaw.isEmpty || parentRaw == "/") ? "/" : parentRaw
        let name = ns.lastPathComponent
        guard !name.isEmpty else {
            throw NFSError.invalidConfiguration("Empty file name in path \(normalizedPath)")
        }
        return (parent, name)
    }
}
