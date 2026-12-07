#if os(tvOS)
import Foundation
import PrimuseKit

// Apple TV 的几个路由器(列目录、协议直连读字节)里的 Palveni Connect 线路:它们按线路先把读取器建好,隧道的
// 端口却要等第一次用时才拿得到,所以这条线路放一个按需建的读取器,端口没变就一直复用建好的那个。

/// 隧道线路上的目录列举器。
actor TVPalveniConnectDirectoryLister: TVDirectoryLister {
    nonisolated let usesStableProviderSongIdentity = false
    private let source: MusicSource
    private let candidate: SourceConnectionCandidate
    private let make: @Sendable (MusicSource) async -> (any TVDirectoryLister)?
    private var built: (port: Int?, lister: any TVDirectoryLister)?

    init(
        source: MusicSource,
        candidate: SourceConnectionCandidate,
        make: @escaping @Sendable (MusicSource) async -> (any TVDirectoryLister)?
    ) {
        self.source = source
        self.candidate = candidate
        self.make = make
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        let resolved = try await source.routedSource(
            for: candidate, palveniConnectPorts: PalveniConnectEndpointPool.shared
        )
        if let built, built.port == resolved.port { return try await built.lister.list(path) }
        guard let lister = await make(resolved) else { throw TVScanError.connectFailed }
        built = (resolved.port, lister)
        return try await lister.list(path)
    }
}

/// 隧道线路上的协议直连读取器(SMB、NFS、SFTP)。端口换了(重新登录)时关掉旧的再建。
actor TVPalveniConnectByteReader: ByteRangeReader {
    private let source: MusicSource
    private let candidate: SourceConnectionCandidate
    private let make: @Sendable (MusicSource) -> (any ByteRangeReader)?
    private var built: (port: Int?, reader: any ByteRangeReader)?

    init(
        source: MusicSource,
        candidate: SourceConnectionCandidate,
        make: @escaping @Sendable (MusicSource) -> (any ByteRangeReader)?
    ) {
        self.source = source
        self.candidate = candidate
        self.make = make
    }

    func contentLength() async throws -> Int64 {
        try await reader().contentLength()
    }

    func read(offset: Int64, length: Int64) async throws -> Data {
        try await reader().read(offset: offset, length: length)
    }

    func close() async {
        let reader = built?.reader
        built = nil
        await reader?.close()
    }

    private func reader() async throws -> any ByteRangeReader {
        let resolved = try await source.routedSource(
            for: candidate, palveniConnectPorts: PalveniConnectEndpointPool.shared
        )
        if let built, built.port == resolved.port { return built.reader }
        if let stale = built?.reader { await stale.close() }
        guard let reader = make(resolved) else { throw TVRoutedByteRangeReaderError.noConnection }
        built = (resolved.port, reader)
        return reader
    }
}
#endif
