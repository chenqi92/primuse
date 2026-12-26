#if os(macOS)
import AppKit
import Foundation
import Network
import PrimuseKit

/// Mac 上用用户自己的「桌面应用」客户端登录 Google(#585)时,接浏览器跳回本机回环地址的那一次请求。
///
/// Mac 版登录走默认浏览器,只能经 Info.plist 里预先登记的 URL Scheme 回到 App;每个人的 iOS 客户端回跳
/// scheme 都不一样,登记不了。Google 给桌面应用的做法是回跳到 `http://127.0.0.1:<端口>`:这里只在回环
/// 接口上临时开一个系统分配的端口,收到带 `code` / `error` / `state` 的请求就回一页「可以回到 Primuse」、
/// 关掉端口。别的请求(比如浏览器顺手要的 favicon)回 404,接着等。十分钟没回来就放弃。
final class OAuthLoopbackReceiver: @unchecked Sendable {
    static let defaultTimeout: TimeInterval = 600
    private static let maxRequestBytes = 16 * 1024

    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "com.welape.yuanyin.oauth-loopback")
    // 以下状态只在 `queue` 上读写。
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var portContinuation: CheckedContinuation<UInt16, Error>?
    private var callbackContinuation: CheckedContinuation<URL, Error>?
    private var outcome: Result<URL, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]

    init(timeout: TimeInterval = defaultTimeout) {
        self.timeout = timeout
    }

    /// 开端口,返回系统分配的端口号。任务取消时立刻收口,不挂起。
    func start() async throws -> UInt16 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = Task.isCancelled
                queue.async {
                    if let outcome = self.outcome {
                        switch outcome {
                        case .success: continuation.resume(throwing: OAuthError.userCancelled)
                        case .failure(let error): continuation.resume(throwing: error)
                        }
                        return
                    }
                    if isCancelled {
                        self.finish(.failure(OAuthError.userCancelled))
                        continuation.resume(throwing: OAuthError.userCancelled)
                        return
                    }
                    self.startOnQueue(continuation)
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// 等浏览器跳回来,返回完整的回跳地址(带查询参数)。任务取消时端口跟着关。
    func callbackURL() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = Task.isCancelled
                queue.async {
                    if let outcome = self.outcome {
                        continuation.resume(with: outcome)
                    } else if isCancelled {
                        self.finish(.failure(OAuthError.userCancelled))
                        continuation.resume(throwing: OAuthError.userCancelled)
                    } else {
                        self.callbackContinuation = continuation
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        queue.async { self.finish(.failure(OAuthError.userCancelled)) }
    }

    func activeConnectionCountForTesting() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.activeConnections.count) }
        }
    }

    func simulateListenerStateForTesting(_ state: NWListener.State) {
        queue.async { self.handleListenerState(state) }
    }

    // MARK: - Queue

    private func startOnQueue(_ continuation: CheckedContinuation<UInt16, Error>) {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            continuation.resume(throwing: OAuthError.authSessionFailed("Loopback listener failed: \(error.localizedDescription)"))
            return
        }
        self.listener = listener
        portContinuation = continuation
        listener.stateUpdateHandler = { [weak self] state in
            self?.handleListenerState(state)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.outcome == nil else { connection.cancel(); return }
            let id = ObjectIdentifier(connection)
            self.activeConnections[id] = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection else { return }
                switch state {
                case .cancelled, .failed:
                    self.activeConnections.removeValue(forKey: ObjectIdentifier(connection))
                default:
                    break
                }
            }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        listener.start(queue: queue)
        let workItem = DispatchWorkItem { [weak self] in
            self?.finish(.failure(OAuthError.authSessionFailed("Timed out waiting for the browser")))
        }
        timeoutWorkItem = workItem
        queue.asyncAfter(deadline: .now() + timeout, execute: workItem)
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            self.port = self.listener?.port?.rawValue ?? 0
            guard self.port != 0 else {
                self.finish(.failure(OAuthError.authSessionFailed("Loopback listener has no port")))
                return
            }
            plog("☁️ OAuth loopback listening on 127.0.0.1:\(self.port)")
            self.portContinuation?.resume(returning: self.port)
            self.portContinuation = nil
        case .waiting(let error):
            self.finish(.failure(OAuthError.authSessionFailed("Loopback listener waiting: \(error.localizedDescription)")))
        case .failed(let error):
            self.finish(.failure(OAuthError.authSessionFailed("Loopback listener failed: \(error.localizedDescription)")))
        case .cancelled:
            self.finish(.failure(OAuthError.userCancelled))
        default:
            break
        }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let target = Self.requestTarget(in: buffer) {
                self.handle(target: target, on: connection)
            } else if error != nil || isComplete || buffer.count >= Self.maxRequestBytes {
                self.activeConnections.removeValue(forKey: ObjectIdentifier(connection))
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func handle(target: String, on connection: NWConnection) {
        guard outcome == nil, target.hasPrefix("/"),
              let url = URL(string: "http://127.0.0.1:\(port)\(target)"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.contains(where: { ["code", "error", "state"].contains($0.name) }) else {
            respond(on: connection, status: "404 Not Found", body: "")
            return
        }
        let message = String(localized: "oauth_loopback_done")
        respond(on: connection, status: "200 OK", body: Self.donePage(message: message))
        finish(.success(url), keeping: connection)
    }

    private func respond(on connection: NWConnection, status: String, body: String) {
        let payload = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(payload.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func finish(_ result: Result<URL, Error>, keeping respondingConnection: NWConnection? = nil) {
        guard outcome == nil else { return }
        outcome = result
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        listener?.cancel()
        listener = nil
        let keepingID = respondingConnection.map(ObjectIdentifier.init)
        let connectionsToCancel = activeConnections.values.filter { ObjectIdentifier($0) != keepingID }
        activeConnections.removeAll()
        for connection in connectionsToCancel {
            connection.cancel()
        }
        if let portContinuation {
            self.portContinuation = nil
            switch result {
            case .success: portContinuation.resume(throwing: OAuthError.userCancelled)
            case .failure(let error): portContinuation.resume(throwing: error)
            }
        }
        if let callbackContinuation {
            self.callbackContinuation = nil
            callbackContinuation.resume(with: result)
        }
    }

    // MARK: - HTTP

    /// 请求头收全以后取请求行里的地址;只认 GET。
    /// 按字节切片提取请求行并用 ISO-8859-1 解码,避免 Cookie 等请求头里含非 UTF-8 字节导致解析失败。
    static func requestTarget(in buffer: Data) -> String? {
        let headerEnd = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard buffer.range(of: headerEnd) != nil else { return nil }
        let lineEnd = Data([0x0D, 0x0A])
        guard let firstLineEnd = buffer.range(of: lineEnd)?.lowerBound else { return nil }
        let requestLine = buffer[buffer.startIndex..<firstLineEnd]
        guard let line = String(data: requestLine, encoding: .isoLatin1) else { return "" }
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET" else { return "" }
        return String(parts[1])
    }

    private static func donePage(message: String) -> String {
        let escaped = message
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">\
        <title>Primuse</title><style>body{font:17px -apple-system,system-ui,sans-serif;display:flex;\
        align-items:center;justify-content:center;height:90vh;margin:0;color:#333}\
        @media(prefers-color-scheme:dark){body{background:#1c1c1e;color:#eee}}</style></head>\
        <body><p>\(escaped)</p></body></html>
        """
    }
}

extension OAuthService {
    /// 正在等的那一次回环登录。再开一次就把上一次取消掉,和 `MacOAuthBridge` 一样同一时间只等一个。
    private static var activeLoopbackReceiver: OAuthLoopbackReceiver?

    /// 回跳到本机回环地址的授权(Google「桌面应用」类型客户端,#585)。先开端口,拿端口拼出回跳地址和授权页,
    /// 在默认浏览器里打开;跳回来以后把 Primuse 带回前台,换令牌照常走 `authorize`。
    func authorizeViaLoopback(
        loginIntent: CloudOAuthLoginIntent,
        makeConfig: (UInt16) -> CloudOAuthConfig?
    ) async throws -> CloudTokenManager.Tokens {
        Self.activeLoopbackReceiver?.cancel()
        let receiver = OAuthLoopbackReceiver()
        Self.activeLoopbackReceiver = receiver
        defer {
            receiver.cancel()
            if Self.activeLoopbackReceiver === receiver { Self.activeLoopbackReceiver = nil }
        }
        let port = try await receiver.start()
        guard let config = makeConfig(port) else {
            throw OAuthError.invalidConfiguration("Invalid loopback OAuth client")
        }
        return try await authorize(config: config, loginIntent: loginIntent) { url, _ in
            plog("☁️ OAuth loopback opens the browser port=\(port)")
            guard NSWorkspace.shared.open(url) else {
                throw OAuthError.authSessionFailed("Failed to open browser")
            }
            let callback = try await receiver.callbackURL()
            NSApp.activate()
            return callback
        }
    }
}
#endif
