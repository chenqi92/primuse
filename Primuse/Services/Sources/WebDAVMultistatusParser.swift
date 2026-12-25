import Foundation

struct WebDAVMultistatusEntry: Sendable {
    let href: String
    let displayName: String?
    let contentLength: Int64?
    let lastModified: String?
    let etag: String?
    let isDirectory: Bool
}

struct WebDAVMultistatusFailedEntry: Sendable {
    let href: String
    let statusCodes: [Int]

    var isNonAuthoritativeDirectoryFailure: Bool {
        guard !statusCodes.isEmpty else { return true }
        return statusCodes.contains { code in
            code == 401 || code == 403 || code == 408 || code == 423 || code == 429
                || (500...599).contains(code)
        }
    }
}

struct WebDAVMultistatusParseResult: Sendable {
    let entries: [WebDAVMultistatusEntry]
    let failedEntries: [WebDAVMultistatusFailedEntry]
}

final class WebDAVMultistatusParser: NSObject, XMLParserDelegate {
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
        var sawStatus = false
        var sawPropstat = false
        var hasSuccessfulPropstat = false
        var failedPropstatStatuses: [Int] = []
        var properties = Properties()
    }

    private struct PropstatBuilder {
        var statusCode: Int?
        var sawStatus = false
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

    static func parse(_ data: Data) throws -> [WebDAVMultistatusEntry] {
        try parseResult(data).entries
    }

    static func parseResult(_ data: Data) throws -> WebDAVMultistatusParseResult {
        let delegate = WebDAVMultistatusParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse() else {
            throw SourceError.connectionFailed(
                parser.parserError?.localizedDescription ?? "Invalid WebDAV XML response"
            )
        }
        guard delegate.sawMultistatusRoot else {
            throw SourceError.connectionFailed("Invalid WebDAV multistatus response")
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
                propstat?.sawStatus = true
                propstat?.statusCode = status
            } else {
                response?.sawStatus = true
                response?.statusCode = status
            }
        case "propstat":
            if let propstat {
                response?.sawPropstat = true
                let isSuccess = propstat.sawStatus
                    ? (propstat.statusCode.map { (200...299).contains($0) } == true)
                    : true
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
                let topStatusOK = response.sawStatus
                    ? (response.statusCode.map { (200...299).contains($0) } == true)
                    : true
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
                    if let topCode = response.statusCode, !(200...299).contains(topCode) {
                        codes.append(topCode)
                    }
                    failedEntries.append(
                        WebDAVMultistatusFailedEntry(href: href, statusCodes: codes)
                    )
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
