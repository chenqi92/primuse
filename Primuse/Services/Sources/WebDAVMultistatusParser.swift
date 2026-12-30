import Foundation
import PrimuseKit

/// 新增时先用原地址读取目录。端口可达、甚至 OPTIONS 宣称支持 DAV，都不能代替这一步。
enum WebDAVDraftValidation {
    static func resolve(
        _ source: MusicSource,
        validate: @Sendable (MusicSource) async throws -> Void
    ) async throws -> MusicSource {
        try Task.checkCancellation()
        do {
            try await validate(source)
            return source
        } catch {
            guard source.type == .webdav, suggestsMissingPath(error) else { throw error }
            for route in source.connectionCandidates {
                guard let corrected = WebDAVPathPolicy.appendingDAV(to: source, route: route.kind) else { continue }
                try Task.checkCancellation()
                // 限定在修改的线路上验证，不能因为另一条线路可用就把猜测的路径存下来。
                var trial = corrected
                trial.connectionConfiguration?.selectedRoute = route.kind
                do {
                    try await validate(trial.projectingPreferredConnectionForLegacy())
                    try Task.checkCancellation()
                    return corrected
                } catch where suggestsMissingPath(error) {
                    continue
                }
            }
            throw error
        }
    }

    private static func suggestsMissingPath(_ error: any Error) -> Bool {
        switch error {
        case SourceError.pathNotFound: return true
        case SourceError.connectionFailed(let reason):
            return reason == WebDAVMultistatusParser.invalidResponse || reason == WebDAVMultistatusParser.missingResource
        case let status as RemoteDirectoryHTTPStatusError:
            return !status.isRateLimited && [400, 404, 405, 501].contains(status.statusCode)
        default: return false
        }
    }
}

struct WebDAVMultistatusEntry: Sendable {
    let href: String
    let displayName: String?
    let contentLength: Int64?
    let lastModified: String?
    let etag: String?
    let isDirectory: Bool
}

/// 服务器提到了这一项,却没给出它的属性。
struct WebDAVMultistatusFailedEntry: Sendable {
    let href: String
    let statusCodes: [Int]
    /// 整项都被拒绝(没有权限),不是某些属性读不出来。
    let isRefused: Bool

    /// 服务器说没有这一项。别的状态(没有权限、上了锁、一时出错)都说明它还在,只是这一次没读出来。
    var isGone: Bool { statusCodes.allSatisfy(Self.saysGone) }

    /// 说明原因的那个状态码:别的属性「没有」不算原因。
    fileprivate var reason: Int? { statusCodes.first { !Self.saysGone($0) } ?? statusCodes.first }

    private static func saysGone(_ code: Int) -> Bool { code == 404 || code == 410 }
}

struct WebDAVMultistatusParseResult: Sendable {
    let entries: [WebDAVMultistatusEntry]
    let failedEntries: [WebDAVMultistatusFailedEntry]

    /// 列 `path` 这个文件夹得到的条目,含它自己那一条。
    ///
    /// 它自己那一条没读出来就报错,和整个请求回同一个状态码时一样;当成空文件夹的话,里面的歌会全被当成删掉了。
    /// 里面某一项没读出来不让整个文件夹算没列到:有的服务器上一直有不让读的子文件夹,那样永远扫不完。这样的子文件夹
    /// (地址以 `/` 结尾)照样列出来,扫描接着单独列它,真不让读就跳过它、里面的歌留着;文件当成大小未知,整项被拒绝的不列。
    func listedEntries(in path: String, requireCollection: Bool = false,
                       isDirectory: (_ href: String) -> Bool) throws -> [WebDAVMultistatusEntry] {
        guard entries.contains(where: { (!requireCollection || $0.isDirectory) && isDirectory($0.href) }) else {
            throw Self.failure(ofDirectory: path, reason: failedEntries.first { isDirectory($0.href) }?.reason)
        }
        return entries + failedEntries.compactMap { failed in
            let isFolder = failed.href.hasSuffix("/")
            guard !failed.isGone, isFolder || !failed.isRefused else { return nil }
            return WebDAVMultistatusEntry(href: failed.href, displayName: nil, contentLength: nil,
                                          lastModified: nil, etag: nil, isDirectory: isFolder)
        }
    }

    private static func failure(ofDirectory path: String, reason: Int?) -> any Error {
        switch reason {
        case nil:
            return SourceError.connectionFailed(WebDAVMultistatusParser.missingResource)
        case 401, 403:
            let isRoot = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).isEmpty
            return isRoot ? SourceError.authenticationFailed as any Error : RemoteLocationUnreadableError.accessDenied(path)
        case 404, 410:
            return SourceError.pathNotFound(path)
        case let code?:
            return RemoteDirectoryHTTPStatusError(service: "WebDAV", statusCode: code)
        }
    }
}

final class WebDAVMultistatusParser: NSObject, XMLParserDelegate {
    static let directoryProperties = Data(
        """
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:displayname/>
            <D:resourcetype/>
            <D:getcontentlength/>
            <D:getlastmodified/>
            <D:getetag/>
          </D:prop>
        </D:propfind>
        """.utf8
    )

    fileprivate static let invalidResponse = "Invalid WebDAV multistatus response"
    fileprivate static let missingResource = "WebDAV directory response did not describe the requested resource"

    private struct Properties {
        var displayName: String?
        var contentLength: Int64?
        var lastModified: String?
        var etag: String?
        var isDirectory = false

        mutating func merge(_ other: Self) {
            displayName = other.displayName ?? displayName
            contentLength = other.contentLength ?? contentLength
            lastModified = other.lastModified ?? lastModified
            etag = other.etag ?? etag
            isDirectory = isDirectory || other.isDirectory
        }
    }

    private struct ResponseBuilder {
        var href: String?
        var statusCode: Int?
        var sawPropstat = false
        var hasSuccessfulPropstat = false
        var failedPropstatStatuses: [Int] = []
        var properties = Properties()
    }

    private struct PropstatBuilder {
        var statusCode: Int?
        var properties = Properties()
    }

    private var response: ResponseBuilder?
    private var responseDepth: Int?
    private var propstat: PropstatBuilder?
    private var textBuffer = ""
    private var depth = 0
    private var sawMultistatusRoot = false
    private(set) var entries: [WebDAVMultistatusEntry] = []
    private(set) var failedEntries: [WebDAVMultistatusFailedEntry] = []

    static func parse(_ data: Data) throws -> WebDAVMultistatusParseResult {
        let delegate = WebDAVMultistatusParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        let parsed = parser.parse()
        guard delegate.sawMultistatusRoot else { throw SourceError.connectionFailed(invalidResponse) }
        guard parsed else {
            throw SourceError.connectionFailed(
                parser.parserError?.localizedDescription ?? "Invalid WebDAV XML response"
            )
        }
        return WebDAVMultistatusParseResult(
            entries: delegate.entries,
            failedEntries: delegate.failedEntries
        )
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let element = Self.localName(qName ?? elementName)
        if depth == 0, element == "multistatus" {
            sawMultistatusRoot = true
        }
        depth += 1
        textBuffer = ""
        switch element {
        case "response":
            response = ResponseBuilder()
            responseDepth = depth
        case "propstat":
            propstat = PropstatBuilder()
        case "collection":
            propstat?.properties.isDirectory = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        defer { depth = max(0, depth - 1) }
        let element = Self.localName(qName ?? elementName)
        let value = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch element {
        case "href":
            if propstat == nil,
               responseDepth.map({ depth == $0 + 1 }) ?? true,
               response?.href == nil {
                response?.href = value
            }
        case "displayname":
            propstat?.properties.displayName = value.isEmpty ? nil : value
        case "getcontentlength":
            propstat?.properties.contentLength = Int64(value)
        case "getlastmodified":
            propstat?.properties.lastModified = value.isEmpty ? nil : value
        case "getetag":
            propstat?.properties.etag = value.isEmpty ? nil : value
        case "status":
            let status = Self.statusCode(value)
            if propstat != nil {
                propstat?.statusCode = status
            } else {
                response?.statusCode = status
            }
        case "propstat":
            if let propstat {
                response?.sawPropstat = true
                // 状态行读不懂不算失败,属性照收。
                let isSuccess = propstat.statusCode.map { (200...299).contains($0) } ?? true
                if isSuccess {
                    response?.hasSuccessfulPropstat = true
                    response?.properties.merge(propstat.properties)
                } else if let statusCode = propstat.statusCode {
                    response?.failedPropstatStatuses.append(statusCode)
                }
            }
            propstat = nil
        case "response":
            if let response,
               let href = response.href,
               !href.isEmpty {
                let topStatusOK = response.statusCode.map { (200...299).contains($0) } ?? true
                let propstatsOK = !response.sawPropstat || response.hasSuccessfulPropstat
                if topStatusOK && propstatsOK {
                    entries.append(
                        WebDAVMultistatusEntry(
                            href: href,
                            displayName: response.properties.displayName,
                            contentLength: response.properties.contentLength,
                            lastModified: response.properties.lastModified,
                            etag: response.properties.etag,
                            isDirectory: response.properties.isDirectory
                        )
                    )
                } else {
                    var codes = response.failedPropstatStatuses
                    if let topCode = response.statusCode, !topStatusOK { codes.append(topCode) }
                    failedEntries.append(WebDAVMultistatusFailedEntry(
                        href: href, statusCodes: codes, isRefused: response.statusCode == 401 || response.statusCode == 403
                    ))
                }
            }
            response = nil
            responseDepth = nil
        default:
            break
        }
        textBuffer = ""
    }

    /// `getlastmodified` 按 RFC 1123 写,个别服务器给 ISO 8601。整库扫描每个条目都要解析一次,
    /// RFC 1123 的格式化器只建一次(DateFormatter 解析是线程安全的)。
    nonisolated(unsafe) private static let lastModifiedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    static func lastModifiedDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        return lastModifiedFormatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func localName(_ name: String) -> String {
        name.split(separator: ":").last.map { String($0).lowercased() }
            ?? name.lowercased()
    }

    private static func statusCode(_ value: String) -> Int? {
        value.split(separator: " ").compactMap { Int($0) }.first
    }
}
