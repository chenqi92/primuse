import Foundation

/// ListObjectsV2 may legitimately contain no objects, but it must still be a
/// complete, well-formed ListBucketResult. A truncated page without a token is
/// never authoritative because accepting it can turn missing pages into song
/// deletions during reconciliation.
public enum S3ListResponseValidationPolicy {
    public static func isValid(
        xmlParsed: Bool,
        sawListBucketResult: Bool,
        hasValidIsTruncatedMarker: Bool,
        isTruncated: Bool,
        hasContinuationToken: Bool
    ) -> Bool {
        guard xmlParsed, sawListBucketResult, hasValidIsTruncatedMarker else {
            return false
        }
        return !isTruncated || hasContinuationToken
    }
}

public enum S3MutationFailureClassification: Sendable, Equatable {
    case permissionDenied
    case authenticationFailed
    case missingObject
    case missingBucket
    case other
}

public enum S3ErrorResponseClassifier {
    public static func classifyMutationFailure(statusCode: Int, body: Data) -> S3MutationFailureClassification {
        let xml = String(decoding: body.prefix(4_096), as: UTF8.self)
        switch statusCode {
        case 401:
            return .authenticationFailed
        case 403:
            if xml.contains("<Code>AccessDenied</Code>") {
                return .permissionDenied
            }
            return .authenticationFailed
        case 404:
            if xml.contains("<Code>NoSuchBucket</Code>") {
                return .missingBucket
            }
            if xml.contains("<Code>NoSuchKey</Code>") {
                return .missingObject
            }
            return .other
        default:
            return .other
        }
    }

    /// 服务端错误 XML 里的 `<Code>`(如 `SignatureDoesNotMatch`、阿里云 OSS 的 `SecondLevelDomainForbidden`)。
    /// 只认由字母、数字、`.`、`_`、`-` 组成的短码,日志与错误描述只带它,不带正文里的其他字段。
    public static func errorCode(in body: Data) -> String? {
        let xml = String(decoding: body.prefix(4_096), as: UTF8.self)
        guard let open = xml.range(of: "<Code>"),
              let close = xml.range(of: "</Code>", range: open.upperBound..<xml.endIndex) else { return nil }
        let code = xml[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard (1...64).contains(code.count), code.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }) else {
            return nil
        }
        return code
    }

    /// 401/403 的错误码说的是不是凭据本身(密钥错、签名不符、令牌过期、没有权限)。
    /// 没有错误码时照旧按凭据被拒算;认得出是别的原因(地址写法、地域、时钟……)时不算。
    public static func isCredentialRejection(code: String?) -> Bool {
        guard let code else { return true }
        return credentialRejectionCodes.contains(code)
    }

    /// 列目录回 403 `AccessDenied`、列的又不是桶根：密钥是好的（桶根列得出来），只是访问策略不让列这个前缀。
    /// 扫描跳过这个文件夹；桶根被拒、没有错误码、错误码说的是密钥或签名的，照旧算凭据被拒。
    public static func deniesOnlyPrefix(statusCode: Int, code: String?, prefix: String) -> Bool {
        statusCode == 403 && code == "AccessDenied" && !prefix.isEmpty
    }

    private static let credentialRejectionCodes: Set<String> = [
        "AccessDenied", "InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken", "ExpiredToken",
        "TokenRefreshRequired", "InvalidSecurity", "Unauthorized", "InvalidClientTokenId",
    ]
}

public struct S3ListedEntry: Sendable, Equatable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let size: Int64
    public let modifiedDate: Date?
    public let revision: String?

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        size: Int64,
        modifiedDate: Date?,
        revision: String? = nil
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedDate = modifiedDate
        self.revision = revision
    }
}

public struct S3ParsedListPage: Sendable, Equatable {
    public let entries: [S3ListedEntry]
    public let isTruncated: Bool
    public let nextContinuationToken: String?

    public init(entries: [S3ListedEntry], isTruncated: Bool, nextContinuationToken: String?) {
        self.entries = entries
        self.isTruncated = isTruncated
        self.nextContinuationToken = nextContinuationToken
    }
}

public enum S3ListBucketResultError: Error, Sendable, Equatable {
    case invalidXML(String)
}

/// Shared ListObjectsV2 XML parser used across iOS, macOS, and tvOS.
/// Keeps keys and prefixes byte-exact (preserving leading/trailing spaces while
/// ignoring inter-tag indentation), skips 0-byte directory placeholder objects
/// (`Key == prefix` or trailing `/`), and parses fractional-second ISO-8601 timestamps.
public enum S3ListBucketResultParser {
    public static func parse(data: Data, prefix: String) throws -> S3ParsedListPage {
        let delegate = Delegate(prefix: prefix)
        let xmlParser = XMLParser(data: data)
        xmlParser.shouldProcessNamespaces = true
        xmlParser.delegate = delegate
        let parsed = xmlParser.parse()
        guard delegate.isStructurallyValid,
              S3ListResponseValidationPolicy.isValid(
                xmlParsed: parsed,
                sawListBucketResult: delegate.sawListBucketResult,
                hasValidIsTruncatedMarker: delegate.sawValidIsTruncatedMarker,
                isTruncated: delegate.isTruncated,
                hasContinuationToken: delegate.nextContinuationToken != nil
              ) else {
            let detail = xmlParser.parserError?.localizedDescription
                ?? "incomplete ListBucketResult"
            throw S3ListBucketResultError.invalidXML(detail)
        }
        return S3ParsedListPage(
            entries: delegate.entries,
            isTruncated: delegate.isTruncated,
            nextContinuationToken: delegate.nextContinuationToken
        )
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        let prefix: String
        var entries: [S3ListedEntry] = []
        var isTruncated = false
        var nextContinuationToken: String?
        var sawListBucketResult = false
        var sawValidIsTruncatedMarker = false
        var isStructurallyValid = true

        private var currentKey = ""
        private var currentSize: Int64 = 0
        private var currentETag = ""
        private var currentLastModified = ""
        private var currentPrefix = ""
        private var currentText = ""
        private var inContents = false
        private var inCommonPrefix = false
        private var depth = 0

        private let fractionalFormatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let plainFormatter = ISO8601DateFormatter()

        init(prefix: String) {
            self.prefix = prefix
        }

        func parser(
            _ parser: XMLParser,
            didStartElement element: String,
            namespaceURI: String?,
            qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            if depth == 0, element == "ListBucketResult" {
                sawListBucketResult = true
            }
            depth += 1
            currentText = ""
            if element == "Contents" {
                if inContents { isStructurallyValid = false }
                inContents = true
                currentKey = ""
                currentSize = 0
                currentETag = ""
                currentLastModified = ""
            }
            if element == "CommonPrefixes" {
                if inCommonPrefix { isStructurallyValid = false }
                inCommonPrefix = true
                currentPrefix = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            currentText += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement element: String,
            namespaceURI: String?,
            qualifiedName: String?
        ) {
            defer {
                depth = max(0, depth - 1)
                currentText = ""
            }
            let text = currentText
            let scalar = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if inContents {
                switch element {
                case "Key": currentKey = text
                case "Size": currentSize = Int64(scalar) ?? 0
                case "ETag": currentETag = text
                case "LastModified": currentLastModified = text
                default: break
                }
            }
            if inCommonPrefix, element == "Prefix" { currentPrefix = text }
            if !inContents, !inCommonPrefix, element == "IsTruncated" {
                switch scalar.lowercased() {
                case "true":
                    isTruncated = true
                    sawValidIsTruncatedMarker = true
                case "false":
                    isTruncated = false
                    sawValidIsTruncatedMarker = true
                default:
                    isStructurallyValid = false
                }
            }
            if !inContents, !inCommonPrefix, element == "NextContinuationToken" {
                nextContinuationToken = scalar.isEmpty ? nil : scalar
            }
            if element == "Contents" {
                if currentKey.isEmpty {
                    isStructurallyValid = false
                } else if currentKey != prefix, !currentKey.hasSuffix("/") {
                    let name = Self.lastComponentPreservingSpaces(of: currentKey)
                    let trimmedDate = currentLastModified.trimmingCharacters(in: .whitespacesAndNewlines)
                    let modifiedDate = fractionalFormatter.date(from: trimmedDate)
                        ?? plainFormatter.date(from: trimmedDate)
                    let etag = currentETag.trimmingCharacters(in: .whitespacesAndNewlines)
                    entries.append(S3ListedEntry(
                        name: name,
                        path: currentKey,
                        isDirectory: false,
                        size: currentSize,
                        modifiedDate: modifiedDate,
                        revision: etag.isEmpty ? nil : etag
                    ))
                }
                inContents = false
            }
            if element == "CommonPrefixes" {
                if currentPrefix.isEmpty {
                    isStructurallyValid = false
                } else if currentPrefix != prefix {
                    var trimmedPrefix = currentPrefix
                    while trimmedPrefix.hasSuffix("/") { trimmedPrefix.removeLast() }
                    let name = Self.lastComponentPreservingSpaces(of: trimmedPrefix)
                    if !name.isEmpty {
                        entries.append(S3ListedEntry(
                            name: name,
                            path: currentPrefix,
                            isDirectory: true,
                            size: 0,
                            modifiedDate: nil
                        ))
                    }
                }
                inCommonPrefix = false
            }
        }

        private static func lastComponentPreservingSpaces(of key: String) -> String {
            guard let slash = key.lastIndex(of: "/") else { return key }
            return String(key[key.index(after: slash)...])
        }
    }
}
