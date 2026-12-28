import CryptoKit
import Foundation

/// Capability-gated RFC 6578 (`sync-collection`) incremental WebDAV sync helper.
///
/// Only activates when the server explicitly advertises `sync-collection` in its
/// `DAV` header AND returns both `<D:supported-report-set><D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report></D:supported-report-set>`
/// and a non-empty `<D:sync-token>` for every selected root. Any missing token,
/// invalid token (403/409/412), truncation (507), or malformed response fails
/// closed back to a full directory walk.
public enum WebDAVSyncCollectionPolicy {
    public static let cursorPrefix = "webdav.sync.v1."
    public static let checkedAtCursorKey = "webdav.sync.checkedAt"
    /// Periodic full-walk backstop (7 days) so servers with external storage
    /// mounts (e.g. Nextcloud external mounts) still self-heal cleanly.
    public static let fullScanBackstopInterval: TimeInterval = 7 * 24 * 60 * 60
    public static let maximumChangedEntries = 4_096

    public struct ProbeResult: Sendable, Equatable {
        public let supportsSyncCollection: Bool
        public let syncToken: String?

        public init(supportsSyncCollection: Bool, syncToken: String?) {
            self.supportsSyncCollection = supportsSyncCollection
            self.syncToken = syncToken
        }
    }

    public struct ReportEntry: Sendable, Equatable {
        public let href: String
        public let statusCode: Int
        public let isDirectory: Bool

        public init(href: String, statusCode: Int, isDirectory: Bool) {
            self.href = href
            self.statusCode = statusCode
            self.isDirectory = isDirectory
        }

        public var isDeleted: Bool {
            statusCode == 404 || statusCode == 410
        }
    }

    public struct SyncReport: Sendable, Equatable {
        public let nextSyncToken: String
        public let entries: [ReportEntry]

        public init(nextSyncToken: String, entries: [ReportEntry]) {
            self.nextSyncToken = nextSyncToken
            self.entries = entries
        }
    }

    public static func cursorKey(forRoot root: String) -> String {
        let normalized = normalizedRoot(root)
        let digest = SHA256.hash(data: Data(normalized.utf8))
            .prefix(12)
            .map { String(format: "%02x", $0) }
            .joined()
        return cursorPrefix + digest
    }

    public static func hasUsableCursors(
        _ cursors: [String: String],
        roots: [String],
        now: Date = Date()
    ) -> Bool {
        guard !roots.isEmpty else { return false }
        if let rawCheckedAt = cursors[checkedAtCursorKey],
           let checkedAt = Double(rawCheckedAt),
           checkedAt.isFinite {
            let age = now.timeIntervalSince1970 - checkedAt
            guard age >= 0, age < fullScanBackstopInterval else { return false }
        } else {
            return false
        }
        return roots.allSatisfy { root in
            guard let token = cursors[cursorKey(forRoot: root)] else { return false }
            return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public static func optionsSupportsSyncCollection(davHeader: String?) -> Bool {
        guard let davHeader else { return false }
        return davHeader
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .contains("sync-collection")
    }

    public static let probeSyncTokenRequestBody = Data(
        """
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:supported-report-set/>
            <D:sync-token/>
          </D:prop>
        </D:propfind>
        """.utf8
    )

    public static func syncCollectionRequestBody(syncToken: String) -> Data {
        let escaped = xmlEscaped(syncToken)
        return Data(
            """
            <?xml version="1.0" encoding="utf-8"?>
            <D:sync-collection xmlns:D="DAV:">
              <D:sync-token>\(escaped)</D:sync-token>
              <D:sync-level>infinite</D:sync-level>
              <D:prop>
                <D:resourcetype/>
                <D:getetag/>
              </D:prop>
            </D:sync-collection>
            """.utf8
        )
    }

    public static func parseSyncTokenProbe(_ data: Data) -> ProbeResult? {
        let delegate = ProbeXMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse(), delegate.sawMultistatus else { return nil }
        return ProbeResult(
            supportsSyncCollection: delegate.sawSupportedSyncCollection,
            syncToken: delegate.syncToken
        )
    }

    public static func parseSyncCollectionReport(_ data: Data) -> SyncReport? {
        let delegate = ReportXMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse(),
              delegate.sawMultistatus,
              !delegate.sawErrorOrTruncation,
              let token = delegate.rootSyncToken,
              !token.isEmpty else {
            return nil
        }
        return SyncReport(nextSyncToken: token, entries: delegate.entries)
    }

    public static func planChanges(
        reportsByRoot: [(root: String, report: SyncReport)],
        baseURL: URL,
        basePath: String?,
        index: SourceSyncIndex
    ) -> CloudIncrementalChangePlan {
        let pathPolicy = WebDAVPathPolicy(basePath: basePath ?? baseURL.path)
        var changedParents: Set<String> = []
        var changedSubtreeRoots: Set<String> = []
        var deletedKeys: Set<String> = []
        var liveStableKeys: Set<String> = []
        var deletedLowerPaths: Set<String> = []

        for (root, report) in reportsByRoot {
            let normalizedRootPath = normalizedRoot(root)
            for entry in report.entries {
                guard let resolved = pathPolicy.sourcePath(forHref: entry.href, baseURL: baseURL) else {
                    return CloudIncrementalChangePlan(requiresDeepScan: true)
                }
                if resolved == normalizedRootPath {
                    if entry.isDeleted {
                        return CloudIncrementalChangePlan(requiresDeepScan: true)
                    }
                    continue
                }
                guard WebDAVDirectoryVisibilityPolicy.includes(path: resolved, isDirectory: entry.isDirectory) else {
                    continue
                }
                let rawParent = (resolved as NSString).deletingLastPathComponent
                let parent = rawParent.isEmpty ? "/" : rawParent
                let stableKey = "path:\(resolved.lowercased())"

                if entry.isDeleted {
                    deletedLowerPaths.insert(resolved.lowercased())
                    changedParents.insert(parent)
                } else {
                    liveStableKeys.insert(stableKey)
                    changedParents.insert(parent)
                    if entry.isDirectory {
                        if index[stableKey] == nil {
                            changedSubtreeRoots.insert(resolved)
                        } else {
                            changedParents.insert(resolved)
                        }
                    }
                }

                if changedParents.count + changedSubtreeRoots.count + deletedLowerPaths.count
                    > maximumChangedEntries {
                    return CloudIncrementalChangePlan(requiresDeepScan: true)
                }
            }
        }

        if !deletedLowerPaths.isEmpty {
            for (key, item) in index where deletedLowerPaths.contains(item.path.lowercased()) {
                deletedKeys.insert(key)
                if let parent = item.parentPath {
                    changedParents.insert(parent)
                }
            }
            let effectiveDeleted = deletedLowerPaths.filter { !liveStableKeys.contains("path:\($0)") }
            func isUnderDeletedPath(_ path: String) -> Bool {
                let lower = path.lowercased()
                if liveStableKeys.contains("path:\(lower)") { return false }
                if effectiveDeleted.contains(lower) { return true }
                var current = (path as NSString).deletingLastPathComponent
                while !current.isEmpty && current != "/" {
                    let ancestorLower = current.lowercased()
                    if liveStableKeys.contains("path:\(ancestorLower)") { return false }
                    if effectiveDeleted.contains(ancestorLower) { return true }
                    let next = (current as NSString).deletingLastPathComponent
                    if next == current { break }
                    current = next
                }
                return false
            }
            changedParents = changedParents.filter { !isUnderDeletedPath($0) }
            changedSubtreeRoots = changedSubtreeRoots.filter { !isUnderDeletedPath($0) }
        }

        deletedKeys.subtract(liveStableKeys)
        if changedParents.count + changedSubtreeRoots.count + deletedKeys.count > maximumChangedEntries {
            return CloudIncrementalChangePlan(requiresDeepScan: true)
        }
        return CloudIncrementalChangePlan(
            changedParentPaths: changedParents,
            changedSubtreeRoots: changedSubtreeRoots,
            deletedStableKeys: deletedKeys
        )
    }

    private static func normalizedRoot(_ root: String) -> String {
        let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return "/" }
        var normalized = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        while normalized.count > 1, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private static func xmlEscaped(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

private final class ProbeXMLParserDelegate: NSObject, XMLParserDelegate {
    var sawMultistatus = false
    var sawSupportedSyncCollection = false
    var syncToken: String?

    private var depth = 0
    private var inSupportedReportSet = false
    private var propstatStatusCode: Int?
    private var propstatSyncToken: String?
    private var propstatSawSyncCollection = false
    private var textBuffer = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(qName ?? elementName)
        if depth == 0, local == "multistatus" { sawMultistatus = true }
        depth += 1
        textBuffer = ""
        switch local {
        case "propstat":
            propstatStatusCode = nil
            propstatSyncToken = nil
            propstatSawSyncCollection = false
        case "supported-report-set":
            inSupportedReportSet = true
        case "sync-collection":
            if inSupportedReportSet { propstatSawSyncCollection = true }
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
        defer { depth = max(0, depth - 1); textBuffer = "" }
        let local = localName(qName ?? elementName)
        let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local {
        case "supported-report-set":
            inSupportedReportSet = false
        case "status":
            propstatStatusCode = statusCode(trimmed)
        case "sync-token":
            if !trimmed.isEmpty { propstatSyncToken = trimmed }
        case "propstat":
            let ok = propstatStatusCode.map { (200...299).contains($0) } ?? true
            if ok {
                if propstatSawSyncCollection { sawSupportedSyncCollection = true }
                if let token = propstatSyncToken { syncToken = token }
            }
            propstatStatusCode = nil
            propstatSyncToken = nil
            propstatSawSyncCollection = false
        default:
            break
        }
    }
}

private final class ReportXMLParserDelegate: NSObject, XMLParserDelegate {
    var sawMultistatus = false
    var sawErrorOrTruncation = false
    var rootSyncToken: String?
    var entries: [WebDAVSyncCollectionPolicy.ReportEntry] = []

    private var depth = 0
    private var inResponse = false
    private var responseDepth = 0
    private var inPropstat = false
    private var currentHref: String?
    private var currentResponseStatus: Int?
    private var currentPropstatStatus: Int?
    private var currentPropstatIsCollection = false
    private var currentIsDirectory = false
    private var currentHasSuccessfulPropstat = false
    private var textBuffer = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(qName ?? elementName)
        if depth == 0, local == "multistatus" { sawMultistatus = true }
        depth += 1
        textBuffer = ""
        switch local {
        case "error":
            sawErrorOrTruncation = true
        case "response":
            inResponse = true
            responseDepth = depth
            currentHref = nil
            currentResponseStatus = nil
            currentIsDirectory = false
            currentHasSuccessfulPropstat = false
        case "propstat":
            inPropstat = true
            currentPropstatStatus = nil
            currentPropstatIsCollection = false
        case "collection":
            if inPropstat { currentPropstatIsCollection = true }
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
        defer { depth = max(0, depth - 1); textBuffer = "" }
        let local = localName(qName ?? elementName)
        let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local {
        case "sync-token":
            if !inResponse, depth == 2, !trimmed.isEmpty {
                rootSyncToken = trimmed
            }
        case "href":
            if inResponse, !inPropstat, depth == responseDepth + 1, currentHref == nil {
                currentHref = trimmed
            }
        case "status":
            let code = statusCode(trimmed)
            if inPropstat {
                currentPropstatStatus = code
            } else if inResponse {
                currentResponseStatus = code
            }
        case "propstat":
            if let code = currentPropstatStatus, (200...299).contains(code) {
                currentHasSuccessfulPropstat = true
                if currentPropstatIsCollection { currentIsDirectory = true }
            } else if currentPropstatStatus == nil {
                currentHasSuccessfulPropstat = true
                if currentPropstatIsCollection { currentIsDirectory = true }
            }
            inPropstat = false
            currentPropstatStatus = nil
            currentPropstatIsCollection = false
        case "response":
            if let code = currentResponseStatus, code == 507 {
                sawErrorOrTruncation = true
            } else if let href = currentHref, !href.isEmpty {
                let effectiveStatus = currentResponseStatus ?? (currentHasSuccessfulPropstat ? 200 : 500)
                if effectiveStatus == 404 || effectiveStatus == 410 || (200...299).contains(effectiveStatus) {
                    entries.append(.init(href: href, statusCode: effectiveStatus, isDirectory: currentIsDirectory))
                } else {
                    sawErrorOrTruncation = true
                }
            }
            inResponse = false
            responseDepth = 0
        default:
            break
        }
    }
}

private func localName(_ name: String) -> String {
    name.split(separator: ":").last.map { String($0).lowercased() } ?? name.lowercased()
}

private func statusCode(_ value: String) -> Int? {
    value.split(separator: " ").compactMap { Int($0) }.first
}
