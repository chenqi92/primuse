import CryptoKit
import Foundation

/// RFC 7616 HTTP Digest Access Authentication challenge parser and header builder.
public enum HTTPDigestChallengePolicy {
    public enum Algorithm: String, Equatable, Sendable {
        case md5 = "MD5"
        case md5Sess = "MD5-sess"
        case sha256 = "SHA-256"
        case sha256Sess = "SHA-256-sess"

        public init?(token: String) {
            switch token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
            case "MD5": self = .md5
            case "MD5-SESS": self = .md5Sess
            case "SHA-256": self = .sha256
            case "SHA-256-SESS": self = .sha256Sess
            default: return nil
            }
        }

        fileprivate var preferenceRank: Int {
            switch self {
            case .sha256: 4
            case .sha256Sess: 3
            case .md5: 2
            case .md5Sess: 1
            }
        }

        fileprivate func hashHex(_ data: Data) -> String {
            switch self {
            case .md5, .md5Sess:
                return Insecure.MD5.hash(data: data)
                    .map { String(format: "%02x", $0) }
                    .joined()
            case .sha256, .sha256Sess:
                return SHA256.hash(data: data)
                    .map { String(format: "%02x", $0) }
                    .joined()
            }
        }

        fileprivate func hashHex(_ string: String) -> String {
            hashHex(Data(string.utf8))
        }

        fileprivate var isSessionVariant: Bool {
            self == .md5Sess || self == .sha256Sess
        }
    }

    public struct Challenge: Equatable, Sendable {
        public let realm: String
        public let nonce: String
        public let opaque: String?
        public let algorithm: Algorithm
        public let qopOptions: [String]
        public let isStale: Bool

        public init(
            realm: String,
            nonce: String,
            opaque: String? = nil,
            algorithm: Algorithm = .md5,
            qopOptions: [String] = [],
            isStale: Bool = false
        ) {
            self.realm = realm
            self.nonce = nonce
            self.opaque = opaque
            self.algorithm = algorithm
            self.qopOptions = qopOptions
            self.isStale = isStale
        }
    }

    public static func preferredChallenge(from response: HTTPURLResponse) -> Challenge? {
        var values: [String] = []
        for (rawKey, rawValue) in response.allHeaderFields {
            if String(describing: rawKey).caseInsensitiveCompare("WWW-Authenticate") == .orderedSame {
                values.append(String(describing: rawValue))
            }
        }
        if values.isEmpty, let single = response.value(forHTTPHeaderField: "WWW-Authenticate") {
            values.append(single)
        }
        return parseChallenges(from: values)
            .max { $0.algorithm.preferenceRank < $1.algorithm.preferenceRank }
    }

    public static func parseChallenges(from headerValues: [String]) -> [Challenge] {
        headerValues.flatMap(parseChallenges(from:))
    }

    public static func parseChallenges(from headerValue: String) -> [Challenge] {
        let items = splitTopLevelCommaItems(headerValue)
        var challenges: [Challenge] = []
        var activeParams: [String: String]?

        func flushActive() {
            guard let params = activeParams,
                  let realm = params["realm"],
                  let nonce = params["nonce"], !nonce.isEmpty else {
                activeParams = nil
                return
            }
            let rawAlgorithm = params["algorithm"] ?? "MD5"
            guard let algorithm = Algorithm(token: rawAlgorithm) else {
                activeParams = nil
                return
            }
            let qopOptions = (params["qop"] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            let stale = params["stale"]?.caseInsensitiveCompare("true") == .orderedSame
            challenges.append(Challenge(
                realm: realm,
                nonce: nonce,
                opaque: params["opaque"],
                algorithm: algorithm,
                qopOptions: qopOptions,
                isStale: stale
            ))
            activeParams = nil
        }

        for rawItem in items {
            let item = rawItem.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !item.isEmpty else { continue }
            if let (scheme, firstParam) = splitLeadingScheme(item) {
                flushActive()
                if scheme.caseInsensitiveCompare("Digest") == .orderedSame {
                    var params: [String: String] = [:]
                    if let (key, value) = parseKeyValue(firstParam) {
                        params[key] = value
                    }
                    activeParams = params
                }
            } else if activeParams != nil, let (key, value) = parseKeyValue(item) {
                activeParams?[key] = value
            }
        }
        flushActive()
        return challenges
    }

    public static func authorizationHeader(
        for challenge: Challenge,
        username: String,
        password: String,
        method: String,
        url: URL,
        body: Data? = nil,
        nonceCount: UInt32 = 1,
        cnonce: String? = nil
    ) -> String? {
        let selectedQop: String?
        if challenge.qopOptions.isEmpty {
            selectedQop = nil
        } else if challenge.qopOptions.contains("auth") {
            selectedQop = "auth"
        } else if challenge.qopOptions.contains("auth-int") {
            selectedQop = "auth-int"
        } else {
            return nil
        }

        let clientNonce = cnonce ?? makeClientNonce()
        let digestURI = requestDigestURI(for: url)
        let algorithm = challenge.algorithm
        let baseHA1 = algorithm.hashHex("\(username):\(challenge.realm):\(password)")
        let ha1 = algorithm.isSessionVariant
            ? algorithm.hashHex("\(baseHA1):\(challenge.nonce):\(clientNonce)")
            : baseHA1

        let normalizedMethod = method.isEmpty ? "GET" : method.uppercased()
        let ha2: String
        if selectedQop == "auth-int" {
            let bodyHash = algorithm.hashHex(body ?? Data())
            ha2 = algorithm.hashHex("\(normalizedMethod):\(digestURI):\(bodyHash)")
        } else {
            ha2 = algorithm.hashHex("\(normalizedMethod):\(digestURI)")
        }

        let ncHex = String(format: "%08x", max(1, nonceCount))
        let responseDigest: String
        if let selectedQop {
            responseDigest = algorithm.hashHex(
                "\(ha1):\(challenge.nonce):\(ncHex):\(clientNonce):\(selectedQop):\(ha2)"
            )
        } else {
            responseDigest = algorithm.hashHex("\(ha1):\(challenge.nonce):\(ha2)")
        }

        var fields = [
            "username=\"\(escapeQuoted(username))\"",
            "realm=\"\(escapeQuoted(challenge.realm))\"",
            "nonce=\"\(escapeQuoted(challenge.nonce))\"",
            "uri=\"\(escapeQuoted(digestURI))\"",
            "response=\"\(responseDigest)\"",
            "algorithm=\(algorithm.rawValue)",
        ]
        if let opaque = challenge.opaque {
            fields.append("opaque=\"\(escapeQuoted(opaque))\"")
        }
        if let selectedQop {
            fields.append("qop=\(selectedQop)")
            fields.append("nc=\(ncHex)")
            fields.append("cnonce=\"\(escapeQuoted(clientNonce))\"")
        } else if algorithm.isSessionVariant {
            fields.append("cnonce=\"\(escapeQuoted(clientNonce))\"")
        }
        return "Digest " + fields.joined(separator: ", ")
    }

    public static func basicCredentials(
        fromAuthorizationHeader header: String?
    ) -> (username: String, password: String)? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              header.count > 6,
              header.prefix(6).lowercased() == "basic " else {
            return nil
        }
        let encoded = String(header.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let decodedData = Data(base64Encoded: encoded),
              let decoded = String(data: decodedData, encoding: .utf8),
              let colon = decoded.firstIndex(of: ":") else {
            return nil
        }
        return (String(decoded[..<colon]), String(decoded[decoded.index(after: colon)...]))
    }

    public static func extractDigestNonce(fromAuthorizationHeader header: String?) -> String? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              header.count > 7,
              header.prefix(7).lowercased() == "digest " else {
            return nil
        }
        let body = String(header.dropFirst(7))
        for item in splitTopLevelCommaItems(body) {
            if let (key, value) = parseKeyValue(item), key == "nonce" {
                return value
            }
        }
        return nil
    }

    public static func requestDigestURI(for url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let encodedPath = components?.percentEncodedPath ?? url.path
        let path = encodedPath.isEmpty ? "/" : encodedPath
        if let query = components?.percentEncodedQuery {
            return "\(path)?\(query)"
        }
        return path
    }

    private static func makeClientNonce() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func escapeQuoted(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count)
        for char in value {
            if char == "\\" || char == "\"" { escaped.append("\\") }
            escaped.append(char)
        }
        return escaped
    }

    private static func splitTopLevelCommaItems(_ input: String) -> [String] {
        var items: [String] = []
        var current = ""
        var inQuotes = false
        var isEscaped = false
        for char in input {
            if isEscaped {
                current.append(char)
                isEscaped = false
                continue
            }
            if char == "\\" && inQuotes {
                current.append(char)
                isEscaped = true
                continue
            }
            if char == "\"" {
                inQuotes.toggle()
                current.append(char)
                continue
            }
            if char == "," && !inQuotes {
                items.append(current)
                current = ""
                continue
            }
            current.append(char)
        }
        if !current.isEmpty { items.append(current) }
        return items
    }

    private static func splitLeadingScheme(_ item: String) -> (scheme: String, remainder: String)? {
        var index = item.startIndex
        while index < item.endIndex {
            let char = item[index]
            if char.isWhitespace {
                let scheme = String(item[..<index])
                let rest = item[index...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !scheme.isEmpty, !scheme.contains("=") else { return nil }
                return (scheme, rest)
            }
            if char == "=" || char == "\"" {
                return nil
            }
            index = item.index(after: index)
        }
        return (item, "")
    }

    private static func parseKeyValue(_ raw: String) -> (key: String, value: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let eq = trimmed.firstIndex(of: "=") else { return nil }
        let key = trimmed[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        var value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count >= 2, value.first == "\"", value.last == "\"" {
            value.removeFirst()
            value.removeLast()
            var unescaped = ""
            var escaping = false
            for char in value {
                if escaping {
                    unescaped.append(char)
                    escaping = false
                } else if char == "\\" {
                    escaping = true
                } else {
                    unescaped.append(char)
                }
            }
            return (key, unescaped)
        }
        return (key, value)
    }
}
