import Foundation

/// Each request is bound to the active Connect session and its own registered device.
public struct PalveniFamilyAPI: Sendable {
    fileprivate struct PairingRecord: Decodable, Sendable {
        let id: String
        let kind: String
        let nodeId: String?
        let services: [String]
        let expiresAt: UInt64
        let accessUntil: UInt64?
        let claimant: String?
        let deviceKey: String?
    }

    fileprivate struct ReceivedShare: Decodable, Sendable {
        let id: String
    }

    public struct Snapshot: Decodable, Sendable {
        fileprivate let invites: [PairingRecord]
        public let webLinked: Bool
        public let certificates: [String]
        fileprivate let received: [ReceivedShare]
        fileprivate let claims: [DeviceClaim]?
    }

    fileprivate struct DeviceClaim: Decodable, Sendable {
        let id: String
        let shareId: String?
    }

    public struct ClaimReceipt: Sendable {
        public enum Status: Equatable, Sendable {
            case pending, approved, ended
        }

        public let id: String
        public private(set) var status: Status = .pending
        private let legacyDeadline: Date

        init(id: String, now: Date = Date()) {
            self.id = id
            legacyDeadline = now.addingTimeInterval(30)
        }

        public mutating func update(from snapshot: Snapshot, now: Date = Date()) {
            guard status != .ended else { return }
            guard let claims = snapshot.claims else {
                // Older servers cannot identify the grant. Briefly refresh the list without guessing approval.
                if status != .pending || now.timeIntervalSinceReferenceDate >= legacyDeadline.timeIntervalSinceReferenceDate {
                    status = .ended
                }
                return
            }
            guard let claim = claims.first(where: { $0.id == id }) else {
                status = .ended
                return
            }
            guard let shareID = claim.shareId else {
                status = .pending
                return
            }
            status = !shareID.isEmpty && snapshot.received.contains(where: { $0.id == shareID })
                ? .approved : .ended
        }
    }

    public struct PairingCode: Decodable, Sendable {
        public enum Status: Equatable, Sendable {
            case waiting, confirm(String), ended
        }

        private let id: String
        public let code: String
        public let expiresAt: UInt64

        // A different device on this account may also have started pairing.
        public func status(in snapshot: Snapshot, now: Date = Date()) -> Status {
            let seconds = now.timeIntervalSince1970
            guard !snapshot.webLinked, Double(expiresAt) > seconds,
                  let record = snapshot.invites.first(where: { $0.id == id }),
                  record.kind == "web", Double(record.expiresAt) > seconds,
                  record.nodeId == nil, record.services.isEmpty,
                  record.accessUntil == nil, record.deviceKey == nil else { return .ended }
            guard let name = record.claimant, !name.isEmpty else { return .waiting }
            return .confirm(name)
        }

        func request(_ api: PalveniFamilyAPI, in snapshot: Snapshot, confirm: Bool) throws -> URLRequest {
            let state = status(in: snapshot)
            guard state != .ended else { throw Failure.invalid }
            let url = try api.resource("family/invites", id)
            if !confirm { return api.request(url, method: "DELETE") }
            guard case .confirm = state else { throw Failure.invalid }
            return try api.post(url.appending(path: "approve"), [String: String]())
        }
    }

    public enum Failure: Error, Sendable {
        case invalid, unavailable, expired, conflict, request
    }

    private let base: URL
    private let sessionToken: String
    private let deviceID: String

    public init(controlURL: String, token: String?, deviceID: String?) throws {
        guard let base = URL(string: controlURL), base.host != nil,
              base.scheme == "https" || base.scheme == "http",
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              let token, !token.isEmpty, let deviceID, !deviceID.isEmpty else { throw Failure.expired }
        self.base = base.appending(path: "v1")
        sessionToken = token
        self.deviceID = deviceID
    }

    public static func normalizedCode(_ text: String) -> String? {
        let compact = text.filter { !$0.isWhitespace && $0 != "-" }
        guard compact.utf8.count == 16, compact.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        let symbols = Array(compact.uppercased())
        return stride(from: 0, to: 16, by: 4).map { String(symbols[$0..<($0 + 4)]) }.joined(separator: "-")
    }

    public func snapshot() async throws -> Snapshot {
        let url = base.appending(path: "family").appending(queryItems: [URLQueryItem(name: "deviceId", value: deviceID)])
        return try await decoded(request(url), as: Snapshot.self)
    }

    public func createPairingCode() async throws -> PairingCode {
        try await decoded(pairingRequest(), as: PairingCode.self)
    }

    func pairingRequest() throws -> URLRequest {
        try post(base.appending(path: "family/invites"), ["kind": "web"])
    }

    public func claim(_ code: String) async throws -> ClaimReceipt {
        struct Receipt: Decodable { let id: String }
        let response = try await decoded(claimRequest(code), as: Receipt.self)
        guard !response.id.isEmpty else { throw Failure.request }
        return ClaimReceipt(id: response.id)
    }

    public func confirmPairing(_ code: PairingCode, in snapshot: Snapshot) async throws {
        _ = try await send(code.request(self, in: snapshot, confirm: true))
    }

    public func cancelPairing(_ code: PairingCode, in snapshot: Snapshot) async throws {
        _ = try await send(code.request(self, in: snapshot, confirm: false))
    }

    func claimRequest(_ code: String) throws -> URLRequest {
        guard let normalized = Self.normalizedCode(code) else { throw Failure.invalid }
        return try post(base.appending(path: "family/claim"), ["code": normalized, "deviceId": deviceID])
    }

    func resource(_ path: String, _ id: String) throws -> URL {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            throw Failure.invalid
        }
        return base.appending(path: path).appending(component: id)
    }

    private func request(_ url: URL, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    private func post(_ url: URL, _ body: some Encodable) throws -> URLRequest {
        var request = request(url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func decoded<T: Decodable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        try JSONDecoder().decode(type, from: await send(request))
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw Failure.request }
        switch http.statusCode {
        case 200..<300: return data
        case 401: throw Failure.expired
        case 404, 405: throw request.httpMethod == "GET" ? Failure.unavailable : Failure.invalid
        case 400, 403, 410: throw Failure.invalid
        case 409: throw Failure.conflict
        default: throw Failure.request
        }
    }

    // Never forward a session, activation code or device certificate to a redirected URL.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}

// MARK: - Device-scoped app access

extension PalveniFamilyAPI {
    public struct Access: Decodable, Sendable {
        public struct Service: Decodable, Identifiable, Sendable {
            public let id, name, kind: String
        }
        public struct Node: Decodable, Identifiable, Sendable {
            public let id, name: String
            public let locked: Bool?
            public let services: [Service]
        }
        public struct Request: Decodable, Identifiable, Sendable {
            public let id, presenceKey: String
            public let personal: Bool
            public let expiresAt: UInt64
            public let accessUntil: UInt64?
            public let targets: [Node]
            public let comparison, challenge, deviceKey, deviceName, app, account: String?

            public func approvalMessage(now: Date = Date()) throws -> Data {
                guard Double(expiresAt) > now.timeIntervalSince1970, id.hasPrefix("fa_"),
                      let deviceKey, deviceKey.utf8.count == 64, deviceKey.allSatisfy(\.isHexDigit),
                      let comparison, comparison.utf8.count == 6,
                      comparison.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let challenge, challenge.hasPrefix("approval_"),
                      !targets.isEmpty, personal || targets.count == 1,
                      targets.allSatisfy({ !$0.services.isEmpty && $0.locked != nil }),
                      [id, challenge].allSatisfy({ field in
                          field.utf8.count <= 128 && field.allSatisfy {
                              $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
                          }
                      }) else { throw Failure.invalid }
                let purpose = personal ? "ME" : "SH"
                return Data("palveni-connect/access/v1|\(purpose)|\(id)|\(deviceKey)|\(comparison)|\(challenge)".utf8)
            }
        }
        public struct Check: Decodable, Identifiable, Sendable {
            public let id, comparison: String
            public let personal: Bool
            public let expiresAt: UInt64
        }
        public struct Grant: Decodable, Identifiable, Sendable {
            public let id, node, deviceName, account: String
            public let app: String?
            public let services: [String]
            public let accessUntil: UInt64?
        }
        public let nodes: [Node]
        public let incoming: [Check]
        public let outgoing: [Request]
        public let grants: [Grant]
    }

    public struct AccessReply: Decodable, Sendable {
        public let id: String
        public let code: String?
        public let expiresAt: UInt64?
        public let alreadyOwner: Bool
    }

    public static func accessCode(_ text: String) -> String? {
        guard text.utf8.count <= 64, text.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let compact = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        let prefix = String(compact.prefix(2))
        guard compact.count == 18, prefix == "ME" || prefix == "SH",
              let code = normalizedCode(String(compact.dropFirst(2))) else { return nil }
        return prefix + "-" + code
    }

    public func access() async throws -> Access {
        try await decoded(request(base.appending(path: "family/access")), as: Access.self)
    }

    struct AccessAction: Encodable {
        let op: String
        var id: String?
        var presenceKey: String?
        var code: String?
        var nodeId: String?
        var services: [String]?
        var days: Int?
        var signature: String?
        var presenceSignature: String?
    }

    func accessRequest(_ action: AccessAction) throws -> URLRequest {
        try post(base.appending(path: "family/access"), action)
    }

    private func submit(_ action: AccessAction) async throws -> AccessReply {
        try await decoded(accessRequest(action), as: AccessReply.self)
    }

    public func personalCode(presenceKey: String) async throws -> AccessReply {
        try await submit(AccessAction(op: "personal", presenceKey: presenceKey))
    }

    public func guestCode(presenceKey: String, node: String, services: Set<String>, days: Int) async throws -> AccessReply {
        guard !node.isEmpty, !services.isEmpty, !services.contains("*"), [0, 1, 7, 30].contains(days) else {
            throw Failure.invalid
        }
        return try await submit(AccessAction(op: "guest", presenceKey: presenceKey, nodeId: node,
                                             services: services.sorted(), days: days))
    }

    public func claimAccess(_ text: String) async throws -> AccessReply {
        guard let code = Self.accessCode(text) else { throw Failure.invalid }
        return try await submit(AccessAction(op: "claim", code: code))
    }

    public func approveAccess(_ id: String, signature: String, presenceSignature: String) async throws {
        _ = try await submit(AccessAction(op: "confirm", id: id, signature: signature, presenceSignature: presenceSignature))
    }

    public func cancelAccess(_ id: String) async throws {
        _ = try await submit(AccessAction(op: "cancel", id: id))
    }

    public func revokeAccess(_ id: String) async throws {
        _ = try await submit(AccessAction(op: "revoke", id: id))
    }

    public func cancelNodeRequest(_ id: String) async throws {
        guard id.hasPrefix("fa_") else { throw Failure.invalid }
        _ = try await send(request(resource("family/invites", id), method: "DELETE"))
    }
}

extension PalveniFamilyAPI.Snapshot {
    public var lockedRequests: [String] {
        invites.filter { $0.id.hasPrefix("fa_") && $0.deviceKey != nil }.map(\.id)
    }

    public func accessStatus(_ id: String) -> PalveniFamilyAPI.ClaimReceipt.Status {
        guard id.hasPrefix("fa_"), let claims else { return .ended }
        let matches = claims.filter { $0.id.hasPrefix(id + "_") }
        guard !matches.isEmpty else { return .ended }
        if matches.contains(where: { $0.shareId == nil }) { return .pending }
        return matches.allSatisfy { claim in received.contains { $0.id == claim.shareId } } ? .approved : .ended
    }
}
