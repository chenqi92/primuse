#if os(tvOS)
import AVFoundation
import Foundation
import PrimuseKit
import UniformTypeIdentifiers

/// Playback, lyrics, and resolver sessions share the same endpoint-scoped
/// tvOS trust policy from PrimuseKit.
enum TVServerTrust {
    static func disposition(
        for challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await TVServerTrustPolicy.disposition(for: challenge)
    }
}

/// 带规范禁用的 127 号元数据块的 FLAC,AVPlayer 会整首拒绝打开(手机和 Mac 走 libFLAC 不受影响)。
/// HTTP 与协议直连两个 loader 都在把字节交给 AVPlayer 前过一遍这个修补。
enum TVFLACStreamRepair {
    static func make(fileExtension: String?) -> FLACForbiddenBlockRepair? {
        guard fileExtension?.lowercased() == AudioFormat.flac.rawValue else { return nil }
        return FLACForbiddenBlockRepair { offset in
            plog("📺 FLAC metadata block type 127 at \(offset) retagged as padding")
        }
    }
}

/// 让 AVPlayer 播放"需要自定义 HTTP 头(UA / Bearer)"的流(百度网盘 / 115 / Google Drive)。
///
/// 做法:把真实 https URL 换成自定义 scheme,AVPlayer 便把加载请求交给本 delegate;
/// 我们带上自定义头、按 AVPlayer 请求的字节范围去真实 URL 拉数据再回填,支持 Range 与 seek。
final class TVStreamResourceLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let scheme = "primusehdr"

    private let quotaRegistry: RequestQuotaRegistry
    private let playbackQuota: RequestQuota?
    private let sessionConfiguration: URLSessionConfiguration?
    private let realURL: URL
    private let headers: [String: String]
    private let explicitContentType: String?   // 已知文件格式推得的 UTType id(覆盖服务器误报的 octet-stream)
    private let enforcesFnMusicRangeResponses: Bool
    private let isLiveStream: Bool
    /// Head/tail bytes prefetched while the previous song played; requests
    /// they cover are answered without touching the network.
    private let seed: TVPlaybackSeed?
    /// 流所属的源。收到它的音频字节就报给 `StreamResolverRegistry.recordTransfer`:
    /// 字节能到说明线路是通的,下一首从这个源起播不必再先做连接检查。
    private let transferSourceID: String?
    /// FLAC 里规范禁用的 127 号元数据块会让 AVPlayer 整首拒绝打开,交出去之前把块头改成填充块。
    private let flacRepair: FLACForbiddenBlockRepair?
    /// 上次报告的时刻(systemUptime)。证据管 45 秒,每隔几秒报一次就够,不必每个请求都报。
    private var lastTransferReport: TimeInterval?
    private static let transferReportInterval: TimeInterval = 5
    /// 首次发请求时才建 session;deinit 只收尾已建好的那个。
    /// 不能用 lazy:没发过请求就被释放的 loader 在 deinit 里读 lazy 会现场建 session,
    /// proxy 对正在析构的 self 建弱引用直接闪退(objc_initWeak)。
    private var sessionStorage: URLSession?
    private var session: URLSession {
        if let sessionStorage { return sessionStorage }
        let session = makeSession()
        sessionStorage = session
        return session
    }
    private func makeSession() -> URLSession {
        let cfg = sessionConfiguration ?? URLSessionConfiguration.default
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = min(
            cfg.timeoutIntervalForRequest > 0 ? cfg.timeoutIntervalForRequest : 60,
            TVStreamChunkRetryPolicy.requestTimeout
        )
        cfg.timeoutIntervalForResource = 600
        // delegate 用弱持有 loader 的轻量转发对象,打破 loader ↔ session 强引用环:
        // URLSession 对 delegate 是强引用,若直接传 self,session 永远不释放,loader 亦
        // 随之泄漏(连同其线程 / 缓存 / 连接)。换曲时 TVAudioEngine 只替换 resourceLoader
        // 强引用,有了弱环 loader 便能正常析构,deinit 再 invalidate session 收尾。
        return URLSession(configuration: cfg, delegate: SessionDelegateProxy(self), delegateQueue: nil)
    }
    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: URLSessionDataTask] = [:]
    private var plainHTTPTasks: [ObjectIdentifier: PlainHTTPTaskBox] = [:]
    private var taskToRequestID: [Int: ObjectIdentifier] = [:]
    private var contexts: [Int: LoadingContext] = [:]
    private var knownTotalLength: Int64?
    private var knownByteRangeSupport: Bool?

    private struct WeakLoader: @unchecked Sendable {
        weak var value: TVStreamResourceLoader?
    }

    private final class PlainHTTPTaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var isCancelled = false
        private var isFinished = false

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isCancelled || isFinished
        }

        func install(_ task: Task<Void, Never>) {
            lock.lock()
            if isCancelled || isFinished {
                lock.unlock()
                task.cancel()
            } else {
                self.task = task
                lock.unlock()
            }
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let task = task
            self.task = nil
            lock.unlock()
            task?.cancel()
        }

        func finish() {
            lock.lock()
            isFinished = true
            task = nil
            lock.unlock()
        }
    }

    /// Bridges delegate completion into the quota operation, including cancellation
    /// before the suspended data task has installed its continuation.
    private final class StreamResult: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Void, Error>?
        private var continuation: CheckedContinuation<Void, Error>?

        func wait(start: () -> Void) async throws {
            try await withCheckedThrowingContinuation { next in
                let completed: Result<Void, Error>? = lock.withLock {
                    if let result { return result }
                    continuation = next
                    return nil
                }
                if let completed { next.resume(with: completed) }
                else { start() }
            }
        }
        func finish(_ value: Result<Void, Error>) {
            let next = lock.withLock {
                guard result == nil else { return nil as CheckedContinuation<Void, Error>? }
                result = value
                defer { continuation = nil }
                return continuation
            }
            next?.resume(with: value)
        }
    }

    private final class LoadingContext: @unchecked Sendable {
        let streamResult = StreamResult()
        let loadingRequest: AVAssetResourceLoadingRequest
        let offset: Int64
        let length: Int64
        let isInfoRequest: Bool
        let fillsContentInfo: Bool
        var byteCount: Int64 = 0
        var expectedByteCount: Int64?
        var terminalErrorReported = false
        var loggedFirstData: Bool
        var didRedirectCrossOrigin = false
        /// 2xx 响应:它带来的才是音频字节(416 之类只有空正文)。
        var isSuccessfulResponse = false

        init(loadingRequest: AVAssetResourceLoadingRequest, offset: Int64, length: Int64,
             isInfoRequest: Bool, fillsContentInfo: Bool, loggedFirstData: Bool = false) {
            self.loadingRequest = loadingRequest; self.offset = offset; self.length = length
            self.isInfoRequest = isInfoRequest; self.fillsContentInfo = fillsContentInfo
            self.loggedFirstData = loggedFirstData
        }
    }

    /// session delegate 转发对象:弱持有 loader,打破 loader ↔ session 强引用环。
    /// session 强引用本对象,本对象弱引用 loader——loader 因此可随 TVAudioEngine 换曲正常析构。
    private final class SessionDelegateProxy: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        weak var owner: TVStreamResourceLoader?
        init(_ owner: TVStreamResourceLoader) { self.owner = owner }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let owner else { completionHandler(.cancel); return }
            owner.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            owner?.urlSession(session, dataTask: dataTask, didReceive: data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.urlSession(session, task: task, didCompleteWithError: error)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let owner else {
                completionHandler(nil)
                return
            }
            owner.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: request,
                completionHandler: completionHandler
            )
        }

        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            // loader 已析构也要给出 TLS 处置,否则握手挂起;沿用同一信任策略。
            await TVServerTrust.disposition(for: challenge)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            await TVServerTrust.disposition(for: challenge)
        }
    }

    #if DEBUG
    func makeSessionDelegateForTesting() -> any URLSessionTaskDelegate {
        SessionDelegateProxy(self)
    }
    #endif

    init(
        realURL: URL,
        headers: [String: String],
        fileExtension: String? = nil,
        isLiveStream: Bool = false,
        seed: TVPlaybackSeed? = nil,
        transferSourceID: String? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil,
        quotaRegistry: RequestQuotaRegistry = .shared
    ) {
        self.quotaRegistry = quotaRegistry
        self.playbackQuota = RequestQuota(service: .mediaPlayback, url: realURL,
            account: transferSourceID.map { .init(stableID: $0) } ?? .anonymous)
        self.sessionConfiguration = sessionConfiguration
        self.realURL = realURL
        self.headers = headers
        self.explicitContentType = fileExtension.flatMap { UTType(filenameExtension: $0)?.identifier }
        self.isLiveStream = isLiveStream
        self.seed = isLiveStream ? nil : seed
        self.knownTotalLength = isLiveStream ? nil : seed?.totalLength
        self.knownByteRangeSupport = (!isLiveStream && seed != nil) ? true : nil
        self.transferSourceID = isLiveStream ? nil : transferSourceID
        self.flacRepair = isLiveStream ? nil : TVFLACStreamRepair.make(fileExtension: fileExtension)
        let fnMusicStreamPath = "\(FnMusicAPIProtocol.apiPath)/track/stream"
        self.enforcesFnMusicRangeResponses = headers[FnMusicAPIProtocol.authxHeaderField] != nil
            && FnMusicAPIProtocol.authxPath(for: realURL) == fnMusicStreamPath
        super.init()
    }

    deinit {
        // session 由弱持有 loader 的 proxy 当 delegate,loader 析构后 proxy 不再回调进来;
        // 这里主动 invalidate 释放 session 自身的线程 / 连接 / 缓存,并取消遗留 task。
        sessionStorage?.invalidateAndCancel()
        plainHTTPTasks.values.forEach { $0.cancel() }
    }

    /// 把真实 URL 换成自定义 scheme 给 AVURLAsset 用。
    static func maskedURL(from real: URL) -> URL? {
        guard var comp = URLComponents(url: real, resolvingAgainstBaseURL: false) else { return nil }
        comp.scheme = scheme
        return comp.url
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        var offset: Int64
        var length: Int64           // <=0 表示开放式 Range(读到资源末尾)
        if isLiveStream {
            // Continuous radio responses generally have no stable byte length
            // and may not implement Range at all.
            offset = 0
            length = -1
        } else if let dataReq = loadingRequest.dataRequest {
            guard dataReq.requestedOffset >= 0 else {
                loadingRequest.finishLoading(
                    with: rangeResponseError(PMString("ext.tv.error.range.invalidRequest"))
                )
                return false
            }
            let requestedStart = dataReq.requestedOffset
            let current = dataReq.currentOffset > 0 ? dataReq.currentOffset : requestedStart
            offset = max(0, current)
            if dataReq.requestsAllDataToEndOfResource {
                length = -1
            } else {
                guard dataReq.requestedLength > 0 else {
                    loadingRequest.finishLoading(
                        with: rangeResponseError(PMString("ext.tv.error.range.invalidRequest"))
                    )
                    return false
                }
                let requestedLength = Int64(dataReq.requestedLength)
                if let requestedEnd = SafeByteRange.exclusiveEnd(
                    offset: requestedStart,
                    length: requestedLength
                ), requestedEnd > offset {
                    length = requestedEnd - offset
                } else {
                    loadingRequest.finishLoading(
                        with: rangeResponseError(PMString("ext.tv.error.range.invalidRequest"))
                    )
                    return false
                }
            }
        } else {
            offset = 0
            length = 2   // 仅取内容信息时拉头两字节即可拿到 Content-Range/Type
        }
        if let seed, answerFromSeed(loadingRequest, seed: seed, offset: &offset, length: &length) {
            return true
        }
        guard let quota = playbackQuota else {
            loadingRequest.finishLoading(with: URLError(.badURL))
            return false
        }
        let id = ObjectIdentifier(loadingRequest)
        let isInfoReq = loadingRequest.contentInformationRequest != nil && loadingRequest.dataRequest == nil
        let box = PlainHTTPTaskBox()
        lock.lock()
        plainHTTPTasks[id] = box
        lock.unlock()
        let weakSelf = WeakLoader(value: self)
        let isLive = isLiveStream
        let quotaRegistry = self.quotaRegistry
        box.install(Task {
            await Self.serve(
                weakLoader: weakSelf,
                requestID: id,
                loadingRequest: loadingRequest,
                initialOffset: offset,
                requestedLength: length,
                isInfoRequest: isInfoReq,
                isLiveStream: isLive,
                quota: quota,
                quotaRegistry: quotaRegistry,
                box: box
            )
        })
        return true
    }

    private func makeRangeRequest(offset: Int64, length: Int64) -> URLRequest? {
        var req = URLRequest(url: realURL)
        for (key, value) in headers { req.setValue(value, forHTTPHeaderField: key) }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if isLiveStream {
            req.setValue(nil, forHTTPHeaderField: "Range")
        } else if length <= 0 {
            req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        } else if let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) {
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        } else {
            return nil
        }
        if enforcesFnMusicRangeResponses {
            FnMusicAPIProtocol.applyAuthx(to: &req)
        }
        return req
    }

    /// Runs without holding a strong reference to `TVStreamResourceLoader` across
    /// suspension points so releasing an asset/loader cancels in-flight sockets
    /// immediately via `deinit`.
    private static func serve(
        weakLoader: WeakLoader,
        requestID: ObjectIdentifier,
        loadingRequest: AVAssetResourceLoadingRequest,
        initialOffset: Int64,
        requestedLength: Int64,
        isInfoRequest: Bool,
        isLiveStream: Bool,
        quota: RequestQuota,
        quotaRegistry: RequestQuotaRegistry,
        box: PlainHTTPTaskBox
    ) async {
        defer { weakLoader.value?.removePlainHTTPTask(requestID: requestID, box: box) }
        var cursor = initialOffset
        var loggedFirstData = false
        var filledContentInfo = false
        do {
            while !Task.isCancelled, !box.isStopped, !loadingRequest.isCancelled {
                let state: (total: Int64?, ranges: Bool?)? = {
                    guard let loader = weakLoader.value else { return nil }
                    return loader.knownRangeState()
                }()
                guard let state else { return }
                guard let step = TVStreamChunkWindowPolicy.nextStep(
                    cursor: cursor,
                    initialOffset: initialOffset,
                    requestedLength: requestedLength,
                    knownTotalLength: state.total,
                    supportsByteRanges: state.ranges,
                    isInfoRequest: isInfoRequest,
                    isLiveStream: isLiveStream
                ) else { break }

                var attempt = 0
                retryLoop: while true {
                    try Task.checkCancellation()
                    guard !box.isStopped, !loadingRequest.isCancelled else { return }
                    let attemptOffset = cursor
                    let attemptLength: Int64
                    switch step {
                    case .liveStream:
                        attemptLength = -1
                    case .singleRequest(_, let len):
                        if len > 0 {
                            guard let end = SafeByteRange.exclusiveEnd(offset: initialOffset, length: len),
                                  end > attemptOffset else {
                                loadingRequest.finishLoading()
                                return
                            }
                            attemptLength = end - attemptOffset
                        } else {
                            attemptLength = -1
                        }
                    case .boundedChunk(_, _, let endExclusive):
                        guard attemptOffset < endExclusive else { break retryLoop }
                        let limit = (attemptOffset == 0 && requestedLength <= 0)
                            ? TVStreamChunkWindowPolicy.initialHeaderChunkBytes
                            : TVStreamChunkWindowPolicy.streamingChunkBytes
                        attemptLength = min(limit, endExclusive - attemptOffset)
                    }

                    let context = LoadingContext(
                        loadingRequest: loadingRequest,
                        offset: attemptOffset,
                        length: attemptLength,
                        isInfoRequest: isInfoRequest,
                        fillsContentInfo: !filledContentInfo && loadingRequest.contentInformationRequest != nil,
                        loggedFirstData: loggedFirstData
                    )
                    do {
                        try await performSingleTransfer(
                            weakLoader: weakLoader,
                            requestID: requestID,
                            offset: attemptOffset,
                            length: attemptLength,
                            context: context,
                            quota: quota,
                            quotaRegistry: quotaRegistry,
                            box: box
                        )
                        loggedFirstData = context.loggedFirstData
                        if context.fillsContentInfo, context.isSuccessfulResponse { filledContentInfo = true }
                        cursor += context.byteCount
                        if let expected = context.expectedByteCount, context.byteCount != expected {
                            guard let loader = weakLoader.value else { return }
                            throw loader.rangeResponseError(PMString(
                                "ext.tv.error.range.bodyLengthMismatch",
                                String(context.byteCount),
                                String(expected)
                            ))
                        }
                        break
                    } catch {
                        loggedFirstData = context.loggedFirstData
                        if context.fillsContentInfo, context.isSuccessfulResponse { filledContentInfo = true }
                        cursor += context.byteCount
                        if context.terminalErrorReported { return }
                        if TVStreamChunkRetryPolicy.shouldRetry(
                            error: error,
                            attempt: attempt,
                            isOffline: NetworkPathState.isUnavailable,
                            isCancelled: Task.isCancelled || box.isStopped || loadingRequest.isCancelled,
                            isLiveStream: isLiveStream
                        ) {
                            attempt += 1
                            plog("📺 loader retry \(attempt)/\(TVStreamChunkRetryPolicy.defaultMaximumRetries) off=\(cursor) — \(error.localizedDescription)")
                            let ms = TVStreamChunkRetryPolicy.retryDelayMilliseconds(forAttempt: attempt - 1, error: error)
                            try? await Task.sleep(for: .milliseconds(ms))
                            continue
                        }
                        throw error
                    }
                }
                if isInfoRequest || isLiveStream { break }
                if weakLoader.value?.knownRangeState().ranges == false { break }
            }
            guard !Task.isCancelled, !box.isStopped, !loadingRequest.isCancelled,
                  weakLoader.value != nil else { return }
            if !isInfoRequest, requestedLength > 0 {
                plog("📺 loader data done off=\(initialOffset) bytes=\(cursor - initialOffset)")
            }
            loadingRequest.finishLoading()
        } catch {
            guard !OperationCancellationPolicy.isCancellation(error),
                  !loadingRequest.isCancelled,
                  weakLoader.value != nil else { return }
            plog("📺 loader \(isInfoRequest ? "info" : "data") off=\(cursor) ERROR — \(error.localizedDescription)")
            loadingRequest.finishLoading(with: error)
        }
    }

    private static func performSingleTransfer(
        weakLoader: WeakLoader, requestID: ObjectIdentifier, offset: Int64, length: Int64,
        context: LoadingContext, quota: RequestQuota, quotaRegistry: RequestQuotaRegistry, box: PlainHTTPTaskBox
    ) async throws {
        let prepared: (
            req: URLRequest, plainHTTP: Bool, isLive: Bool, session: URLSession,
            redirectMode: StreamResolverHTTPRedirectMode, dataTask: URLSessionDataTask?
        )? = {
            guard let loader = weakLoader.value else { return nil }
            guard let req = loader.makeRangeRequest(offset: offset, length: length) else {
                context.terminalErrorReported = true
                context.loadingRequest.finishLoading(with: CocoaError(.fileReadInvalidFileName))
                return nil
            }
            let plain = StreamResolverHTTPTransport.requiresPlainHTTPTransport(loader.realURL)
            let session = loader.session
            let mode: StreamResolverHTTPRedirectMode = loader.enforcesFnMusicRangeResponses ? .fnMusic : .media
            if plain { return (req, true, loader.isLiveStream, session, mode, nil) }
            let task = session.dataTask(with: req)
            guard loader.registerDataTask(task, requestID: requestID, context: context, box: box) else {
                task.cancel(); return nil
            }
            return (req, false, loader.isLiveStream, session, mode, task)
        }()
        guard let prepared else { throw CancellationError() }
        let useWallTimeout = !prepared.isLive && length > 0

        if prepared.plainHTTP {
            let req = prepared.req, session = prepared.session, mode = prepared.redirectMode
            try await quotaRegistry.execute(for: quota, replay: .never, operation: {
                let consumeStream: @Sendable () async throws -> Void = {
                    let events = try await StreamResolverHTTPTransport.stream(for: req, session: session, redirectMode: mode)
                    for try await event in events {
                        try Task.checkCancellation()
                        guard let loader = weakLoader.value, !box.isStopped else { throw CancellationError() }
                        switch event {
                        case .response(let response): try loader.prepare(response: response, context: context)
                        case .data(let data): if !loader.consume(data: data, context: context) { throw CancellationError() }
                        }
                    }
                }
                guard useWallTimeout else { try await consumeStream(); return }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await consumeStream() }
                    group.addTask {
                        try await Task.sleep(for: .seconds(TVStreamChunkRetryPolicy.chunkTransferWallTimeout))
                        throw URLError(.timedOut)
                    }
                    defer { group.cancelAll() }
                    try await group.next()
                }
            })
            return
        }

        guard let task = prepared.dataTask else { throw CancellationError() }
        defer { weakLoader.value?.unregisterDataTask(task, requestID: requestID) }
        do {
            try await quotaRegistry.execute(for: quota, replay: .never, operation: {
                let watchdog: Task<Void, Never>? = useWallTimeout ? Task {
                    try? await Task.sleep(for: .seconds(TVStreamChunkRetryPolicy.chunkTransferWallTimeout))
                    guard !Task.isCancelled else { return }
                    task.cancel()
                    context.streamResult.finish(.failure(URLError(.timedOut)))
                } : nil
                defer { watchdog?.cancel() }
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    try await context.streamResult.wait { task.resume() }
                } onCancel: {
                    task.cancel()
                    context.streamResult.finish(.failure(CancellationError()))
                }
            })
        } catch {
            task.cancel()
            throw error
        }
    }

    private func knownRangeState() -> (total: Int64?, ranges: Bool?) {
        lock.lock()
        defer { lock.unlock() }
        return (knownTotalLength, knownByteRangeSupport)
    }

    private func registerDataTask(
        _ task: URLSessionDataTask,
        requestID: ObjectIdentifier,
        context: LoadingContext,
        box: PlainHTTPTaskBox
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !box.isStopped else { return false }
        tasks[requestID] = task
        taskToRequestID[task.taskIdentifier] = requestID
        contexts[task.taskIdentifier] = context
        return true
    }

    private func unregisterDataTask(_ task: URLSessionDataTask, requestID: ObjectIdentifier) {
        lock.lock()
        if tasks[requestID] === task { tasks[requestID] = nil }
        taskToRequestID[task.taskIdentifier] = nil
        contexts[task.taskIdentifier] = nil
        lock.unlock()
    }

    /// Answers the part of a loading request the prefetched seed covers.
    /// Returns true when nothing is left for the network; otherwise moves
    /// `offset`/`length` past the bytes already delivered.
    private func answerFromSeed(
        _ loadingRequest: AVAssetResourceLoadingRequest,
        seed: TVPlaybackSeed,
        offset: inout Int64,
        length: inout Int64
    ) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            // Without a playable type the server's answer is needed anyway.
            guard let contentType = explicitContentType ?? seed.contentTypeIdentifier else { return false }
            info.contentType = contentType
            info.contentLength = seed.totalLength
            info.isByteRangeAccessSupported = true
        }
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let end = length > 0 ? min(offset + length, seed.totalLength) : seed.totalLength
        var cursor = offset
        while cursor < end, let bytes = seed.bytes(offset: cursor, maximumLength: end - cursor) {
            dataRequest.respond(with: flacRepair?.repairing(bytes, at: cursor) ?? bytes)
            cursor += Int64(bytes.count)
        }
        if cursor >= end {
            loadingRequest.finishLoading()
            return true
        }
        if cursor > offset {
            if length > 0 { length = end - cursor }
            offset = cursor
        }
        return false
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let id = ObjectIdentifier(loadingRequest)
        lock.lock()
        let task = tasks[id]
        let plainHTTPTask = plainHTTPTasks.removeValue(forKey: id)
        tasks[id] = nil
        if let task {
            taskToRequestID[task.taskIdentifier] = nil
            contexts[task.taskIdentifier] = nil
        }
        lock.unlock()
        task?.cancel()
        plainHTTPTask?.cancel()
    }

    private func prepare(response http: HTTPURLResponse, context: LoadingContext) throws {
        let isCrossOrigin = context.didRedirectCrossOrigin
            || (http.url.map { !HTTPRedirectSecurityPolicy.allows(from: realURL, to: $0) } ?? false)
        if let failure = TVHTTPRangeResponsePolicy.httpFailure(for: http) {
            if let sourceID = transferSourceID, CloudDriveStreamURLCache.isStaleDownloadURLStatusCode(failure.statusCode) {
                Task { await StreamResolverRegistry.shared.invalidateCachedStreamURLs(sourceID: sourceID) }
            }
            if isCrossOrigin {
                throw TVRedirectedCDNFailure(statusCode: failure.statusCode, retryAfter: failure.retryAfter)
            }
            throw failure
        }
        let contentLength = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int64.init)
        guard let validation = TVHTTPRangeResponsePolicy.validate(
            statusCode: http.statusCode,
            contentRange: http.value(forHTTPHeaderField: "Content-Range"),
            contentLength: contentLength,
            contentEncoding: http.value(forHTTPHeaderField: "Content-Encoding"),
            requestedOffset: context.offset,
            requestedLength: context.length,
            isLiveStream: isLiveStream
        ) else {
            throw rangeResponseError(
                "HTTP \(http.statusCode) returned an invalid byte range"
            )
        }
        context.expectedByteCount = validation.expectedBodyLength
        context.isSuccessfulResponse = (200...299).contains(http.statusCode)
        if !isLiveStream {
            lock.lock()
            if let totalLength = validation.totalLength, totalLength > 0 {
                knownTotalLength = totalLength
            }
            knownByteRangeSupport = validation.supportsByteRanges
            lock.unlock()
        }

        if context.fillsContentInfo, let info = context.loadingRequest.contentInformationRequest {
            Self.fillContentInfo(info, from: http, explicit: explicitContentType)
            if let totalLength = validation.totalLength {
                info.contentLength = totalLength
            }
            info.isByteRangeAccessSupported = validation.supportsByteRanges
            plog("📺 loader info status=\(http.statusCode) ct=\(info.contentType ?? "nil") len=\(info.contentLength) ranges=\(info.isByteRangeAccessSupported) serverCT=\(http.value(forHTTPHeaderField: "Content-Type") ?? "nil")")
        }
    }

    @discardableResult
    private func consume(data: Data, context: LoadingContext) -> Bool {
        guard !context.terminalErrorReported else { return false }
        let incomingCount = Int64(data.count)
        if let expectedByteCount = context.expectedByteCount,
           (context.byteCount > expectedByteCount
            || incomingCount > expectedByteCount - context.byteCount) {
            let error = rangeResponseError(
                PMString(
                    "ext.tv.error.range.bodyTooLarge",
                    String(expectedByteCount)
                )
            )
            context.terminalErrorReported = true
            context.loadingRequest.finishLoading(with: error)
            return false
        }
        let bodyOffset = context.offset + context.byteCount
        context.byteCount += incomingCount
        if context.isSuccessfulResponse, incomingCount > 0 {
            reportTransferIfDue()
        }
        if let dataRequest = context.loadingRequest.dataRequest {
            if context.isSuccessfulResponse, let flacRepair {
                dataRequest.respond(with: flacRepair.repairing(data, at: bodyOffset))
            } else {
                dataRequest.respond(with: data)
            }
            if !context.loggedFirstData {
                context.loggedFirstData = true
                plog("📺 loader data first off=\(context.offset) len=\(context.length) got=\(data.count)")
            }
        }
        return true
    }

    private func reportTransferIfDue() {
        guard let transferSourceID else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let last = lastTransferReport, now - last < Self.transferReportInterval {
            lock.unlock()
            return
        }
        lastTransferReport = now
        lock.unlock()
        Task {
            await StreamResolverRegistry.shared.recordTransfer(sourceID: transferSourceID)
        }
    }

    private func removePlainHTTPTask(
        requestID: ObjectIdentifier,
        box: PlainHTTPTaskBox
    ) {
        box.finish()
        lock.lock()
        if plainHTTPTasks[requestID] === box {
            plainHTTPTasks[requestID] = nil
        }
        lock.unlock()
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let context = contexts[dataTask.taskIdentifier]
        lock.unlock()
        guard let context else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            context.streamResult.finish(.failure(URLError(.badServerResponse)))
            completionHandler(.cancel)
            return
        }

        do {
            try prepare(response: http, context: context)
            completionHandler(.allow)
        } catch {
            context.streamResult.finish(.failure(error))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        lock.lock()
        let context = contexts[dataTask.taskIdentifier]
        lock.unlock()
        guard let context else { return }

        if !consume(data: data, context: context) {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let context = contexts[task.taskIdentifier]
        let requestID = taskToRequestID[task.taskIdentifier]
        contexts[task.taskIdentifier] = nil
        taskToRequestID[task.taskIdentifier] = nil
        if let requestID {
            tasks[requestID] = nil
        }
        lock.unlock()

        guard let context else { return }
        context.streamResult.finish(error.map { .failure($0) } ?? .success(()))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard enforcesFnMusicRangeResponses else {
            guard let currentRequest = task.currentRequest ?? task.originalRequest else {
                completionHandler(nil); return
            }
            let redirectCount = Int(task.taskDescription ?? "0") ?? 0
            let isBaidu = currentRequest.value(forHTTPHeaderField: "User-Agent") == BaiduPanStreamResolver.userAgent
            let maxRedirects = isBaidu ? BaiduPanStreamResolver.maximumRedirects : HTTPMediaRedirectRequestPolicy.maximumRedirects
            let redirected = isBaidu
                ? BaiduPanStreamResolver.redirectedRequest(from: currentRequest, response: response, newRequest: request)
                : HTTPMediaRedirectRequestPolicy.redirectedRequest(from: currentRequest, response: response)
            guard redirectCount < maxRedirects, let redirected else {
                completionHandler(nil); return
            }
            if let src = response.url ?? currentRequest.url, let dst = redirected.url,
               !HTTPRedirectSecurityPolicy.allows(from: src, to: dst) {
                lock.withLock { contexts[task.taskIdentifier]?.didRedirectCrossOrigin = true }
            }
            task.taskDescription = String(redirectCount + 1)
            completionHandler(redirected)
            return
        }
        let redirectCount = Int(task.taskDescription ?? "0") ?? 0
        guard redirectCount < FnMusicRedirectPolicy.maximumRedirects,
              let currentRequest = task.currentRequest ?? task.originalRequest else {
            completionHandler(nil)
            return
        }
        task.taskDescription = String(redirectCount + 1)
        completionHandler(
            FnMusicRedirectPolicy.redirectedRequest(
                from: currentRequest,
                to: request
            )
        )
    }

    /// TLS 信任见 TVServerTrust：私网兼容自签证书，公网异常证书需明确确认并固定指纹，
    /// 避免把云盘 Bearer / NAS 会话凭据暴露给未经确认的中间人。
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await TVServerTrust.disposition(for: challenge)
    }

    static func fillContentInfo(_ info: AVAssetResourceLoadingContentInformationRequest,
                                from http: HTTPURLResponse, explicit: String? = nil) {
        // 优先用「已知文件格式」推得的 UTType:个人 NAS / 云盘下载端常返回
        // application/octet-stream,UTType(mimeType:) 解析不出可播类型 → AVPlayer
        // 直接「Cannot Open」。显式给定 FLAC/MP3 等类型才能播。
        if let explicit {
            info.contentType = explicit
        } else if let raw = http.value(forHTTPHeaderField: "Content-Type")?
            .split(separator: ";").first.map({ $0.trimmingCharacters(in: .whitespaces) }),
           let uti = UTType(mimeType: raw) {
            info.contentType = uti.identifier
        }
        info.isByteRangeAccessSupported = http.statusCode == 206
            || http.value(forHTTPHeaderField: "Accept-Ranges")?.contains("bytes") == true
        // 优先用 Content-Range 的总长度(bytes a-b/total)
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let totalStr = range.split(separator: "/").last,
           let total = Int64(totalStr), total >= 0 {
            info.contentLength = total
        } else if http.statusCode == 200,
                  let lenStr = http.value(forHTTPHeaderField: "Content-Length"),
                  let len = Int64(lenStr), len >= 0 {
            info.contentLength = len
        }
    }

    private func rangeResponseError(_ detail: String) -> any Error {
        if enforcesFnMusicRangeResponses {
            return FnMusicRangeResponseError(detail: detail)
        }
        return TVStreamRangeResponseError(detail: detail)
    }

    private struct FnMusicRangeResponseError: LocalizedError {
        let detail: String

        var errorDescription: String? {
            PMString("ext.tv.error.fnMusicRange", detail)
        }
    }

    private struct TVStreamRangeResponseError: LocalizedError {
        let detail: String

        var errorDescription: String? { detail }
    }
}

/// 歌词等非播放请求的 TLS delegate。与播放流同策略(见 TVServerTrust):系统证书正常
/// 通过；私网延续原有自签兼容；公网异常证书必须经用户确认并固定指纹。
/// 任务级回调也要接：`StreamResolverHTTPTransport` 走 `bytes(for:)`，证书质询只到任务级，
/// 只实现会话级时按系统默认处理，自签 NAS 会报 -1202（与 `PrivateNetworkTLSDelegate` 同理）。
final class TVInsecureTLSDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await TVServerTrust.disposition(for: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await TVServerTrust.disposition(for: challenge)
    }

    /// 没有这一项时 URLSession 会把原请求的头原样带到跳转目标;每一跳都经统一策略校验:
    /// 拒绝 HTTPS→HTTP 降级、限制跳转次数、跨源时剥离凭据/Cookie/Referer 与源自定义头。
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if let current = task.currentRequest ?? task.originalRequest,
           current.value(forHTTPHeaderField: "User-Agent") == BaiduPanStreamResolver.userAgent {
            let redirectCount = Int(task.taskDescription ?? "0") ?? 0
            guard redirectCount < BaiduPanStreamResolver.maximumRedirects,
                  let redirected = BaiduPanStreamResolver.redirectedRequest(from: current, response: response, newRequest: request) else {
                completionHandler(nil)
                return
            }
            task.taskDescription = String(redirectCount + 1)
            completionHandler(redirected)
            return
        }
        completionHandler(HTTPAuthenticatedRedirectPolicy.handleRedirect(task: task, response: response, newRequest: request))
    }
}

#endif
