#if os(tvOS)
import Foundation
import PrimuseKit
import SMBKit

/// tvOS 直连 SMB：使用纯 Swift 6 `SMBKit` 持有持久 `SMBFileReader` 文件句柄与多信用流水线，按 byte range 喂给 `TVProtocolResourceLoader`。
/// 不经 iPhone 中继，无 `libsmb2` 全局链表竞争或释放阻塞。
actor SMBByteReader: ByteRangeReader {
    private let client: SMBClient
    private let shareName: String
    private let relativePath: String

    private var fileReader: SMBFileReader?
    private var cachedSize: Int64?

    private static let requestStallTimeout: TimeInterval = 20

    init?(
        source: MusicSource,
        filePath: String,
        credential cred: SourceCredential?,
        transportFactory: (@Sendable () -> any SMBTransport)? = nil
    ) {
        let host = (source.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }
        let port = source.port ?? 445
        guard let url = SMBURLPolicy.serverURL(connectHost: host, port: port) else { return nil }

        let user = NetworkCredentialPolicy.username(cred?.username ?? source.username ?? "")
        let pass = NetworkCredentialPolicy.password(cred?.password ?? "")
        let (share, rel) = Self.resolve(share: source.shareName ?? "", path: filePath)
        guard !share.isEmpty else { return nil }
        shareName = share
        relativePath = rel

        let config = SMBClientConfiguration(
            host: url.host ?? host,
            port: UInt16(clamping: url.port ?? port),
            credential: SMBCredential(username: user, password: pass)
        )
        client = SMBClient(configuration: config, transportFactory: transportFactory)
    }

    private func ensureOpenReader() async throws -> SMBFileReader {
        if let fileReader {
            return fileReader
        }
        let clientRef = client
        let share = shareName
        let rel = relativePath
        let opened = try await Self.awaitRequest { _ in
            try await clientRef.openReader(share: share, path: rel)
        }
        let size = await opened.fileSize
        guard size > 0 else {
            await opened.close()
            throw SMBReaderError.invalidContentLength(size)
        }
        fileReader = opened
        cachedSize = size
        return opened
    }

    func contentLength() async throws -> Int64 {
        if let cachedSize { return cachedSize }
        return try await runWithRetry {
            let reader = try await self.ensureOpenReader()
            let size = await reader.fileSize
            try Task.checkCancellation()
            self.cachedSize = size
            return size
        }
    }

    func read(offset: Int64, length: Int64) async throws -> Data {
        guard let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
            return Data()
        }
        let byteCount = Int(min(Int64(Int.max), end - offset))
        guard byteCount > 0 else { return Data() }

        return try await runWithRetry {
            let reader = try await self.ensureOpenReader()
            let data = try await Self.awaitRequest { activity in
                try await reader.read(offset: offset, length: byteCount) { _ in
                    activity.noteProgress()
                }
            }
            try Task.checkCancellation()
            return data
        }
    }

    func close() async {
        let reader = fileReader
        fileReader = nil
        if let reader {
            await reader.close()
        }
        await client.disconnect()
    }

    private func runWithRetry<T: Sendable>(
        _ operation: () async throws -> T
    ) async throws -> T {
        var completedReconnectAttempts = 0
        while true {
            do {
                try Task.checkCancellation()
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let nsError = error as NSError
                guard SMBConnectionRecoveryPolicy.shouldReconnect(
                    errorDomain: nsError.domain,
                    errorCode: nsError.code,
                    completedReconnectAttempts: completedReconnectAttempts
                ) else {
                    throw error
                }
                completedReconnectAttempts += 1
                await resetConnection()
            }
        }
    }

    private func resetConnection() async {
        let reader = fileReader
        fileReader = nil
        if let reader {
            await reader.close()
        }
        await client.disconnect()
    }

    private static func awaitRequest<T: Sendable>(
        _ operation: @escaping @Sendable (RemoteRequestDeadline.Activity) async throws -> T
    ) async throws -> T {
        try await RemoteRequestDeadline.run(stallTimeout: requestStallTimeout, operation: operation)
    }

    enum SMBReaderError: Error {
        case invalidConfig
        case invalidContentLength(Int64)
    }

    /// 把(配置的 share + 这首歌的 filePath)解析成(share 名, share 内相对路径)。
    /// 对齐 iOS `SMBSource.resolve`：配置了 share 则 filePath 视为 share 内路径(可能带 /share 前缀)；
    /// 未配置 share 则 filePath 第一段即 share 名。
    static func resolve(share rawShare: String, path rawPath: String) -> (share: String, relative: String) {
        let slashes = CharacterSet(charactersIn: "/")
        let share = rawShare.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: slashes)
        let p = normalize(rawPath)
        if !share.isEmpty {
            let root = "/" + share
            if p == root { return (share, "/") }
            if p.hasPrefix(root + "/") { return (share, String(p.dropFirst(root.count))) }
            return (share, p)
        }
        let comps = p.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = comps.first else { return ("", "/") }
        let rest = comps.dropFirst()
        return (first, rest.isEmpty ? "/" : "/" + rest.joined(separator: "/"))
    }

    static func normalize(_ path: String) -> String {
        let comps = path.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return comps.isEmpty ? "/" : "/" + comps.joined(separator: "/")
    }
}
#endif
