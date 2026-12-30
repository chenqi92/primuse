import Foundation

extension DLNARendererService {
    /// 同一 SID 只允许一个 NOTIFY 在途，防止旧的 PLAYING 晚于 STOPPED 到达。
    @MainActor
    final class GENASubscription {
        let sid: String
        let service: String
        var expiresAt: Date
        private let callbacks: [URL]
        private var sequence: UInt32 = 0
        private var sending: Task<Void, Never>?
        private var pending: Event?
        private var lastEvent: Event?
        var hasStarted: Bool { sequence != 0 }

        private struct Event: Equatable {
            let body: String
            let atEnd: Bool
        }

        init(sid: String, service: String, callbacks: [URL], expiresAt: Date) {
            self.sid = sid
            self.service = service
            self.callbacks = callbacks
            self.expiresAt = expiresAt
        }

        deinit { sending?.cancel() }

        /// 只接受订阅者本机的 HTTP 回调，按声明顺序保留有限个备选地址。
        static func callbackURLs(header: String, peer: String) -> [URL] {
            func host(_ text: String) -> String {
                let address = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
                guard address.contains(":"), let zone = address.firstIndex(of: "%") else { return address }
                return String(address[..<zone])
            }
            var urls: [URL] = []
            for part in header.split(separator: "<", omittingEmptySubsequences: false).dropFirst() {
                guard let end = part.firstIndex(of: ">"),
                      let url = URL(string: String(part[..<end])),
                      url.scheme?.lowercased() == "http", url.user == nil, url.password == nil,
                      let name = url.host, host(name) == host(peer), !urls.contains(url) else { continue }
                urls.append(url)
                if urls.count == 3 { break }
            }
            return urls
        }

        func notify(body: String, atEnd: Bool, report: @escaping @MainActor (String, Bool) -> Void) {
            let event = Event(body: body, atEnd: atEnd)
            // 每次都是完整状态快照。慢回调只保留最新的一份，音量变化也无需重发播放状态。
            if sending != nil {
                pending = event == lastEvent ? nil : event
                return
            }
            guard !callbacks.isEmpty, event != lastEvent, expiresAt > Date() else { return }
            lastEvent = event
            let seq = sequence
            sequence = seq == .max ? 1 : seq + 1
            sending = Task { [weak self, sid, service, callbacks] in
                let label = "\(service) sid=\(sid.suffix(8)) seq=\(seq) end=\(atEnd)"
                var delivered = false
                let attempts = max(callbacks.count, atEnd ? 2 : 1)
                for index in 0..<attempts {
                    if index > 0, callbacks.count == 1 {
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                    guard !Task.isCancelled, let expiry = self?.expiresAt, expiry > Date() else { return }
                    if index > 0, self?.pending != nil { break }
                    let url = callbacks[index % callbacks.count]
                    let result = await Self.send(body: body, to: url, sid: sid, sequence: seq)
                    guard !Task.isCancelled, self != nil else { return }
                    delivered = result.success
                    if !delivered || atEnd || index > 0 {
                        let kind = delivered ? "delivered" : "undelivered"
                        report("GENA notification \(kind) \(label) attempt=\(index + 1) \(result.detail)", result.rejected)
                    }
                    if !result.retryable { break }
                }
                guard let self else { return }
                self.sending = nil
                if !delivered { self.lastEvent = nil }
                if let next = self.pending {
                    self.pending = nil
                    self.notify(body: next.body, atEnd: next.atEnd, report: report)
                }
            }
        }

        private enum Outcome {
            case http(Int)
            case network(Int)

            var success: Bool {
                if case .http(200..<300) = self { return true }
                return false
            }

            var rejected: Bool {
                if case .http(412) = self { return true }
                return false
            }

            var retryable: Bool {
                switch self {
                case .http(let code): return code == 408 || (500...599).contains(code)
                case .network(let code):
                    return [URLError.timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet]
                        .contains(URLError.Code(rawValue: code))
                }
            }

            var detail: String {
                switch self {
                case .http(let code): return "http=\(code)"
                case .network(let code): return "urlError=\(code)"
                }
            }
        }

        private static let session: URLSession = {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForResource = 5
            return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        }()

        private final class NoRedirect: NSObject, URLSessionTaskDelegate {
            func urlSession(_ session: URLSession, task: URLSessionTask,
                            willPerformHTTPRedirection response: HTTPURLResponse,
                            newRequest request: URLRequest) async -> URLRequest? { nil }
        }

        private static func send(body: String, to url: URL, sid: String, sequence: UInt32) async -> Outcome {
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = "NOTIFY"
            request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
            request.setValue("upnp:event", forHTTPHeaderField: "NT")
            request.setValue("upnp:propchange", forHTTPHeaderField: "NTS")
            request.setValue(sid, forHTTPHeaderField: "SID")
            request.setValue(String(sequence), forHTTPHeaderField: "SEQ")
            request.setValue("close", forHTTPHeaderField: "Connection")
            request.httpBody = Data(body.utf8)
            do {
                let (bytes, response) = try await session.bytes(for: request)
                defer { bytes.task.cancel() }
                return .http((response as? HTTPURLResponse)?.statusCode ?? 0)
            } catch {
                return .network((error as? URLError)?.errorCode ?? NSURLErrorUnknown)
            }
        }
    }
}
