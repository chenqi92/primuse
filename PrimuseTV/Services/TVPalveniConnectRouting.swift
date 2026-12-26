#if os(tvOS)
import Foundation
import PrimuseKit

// Apple TV 的几个路由器(列目录、协议直连读字节)里的 Palveni Connect 线路:它们按线路先把读取器建好,隧道的
// 端口却要等第一次用时才拿得到,所以这条线路放一个按需建的读取器,端口没变就一直复用建好的那个。
// 进程挂起后本机回环监听可能 `sodefunct` 失效(`ECONNREFUSED`):与 iOS/macOS 一致作废旧端口并重建重试一次。

protocol TVClosableDirectoryLister: TVDirectoryLister {
    func close() async
}

/// 隧道线路上的目录列举器。
actor TVPalveniConnectDirectoryLister: TVClosableDirectoryLister {
    nonisolated let usesStableProviderSongIdentity = false
    private let source: MusicSource
    private let candidate: SourceConnectionCandidate
    private let ports: any PalveniConnectPortProvider
    private let make: @Sendable (MusicSource) async -> (any TVDirectoryLister)?
    private var built: (port: UInt16?, lister: any TVDirectoryLister)?

    init(
        source: MusicSource,
        candidate: SourceConnectionCandidate,
        ports: any PalveniConnectPortProvider = PalveniConnectEndpointPool.shared,
        make: @escaping @Sendable (MusicSource) async -> (any TVDirectoryLister)?
    ) {
        self.source = source
        self.candidate = candidate
        self.ports = ports
        self.make = make
    }

    func close() async {
        let stale = built?.lister
        built = nil
        if let closable = stale as? any TVClosableDirectoryLister {
            await closable.close()
        }
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        let current = try await activeLister()
        do {
            return try await current.lister.list(path)
        } catch {
            guard await recoverDeadLoopbackIfNeeded(error, deadPort: current.port) else {
                throw error
            }
            let refreshed = try await activeLister()
            return try await refreshed.lister.list(path)
        }
    }

    private func activeLister() async throws -> (port: UInt16?, lister: any TVDirectoryLister) {
        let resolved = try await source.routedSource(for: candidate, palveniConnectPorts: ports)
        let resolvedPort = resolved.port.flatMap(UInt16.init(exactly:))
        if let built, built.port == resolvedPort { return built }
        if let stale = built?.lister as? any TVClosableDirectoryLister {
            await stale.close()
        }
        built = nil
        guard let lister = await make(resolved) else { throw TVScanError.connectFailed }
        let entry = (resolvedPort, lister)
        built = entry
        return entry
    }

    private func recoverDeadLoopbackIfNeeded(_ error: any Error, deadPort: UInt16?) async -> Bool {
        guard PalveniConnectLoopbackFailurePolicy.isDeadLoopbackListener(error),
              let binding = source.usablePalveniConnectBinding,
              let deadPort else { return false }
        await close()
        await ports.invalidateLoopbackPort(deadPort, for: binding)
        return true
    }
}

/// 隧道线路上的协议直连读取器(SMB、NFS、SFTP)。端口换了(重新登录)或挂起后监听失效时关掉旧的再建。
actor TVPalveniConnectByteReader: ByteRangeReader {
    private let source: MusicSource
    private let candidate: SourceConnectionCandidate
    private let ports: any PalveniConnectPortProvider
    private let make: @Sendable (MusicSource) -> (any ByteRangeReader)?
    private var built: (port: UInt16?, reader: any ByteRangeReader)?

    init(
        source: MusicSource,
        candidate: SourceConnectionCandidate,
        ports: any PalveniConnectPortProvider = PalveniConnectEndpointPool.shared,
        make: @escaping @Sendable (MusicSource) -> (any ByteRangeReader)?
    ) {
        self.source = source
        self.candidate = candidate
        self.ports = ports
        self.make = make
    }

    func contentLength() async throws -> Int64 {
        let current = try await activeReader()
        do {
            return try await current.reader.contentLength()
        } catch {
            guard await recoverDeadLoopbackIfNeeded(error, deadPort: current.port) else {
                throw error
            }
            return try await activeReader().reader.contentLength()
        }
    }

    func read(offset: Int64, length: Int64) async throws -> Data {
        let current = try await activeReader()
        do {
            return try await current.reader.read(offset: offset, length: length)
        } catch {
            guard await recoverDeadLoopbackIfNeeded(error, deadPort: current.port) else {
                throw error
            }
            return try await activeReader().reader.read(offset: offset, length: length)
        }
    }

    func close() async {
        let reader = built?.reader
        built = nil
        await reader?.close()
    }

    private func activeReader() async throws -> (port: UInt16?, reader: any ByteRangeReader) {
        let resolved = try await source.routedSource(for: candidate, palveniConnectPorts: ports)
        let resolvedPort = resolved.port.flatMap(UInt16.init(exactly:))
        if let built, built.port == resolvedPort { return built }
        if let stale = built?.reader { await stale.close() }
        built = nil
        guard let reader = make(resolved) else { throw TVRoutedByteRangeReaderError.noConnection }
        let entry = (resolvedPort, reader)
        built = entry
        return entry
    }

    private func recoverDeadLoopbackIfNeeded(_ error: any Error, deadPort: UInt16?) async -> Bool {
        guard PalveniConnectLoopbackFailurePolicy.isDeadLoopbackListener(error),
              let binding = source.usablePalveniConnectBinding,
              let deadPort else { return false }
        await close()
        await ports.invalidateLoopbackPort(deadPort, for: binding)
        return true
    }
}
#endif
