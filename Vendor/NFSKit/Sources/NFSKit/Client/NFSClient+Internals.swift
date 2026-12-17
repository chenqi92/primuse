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
        let rootFH = try await MountV3Client.mount(
            host: host,
            mountPort: mountPort,
            exportPath: exportPath,
            auth: auth,
            timeout: configuration.timeout,
            transportFactory: transportFactory
        )

        let rpc = NFSRPCConnection(transport: transportFactory(host, nfsPort))
        do {
            try await rpc.connect()
            // Adopt export root's uid/gid automatically (matches legacy NFSKit / LibNFSSession behavior
            // so non-world-readable NAS shares are readable without manual UID configuration).
            if let rootAttrs = try? await NFSv3Operations.getattr(
                rpc: rpc,
                fh: rootFH,
                auth: auth,
                timeout: configuration.timeout
            ) {
                auth.uid = rootAttrs.uid
                auth.gid = rootAttrs.gid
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

        let rpc = NFSRPCConnection(transport: transportFactory(host, port))
        let session = NFSv4Session(rpc: rpc, auth: RPCUnixAuth(), timeout: configuration.timeout)
        do {
            try await session.mount(exportPath: exportPath)
            clearHandleCache()
            if let rootFH = await session.exportFH {
                cacheHandle(rootFH, for: "/")
            }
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
        fetchChunk: @escaping @Sendable (UInt64, Int) async throws -> Data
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
            return try await fetchChunk(specs[0].offset, specs[0].length)
        }

        let concurrency = min(configuration.maxConcurrentReadChunks, specs.count)
        var results = [Data?](repeating: nil, count: specs.count)
        var nextSpecIndex = 0

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            while nextSpecIndex < concurrency {
                let spec = specs[nextSpecIndex]
                nextSpecIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    let chunk = try await fetchChunk(spec.offset, spec.length)
                    return (spec.index, chunk)
                }
            }

            while let (idx, chunk) = try await group.next() {
                results[idx] = chunk
                if nextSpecIndex < specs.count, shouldContinue(), !Task.isCancelled {
                    let spec = specs[nextSpecIndex]
                    nextSpecIndex += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let nextChunk = try await fetchChunk(spec.offset, spec.length)
                        return (spec.index, nextChunk)
                    }
                }
            }
        }

        var assembled = Data()
        assembled.reserveCapacity(totalBytes)
        for (i, part) in results.enumerated() {
            guard let part else { break }
            assembled.append(part)
            if part.count < specs[i].length {
                break
            }
        }
        return assembled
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
