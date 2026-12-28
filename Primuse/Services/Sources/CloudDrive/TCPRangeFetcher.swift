import Foundation
import Network
import PrimuseKit
import Security

/// 用 `NWConnection` 走 TCP + HTTP/1.1 发 Range GET，从协议层绕开 HTTP/3(QUIC)。
///
/// 背景：iOS 的 `URLSession` 会对 OneDrive CDN(*.microsoftpersonalcontent.com)
/// 协商 HTTP/3。实测同一份代码、同一个文件：
///   - iOS  走 h3(QUIC)：每 1MB chunk 7~18s，约 100KB/s；
///   - macOS 走 h2(TCP) ：每 1MB chunk 0.3~0.8s，约 2MB/s。
/// OneDrive 的 QUIC 路径慢 20~30 倍，导致大文件逐 chunk 流式播放饿死(播 2 秒断)。
/// `URLSession` 无法可靠禁用 QUIC(Alt-Svc 缓存跨 session 共享，Apple DTS 确认无解)，
/// 所以这里直接用 `NWConnection`，TLS ALPN 只宣告 "http/1.1" —— 永远走 TCP，不给 QUIC 机会。
///
/// 连接复用：macOS 的 h2 之所以快，关键是**复用一条热连接**(TCP 慢启动只付一次)。
/// 早期实现每个 chunk 都 `Connection: close` 新建冷连接，吃满 TCP 慢启动，1MB 要 10~32s。
/// 现在改为**每个 host 维护一条 keep-alive 长连接、串行复用**：首 chunk 热身后，
/// 后续 chunk 在同一条已 ramp-up 的连接上跑，接近 macOS 的 ~2MB/s。
enum TCPRangeFetcher {
    enum FetchError: Error, LocalizedError {
        case badURL
        case connection(String)
        case timeout
        case http(HTTPResponseFailure)
        case malformedResponse

        var errorDescription: String? {
            switch self {
            case .badURL:
                return String(localized: "error_range_bad_url")
            case .connection(let message):
                return String(format: String(localized: "error_range_connection %@"), message)
            case .timeout:
                return String(localized: "error_range_timeout")
            case .http(let failure):
                return String(
                    format: String(localized: "error_range_http %@"),
                    String(failure.statusCode)
                )
            case .malformedResponse:
                return String(localized: "error_range_malformed_response")
            }
        }

        /// HTTP failures are not stale-connection errors. Preserve them for
        /// cooldown or signed-URL recovery instead of reconnecting and replaying.
        var isHTTPStatus: Bool {
            if case .http = self { return true }
            return false
        }
    }

    /// Parses the transport header before any response body is accumulated.
    /// A non-206 response preserves its cooldown and ends the Range transfer.
    static func parseResponseHead(_ headerData: Data, now: Date = Date()) throws -> (status: Int, contentLength: Int?, isChunked: Bool, headers: [String: String]) {
        guard let headerStr = String(data: headerData, encoding: .isoLatin1) ?? String(data: headerData, encoding: .utf8) else {
            throw TCPRangeFetcher.FetchError.malformedResponse
        }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw TCPRangeFetcher.FetchError.malformedResponse }
        // "HTTP/1.1 206 Partial Content"
        let statusParts = statusLine.split(separator: " ")
        guard statusParts.count >= 2, let status = Int(statusParts[1]), (100...599).contains(status) else {
            throw TCPRangeFetcher.FetchError.malformedResponse
        }
        var cl: Int? = nil
        var chunked = false
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                headers[String(line[..<colon])] = String(line[line.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
            }
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let v = line.drop(while: { $0 != ":" }).dropFirst()
                    .trimmingCharacters(in: .whitespaces)
                guard let parsedLength = Int(v), parsedLength >= 0 else {
                    throw TCPRangeFetcher.FetchError.malformedResponse
                }
                cl = parsedLength
            } else if lower.hasPrefix("transfer-encoding:") && lower.contains("chunked") {
                chunked = true
            }
        }
        guard status == 206 else {
            let response = HTTPURLResponse(url: URL(string: "https://range.invalid")!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            throw FetchError.http(HTTPResponseFailure(statusCode: status,
                retryAfter: HTTPResponseFailure.retryDelay(from: response, now: now)))
        }
        return (status, cl, chunked, headers)
    }

    /// 语义同 `CloudDriveHelper.rangeRequest`：返回文件 `[offset, offset+length)` 区间的字节。
    /// - 206：响应体即该 slice，直接返回。
    /// - 200：服务端忽略 Range，收到头后立即中止，交由上层流式回退。
    ///
    /// 每个 host 最多 `TCPHostEndpoint.defaultMaxConnections` 条 keep-alive 长连接；一条连接同时只服务一个
    /// 请求，多出来的排队。
    static func fetch(
        url: URL,
        offset: Int64,
        length: Int64,
        userAgent: String?,
        timeoutSeconds: TimeInterval,
        priority: RequestExecutor.Priority = .normal
    ) async throws -> Data {
        guard let host = url.host else { throw FetchError.badURL }
        let rawPort = UInt16(exactly: url.port ?? 443) ?? 443
        let port = NWEndpoint.Port(rawValue: rawPort) ?? 443
        let endpoint = await TCPConnectionPool.shared.endpoint(host: host, port: port)
        return try await endpoint.fetch(
            url: url, offset: offset, length: length,
            userAgent: userAgent, timeoutSeconds: timeoutSeconds,
            priority: priority
        )
    }
}

/// 全局连接池：每个 `host:port` 对应一个 `TCPHostEndpoint`(各自持有几条长连接)。
private actor TCPConnectionPool {
    static let shared = TCPConnectionPool()
    private var endpoints: [String: TCPHostEndpoint] = [:]

    func endpoint(host: String, port: NWEndpoint.Port) -> TCPHostEndpoint {
        let key = "\(host):\(port.rawValue)"
        if let existing = endpoints[key] { return existing }
        let created = TCPHostEndpoint(host: host, port: port)
        endpoints[key] = created
        return created
    }
}

/// Bounded keep-alive connection slot pool per host.
///
/// Allows up to `maxConnections` concurrent HTTP/1.1 requests in flight (each on
/// its own exclusive keep-alive connection so request/response framing never
/// interleaves) while queuing additional callers in priority order and reusing warm connections LIFO.
actor TCPBoundedConnectionPool<Connection: Sendable> {
    private struct Waiter {
        let id: UUID
        let priority: RequestExecutor.Priority
        let sequence: UInt64
        let continuation: CheckedContinuation<Connection?, Error>
    }

    let maxConnections: Int
    private var idleConnections: [Connection] = []
    private var activeCount = 0
    private var waiters: [Waiter] = []
    private var nextWaiterSequence: UInt64 = 0

    init(maxConnections: Int) {
        self.maxConnections = max(1, maxConnections)
    }

    var currentActiveCount: Int { activeCount }
    var currentIdleCount: Int { idleConnections.count }

    func acquire(
        priority: RequestExecutor.Priority = .normal,
        isAlive: @Sendable (Connection) -> Bool
    ) async throws -> Connection? {
        try Task.checkCancellation()
        if let warm = popLiveIdle(isAlive: isAlive) {
            activeCount += 1
            return warm
        }
        if activeCount < maxConnections {
            activeCount += 1
            return nil
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let sequence = nextWaiterSequence
            nextWaiterSequence &+= 1
            return try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(
                    id: id,
                    priority: priority,
                    sequence: sequence,
                    continuation: continuation
                ))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release(_ connection: Connection?, isAlive: @Sendable (Connection) -> Bool) {
        let reusable = connection.flatMap { isAlive($0) ? $0 : nil }
        if !waiters.isEmpty {
            var bestIndex = 0
            for index in 1..<waiters.count {
                let candidate = waiters[index]
                let best = waiters[bestIndex]
                if candidate.priority > best.priority
                    || (candidate.priority == best.priority && candidate.sequence < best.sequence) {
                    bestIndex = index
                }
            }
            waiters.remove(at: bestIndex).continuation.resume(returning: reusable)
            return
        }
        activeCount = max(0, activeCount - 1)
        if let reusable, idleConnections.count < maxConnections {
            idleConnections.append(reusable)
        }
    }

    private func popLiveIdle(isAlive: (Connection) -> Bool) -> Connection? {
        while let candidate = idleConnections.popLast() {
            if isAlive(candidate) { return candidate }
        }
        return nil
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// 一个 host 的有界长连接池管理者（默认最多 3 条并发 keep-alive 连接，避免播放与后台
/// 回填在单条 TCP 套接字上队头阻塞）。每条连接在被借出期间只服务一个完整请求/响应，
/// 不做 HTTP/1.1 pipelining，借还经 `TCPBoundedConnectionPool` 保证安全。
private actor TCPHostEndpoint {
    static let defaultMaxConnections = 3

    private let host: String
    private let port: NWEndpoint.Port
    private let pool: TCPBoundedConnectionPool<PooledConnection>

    init(host: String, port: NWEndpoint.Port, maxConnections: Int = defaultMaxConnections) {
        self.host = host
        self.port = port
        self.pool = TCPBoundedConnectionPool(maxConnections: maxConnections)
    }

    func fetch(
        url: URL,
        offset: Int64,
        length: Int64,
        userAgent: String?,
        timeoutSeconds: TimeInterval,
        priority: RequestExecutor.Priority = .normal
    ) async throws -> Data {
        let leased = try await pool.acquire(priority: priority) { !$0.isDead }
        var released = false
        func finish(_ reusable: PooledConnection?) async {
            guard !released else { return }
            released = true
            await pool.release(reusable) { !$0.isDead }
        }

        // 优先复用既有活连接。复用失败(连接级错误，含 keep-alive 空闲被服务端关闭)→
        // 丢弃后用新连接重试一次，对上层透明。HTTP 状态错误在头部解析后直接上抛、不重试。
        if let existing = leased, !existing.isDead {
            do {
                let data = try await runRequest(
                    on: existing, connectFirst: false,
                    url: url, offset: offset, length: length,
                    userAgent: userAgent, timeoutSeconds: timeoutSeconds
                )
                await finish(existing)
                return data
            } catch let e as TCPRangeFetcher.FetchError where e.isHTTPStatus {
                existing.cancel()
                await finish(nil)
                throw e
            } catch {
                existing.cancel()
                // 任务被取消(如 seek 时上层放弃该 chunk):不重试,直接上抛。
                if Task.isCancelled {
                    await finish(nil)
                    throw error
                }
                plog("🔌 TCP reused conn broken(\(error.localizedDescription)) → rebuild host=\(host)")
                // 落到下面用新连接重试，沿用当前借出的槽位。
            }
        }

        do {
            try Task.checkCancellation()
        } catch {
            await finish(nil)
            throw error
        }

        let fresh = PooledConnection(host: host, port: port)
        do {
            let data = try await runRequest(
                on: fresh, connectFirst: true,
                url: url, offset: offset, length: length,
                userAgent: userAgent, timeoutSeconds: timeoutSeconds
            )
            await finish(fresh)
            return data
        } catch let e as TCPRangeFetcher.FetchError where e.isHTTPStatus {
            fresh.cancel()
            await finish(nil)
            throw e
        } catch {
            fresh.cancel()
            await finish(nil)
            throw error
        }
    }

    /// 在一条连接上跑「(按需握手)→发请求→收完整响应」，整段带超时。
    /// 超时即取消该连接(状态已不确定，必须重建)，让挂起的收发回调以 cancelled 退出。
    private func runRequest(
        on pooled: PooledConnection,
        connectFirst: Bool,
        url: URL,
        offset: Int64,
        length: Int64,
        userAgent: String?,
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        let host = self.host
        // 任务被取消(如 seek)→ cancel 连接，唤醒挂在 continuation 上的收发子任务；
        // 否则 withThrowingTaskGroup 退出前要等所有子任务，收包子任务无人唤醒会永久挂起。
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    if connectFirst { try await pooled.connect() }
                    return try await pooled.request(
                        url: url, host: host, offset: offset,
                        length: length, userAgent: userAgent
                    )
                }
                group.addTask {
                    let nanoseconds = (max(0.1, timeoutSeconds) * 1_000_000_000)
                        .finiteUInt64(or: 100_000_000)
                    try await Task.sleep(nanoseconds: nanoseconds)
                    pooled.cancel()  // 取消连接，唤醒上面挂起的握手/收发 continuation。
                    throw TCPRangeFetcher.FetchError.timeout
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else {
                    throw TCPRangeFetcher.FetchError.malformedResponse
                }
                return result
            }
        } onCancel: {
            pooled.cancel()
        }
    }
}

/// 一条具体的 keep-alive 长连接。`@unchecked Sendable`：内部可变状态(死亡标记、ready
/// continuation、跨响应残留字节)全部由 `lock` 保护；同一时刻只有一个请求在用它(由
/// `TCPHostEndpoint` 的互斥锁保证)，body 收取天然串行。
private final class PooledConnection: @unchecked Sendable {
    let conn: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var _dead = false

    // connect() 的 ready 握手 continuation；用「读出即清空」保证只 resume 一次。
    private var readyCont: CheckedContinuation<Void, Error>?

    // 上一个响应读过头、属于「下一个响应」的残留字节(keep-alive 下正常为空，仅作防御)。
    private var leftover = Data()

    init(host: String, port: NWEndpoint.Port) {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        // 只宣告 http/1.1：不给 h2/h3 —— 强制 TCP + HTTP/1.1，从 ALPN 层杜绝 QUIC。
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let params = NWParameters(tls: tls)
        self.conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        self.queue = DispatchQueue(label: "primuse.tcp.range")
    }

    var isDead: Bool {
        lock.lock(); defer { lock.unlock() }
        return _dead
    }

    private func markDead() {
        lock.lock(); _dead = true; lock.unlock()
    }

    func cancel() {
        markDead()
        conn.cancel()
    }

    /// 建连并等到 `.ready`。整条连接生命周期共用一个 stateUpdateHandler：握手期 resume
    /// ready continuation；之后任何 failed/cancelled/waiting 只标记死亡(下次复用前
    /// `isDead` 检查会跳过它)。`connect()` 对每个 PooledConnection 只调用一次。
    func connect() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.lock()
            readyCont = cont
            lock.unlock()

            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.resolveReady(nil)
                case .failed(let err):
                    self.markDead()
                    self.resolveReady(err)
                case .cancelled:
                    self.markDead()
                    self.resolveReady(TCPRangeFetcher.FetchError.connection("cancelled"))
                case .waiting(let err):
                    // 无网络/被拒：不无限等，直接失败让上层兜底。
                    self.markDead()
                    self.resolveReady(err)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    /// 读出并清空 readyCont，保证 ready continuation 只 resume 一次(状态机会多次回调)。
    private func resolveReady(_ error: Error?) {
        lock.lock()
        let cont = readyCont
        readyCont = nil
        lock.unlock()
        guard let cont else { return }
        if let error { cont.resume(throwing: error) } else { cont.resume() }
    }

    /// 发一个 Range 请求并读取**整个**响应；连接保持打开供下次复用。
    func request(
        url: URL, host: String,
        offset: Int64, length: Int64, userAgent: String?
    ) async throws -> Data {
        // 用 percent-encoded 的 path/query 原样拼请求行：`URL.path`/`URL.query` 返回的是
        // 解码后的字符串，含 %20、中文等需编码字符的直链会发出非法报文或与服务端按编码后
        // URL 计算的签名不符而 403。
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let encodedPath = comps?.percentEncodedPath ?? url.path
        var path = encodedPath.isEmpty ? "/" : encodedPath
        if let q = comps?.percentEncodedQuery ?? url.query, !q.isEmpty { path += "?" + q }
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            throw TCPRangeFetcher.FetchError.malformedResponse
        }
        var head = "GET \(path) HTTP/1.1\r\n"
        head += "Host: \(host)\r\n"
        head += "Range: \(rangeHeader)\r\n"
        if let ua = userAgent { head += "User-Agent: \(ua)\r\n" }
        head += "Accept: */*\r\n"
        head += "Accept-Encoding: identity\r\n"
        head += "Connection: keep-alive\r\n"
        head += "\r\n"

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(head.utf8), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }

        let (status, body) = try await receiveResponse()

        switch status {
        case 206:
            return body
        case 200:
            throw TCPRangeFetcher.FetchError.http(HTTPResponseFailure(statusCode: 200))
        default:
            throw TCPRangeFetcher.FetchError.http(HTTPResponseFailure(statusCode: status))
        }
    }

    // MARK: - 响应读取(keep-alive 必须精确按帧读，留下干净的连接给下一个请求)

    /// 读满一个完整 HTTP/1.1 响应。优先按 Content-Length 精确收满(读到 body 末尾即停，
    /// 多余字节作为下个响应的 leftover 暂存)；transfer-encoding: chunked 则读到结束块。
    /// 二者皆无(until-close 帧)时只能读到 EOF 并标记连接不可复用。
    private func receiveResponse() async throws -> (Int, Data) {
        let headerSep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var raw = takeLeftover()
        var headerEnd: Int? = nil      // body 起始下标(\r\n\r\n 之后)
        var contentLength: Int? = nil
        var isChunked = false
        var status: Int? = nil

        while true {
            let (chunk, isComplete) = try await receiveOnce()
            if let chunk, !chunk.isEmpty {
                raw.append(chunk)
                TrustedHTTPTransport.DownloadProgress.observer?(chunk.count)
            }

            if headerEnd == nil, let r = raw.range(of: headerSep) {
                headerEnd = r.upperBound
                let headerData = raw.subdata(in: raw.startIndex..<r.lowerBound)
                do {
                    let parsed = try TCPRangeFetcher.parseResponseHead(headerData)
                    status = parsed.status
                    contentLength = parsed.contentLength
                    isChunked = parsed.isChunked
                } catch {
                    // Error pages and ignored Range responses can be arbitrarily
                    // large. Preserve the failure, then discard this connection.
                    conn.cancel()
                    markDead()
                    throw error
                }
            }

            // 收齐则立即返回(不能再 receiveOnce，否则会等一个永不到来的字节)。
            if let he = headerEnd, let sc = status {
                if isChunked {
                    if let bodyEnd = chunkedBodyEnd(raw, from: he) {
                        let body = Self.dechunk(raw.subdata(in: he..<bodyEnd))
                        stashLeftover(raw.subdata(in: bodyEnd..<raw.endIndex))
                        return (sc, body)
                    }
                } else if let cl = contentLength {
                    if raw.count - he >= cl {
                        let bodyEnd = he + cl
                        let body = raw.subdata(in: he..<bodyEnd)
                        stashLeftover(raw.subdata(in: bodyEnd..<raw.endIndex))
                        return (sc, body)
                    }
                }
            }

            if isComplete {
                // 服务端关闭了连接：标记死亡(不可复用)，尽力给出已有 body。
                markDead()
                guard let he = headerEnd, let sc = status else {
                    throw TCPRangeFetcher.FetchError.malformedResponse
                }
                if isChunked {
                    return (sc, Self.dechunk(raw.subdata(in: he..<raw.endIndex)))
                }
                if let cl = contentLength, raw.count - he < cl {
                    // Content-Length 未读满就 EOF：body 被截断，按连接错误处理。
                    throw TCPRangeFetcher.FetchError.connection("truncated body \(raw.count - he)/\(cl)")
                }
                // until-close 帧：EOF 即完整。
                return (sc, raw.subdata(in: he..<raw.endIndex))
            }
        }
    }

    private func receiveOnce() async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data?, Bool), Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                cont.resume(returning: (data.map { Data($0) }, isComplete))
            }
        }
    }

    private func takeLeftover() -> Data {
        lock.lock(); defer { lock.unlock() }
        let l = leftover
        leftover = Data()
        return l
    }

    private func stashLeftover(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        leftover = d
    }

    // MARK: - HTTP/1.1 解析

    /// 在 chunked body 里找结束位置(终止块 `0\r\n...\r\n\r\n` 之后)；未收全返回 nil。
    private func chunkedBodyEnd(_ data: Data, from start: Int) -> Int? {
        var i = start
        let crlf = Data([0x0D, 0x0A])
        let dblCrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while i < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: i..<data.endIndex) else { return nil }
            let sizeLine = data.subdata(in: i..<lineEnd.lowerBound)
            guard let sizeStr = String(data: sizeLine, encoding: .ascii)?
                .split(separator: ";").first.map(String.init),
                  let size = Int(sizeStr.trimmingCharacters(in: .whitespaces), radix: 16),
                  size >= 0 else { return nil }
            if size == 0 {
                // 终止块：到最终空行(可能带 trailer)为止。
                if let term = data.range(of: dblCrlf, in: i..<data.endIndex) {
                    return term.upperBound
                }
                return nil
            }
            let chunkStart = lineEnd.upperBound
            guard let chunkEnd = data.index(chunkStart, offsetBy: size, limitedBy: data.endIndex),
                  chunkEnd <= data.endIndex,
                  data.distance(from: chunkStart, to: chunkEnd) == size else { return nil }
            // 跳过 chunk 数据后的 \r\n
            guard let next = data.index(chunkEnd, offsetBy: 2, limitedBy: data.endIndex) else { return nil }
            i = next
        }
        return nil
    }

    /// 解 HTTP/1.1 chunked transfer-encoding。
    private static func dechunk(_ data: Data) -> Data {
        var out = Data()
        var i = data.startIndex
        let crlf = Data([0x0D, 0x0A])
        while i < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: i..<data.endIndex) else { break }
            let sizeLine = data.subdata(in: i..<lineEnd.lowerBound)
            guard let sizeStr = String(data: sizeLine, encoding: .ascii)?
                .split(separator: ";").first.map(String.init),
                  let size = Int(sizeStr.trimmingCharacters(in: .whitespaces), radix: 16),
                  size >= 0 else { break }
            if size == 0 { break }
            let chunkStart = lineEnd.upperBound
            let chunkEnd = data.index(chunkStart, offsetBy: size, limitedBy: data.endIndex) ?? data.endIndex
            out.append(data.subdata(in: chunkStart..<chunkEnd))
            // 跳过 chunk 后的 \r\n
            i = data.index(chunkEnd, offsetBy: 2, limitedBy: data.endIndex) ?? data.endIndex
        }
        return out
    }
}
