import Foundation
import Network

/// 本机起一个只回一个文件的 HTTP 服务,给播客视频与请求配额的测试用。
final class PodcastVideoHTTPFixture: @unchecked Sendable {
    private let listener: NWListener
    private let payload: Data
    private let contentType: String
    private let queue = DispatchQueue(label: "podcast-video-fixture")
    private let lock = NSLock()
    private var started = false
    private var connections: [NWConnection] = []

    init(payload: Data, contentType: String = "video/mp4") throws {
        self.payload = payload
        self.contentType = contentType
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                let result: Result<UInt16, Error>
                switch state {
                case .ready: result = .success(listener.port!.rawValue)
                case .failed(let error): result = .failure(error)
                default: return
                }
                let first = lock.withLock {
                    if started { return false }
                    started = true
                    return true
                }
                if first { continuation.resume(with: result) }
            }
            listener.newConnectionHandler = { [self] connection in
                lock.withLock { connections.append(connection) }
                connection.start(queue: queue)
                receive(connection, accumulated: Data())
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        lock.withLock { connections }.forEach { $0.cancel() }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, complete, error in
            var bytes = accumulated
            bytes.append(data ?? Data())
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)),
                  let header = String(data: bytes[..<end.lowerBound], encoding: .utf8) else {
                if !complete, error == nil { receive(connection, accumulated: bytes) }
                else { connection.cancel() }
                return
            }
            let lines = header.components(separatedBy: "\r\n")
            let method = lines[0].split(separator: " ").first ?? ""
            var status = "200 OK"
            var contentType = self.contentType
            var extra = "Accept-Ranges: bytes\r\n"
            var body = payload
            if method == "PROPFIND" {
                status = "207 Multi-Status"
                contentType = "application/xml"
                body = Data("""
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                <D:response><D:href>/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                <D:response><D:href>/episode.mp4</D:href><D:propstat><D:prop><D:displayname>episode.mp4</D:displayname><D:resourcetype/><D:getcontentlength>\(payload.count)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """.utf8)
            } else if let range = lines.first(where: { $0.lowercased().hasPrefix("range: bytes=") }) {
                let parts = range.dropFirst("Range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                let start = Int(parts.first ?? "") ?? 0
                let end = min(Int(parts.last ?? "") ?? (payload.count - 1), payload.count - 1)
                if start >= 0, start <= end {
                    status = "206 Partial Content"
                    extra += "Content-Range: bytes \(start)-\(end)/\(payload.count)\r\n"
                    body = payload.subdata(in: start..<(end + 1))
                } else {
                    status = "416 Range Not Satisfiable"
                    body = Data()
                }
            }
            var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n\(extra)Connection: close\r\n\r\n".utf8)
            if method != "HEAD" { response.append(body) }
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
