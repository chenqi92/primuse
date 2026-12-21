import Foundation
import Testing
@testable import PrimuseKit

struct PalveniFamilyAPITests {
    typealias API = PalveniFamilyAPI

    private func client() throws -> API {
        try API(controlURL: "https://control.example/connect/", token: "fixture", deviceID: "device_17")
    }

    private func pairingCode() throws -> API.PairingCode {
        try JSONDecoder().decode(API.PairingCode.self, from: Data(
            #"{"id":"mine","code":"ABCD-EFGH-2345-6789","expiresAt":4102444800}"#.utf8
        ))
    }

    private func snapshot(invites: String, linked: Bool = false) throws -> API.Snapshot {
        let payload = """
        {"invites":[\(invites)],"received":[],"certificates":["guest-cert"],"webLinked":\(linked)}
        """
        return try JSONDecoder().decode(API.Snapshot.self, from: Data(payload.utf8))
    }

    @Test func onlyThisDevicesActiveWebsiteCodeCanBeConfirmedOrCancelled() throws {
        let code = try pairingCode()
        let api = try client()
        let other = #"{"id":"other","kind":"web","services":[],"claimant":"Other","expiresAt":4102444800}"#
        let waiting = try snapshot(invites: """
        \(other),{"id":"mine","kind":"web","services":[],"expiresAt":4102444800}
        """)
        #expect(code.status(in: waiting) == .waiting)
        #expect(throws: API.Failure.self) { try code.request(api, in: waiting, confirm: true) }
        let cancel = try code.request(api, in: waiting, confirm: false)
        #expect(cancel.url?.absoluteString == "https://control.example/connect/v1/family/invites/mine")
        #expect(cancel.httpMethod == "DELETE")
        let claimed = try snapshot(invites: """
        \(other),{"id":"mine","kind":"web","services":[],"claimant":"My account","expiresAt":4102444800}
        """)
        #expect(code.status(in: claimed) == .confirm("My account"))
        let confirm = try code.request(api, in: claimed, confirm: true)
        #expect(confirm.url?.absoluteString == "https://control.example/connect/v1/family/invites/mine/approve")
        #expect(confirm.httpMethod == "POST")
        #expect(confirm.httpBody == Data("{}".utf8))
        #expect(code.status(in: claimed, now: Date(timeIntervalSince1970: 4_102_444_800)) == .ended)
        #expect(claimed.certificates == ["guest-cert"])
    }

    @Test func memberDeviceOrUnrelatedPairingRequestsCannotBeActedOn() throws {
        let code = try pairingCode()
        let api = try client()
        let mine = #"{"id":"mine","kind":"web","services":[],"claimant":"Site","expiresAt":4102444800}"#
        let states = try [
            snapshot(invites: mine, linked: true),
            snapshot(invites: mine.replacingOccurrences(of: "mine", with: "other")),
            snapshot(invites: mine.replacingOccurrences(of: "web", with: "member")),
            snapshot(invites: mine.replacingOccurrences(of: "web", with: "app")),
            snapshot(invites: mine.replacingOccurrences(of: "[]", with: #"["music"]"#)),
            snapshot(invites: mine.replacingOccurrences(of: "4102444800", with: "1")),
            snapshot(invites: "")
        ]
        for state in states {
            #expect(code.status(in: state) == .ended)
            #expect(throws: API.Failure.self) { try code.request(api, in: state, confirm: true) }
            #expect(throws: API.Failure.self) { try code.request(api, in: state, confirm: false) }
        }
    }

    @Test func claimUsesCurrentDeviceAndNeverAcceptsShortEnrollmentCode() throws {
        let api = try client()
        let request = try api.claimRequest("abcd- efgh 2345 6789")
        let decoded = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
        #expect(decoded == ["code": "ABCD-EFGH-2345-6789", "deviceId": "device_17"])
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        #expect(request.httpShouldHandleCookies == false)
        #expect(throws: API.Failure.self) { try api.claimRequest("abcd-efgh") }
        #expect(throws: API.Failure.self) { try api.resource("family/invites", "../me") }
    }

    private func family(claims: String?, received: [String] = []) throws -> API.Snapshot {
        let shares: [[String: Any]] = received.map { ["id": $0, "nodeId": "node", "granteeName": "guest", "services": ["music"]] }
        var body: [String: Any] = [
            "invites": [], "shares": [], "received": shares, "webLinked": false, "certificates": ["other-cert"]
        ]
        if let claims { body["claims"] = try JSONSerialization.jsonObject(with: Data(claims.utf8)) }
        return try JSONDecoder().decode(API.Snapshot.self, from: JSONSerialization.data(withJSONObject: body))
    }

    @Test func onlyTheClaimedInvitationAndItsReceivedShareConfirmAccess() throws {
        var receipt = API.ClaimReceipt(id: "mine")
        let waiting = #"[{"id":"other","shareId":"s2"},{"id":"mine","shareId":null}]"#
        receipt.update(from: try family(claims: waiting, received: ["s2"]))
        #expect(receipt.status == .pending)
        let granted = #"[{"id":"mine","shareId":"s1"}]"#
        receipt.update(from: try family(claims: granted, received: ["s1", "s2"]))
        #expect(receipt.status == .approved)
        receipt.update(from: try family(claims: granted, received: ["s2"]))
        #expect(receipt.status == .ended)
    }

    @Test func cancelledPendingAndWithdrawnApprovedClaimsClearEvenWithOtherGrants() throws {
        for share in ["null", #""s1""#] {
            var receipt = API.ClaimReceipt(id: "mine")
            receipt.update(from: try family(claims: #"[{"id":"mine","shareId":\#(share)}]"#, received: ["s1"]))
            #expect(receipt.status != .ended)
            receipt.update(from: try family(claims: #"[{"id":"other","shareId":"s2"}]"#, received: ["s2"]))
            #expect(receipt.status == .ended)
        }
    }

    @Test func olderServersStopPollingWithoutInferringApprovalFromTheReceivedList() throws {
        let start = Date(timeIntervalSince1970: 100)
        var receipt = API.ClaimReceipt(id: "mine", now: start)
        let legacy = try family(claims: nil, received: ["other"])
        receipt.update(from: legacy, now: start)
        #expect(receipt.status == .pending)
        let deadline = start.addingTimeInterval(30)
        receipt.update(from: legacy, now: Date(timeIntervalSinceReferenceDate: deadline.timeIntervalSinceReferenceDate.nextDown))
        #expect(receipt.status == .pending)
        receipt.update(from: legacy, now: deadline)
        #expect(receipt.status == .ended)
        var late = API.ClaimReceipt(id: "late", now: start)
        late.update(from: legacy, now: start.addingTimeInterval(31))
        #expect(late.status == .ended)
        var cancelled = API.ClaimReceipt(id: "cancelled", now: start)
        cancelled.update(from: try family(claims: "[]"), now: start)
        #expect(cancelled.status == .ended)
    }

    @Test func pairingCreatesOnlyAWebsiteCodeWithoutSendingNodeOrServicePermissions() throws {
        let request = try client().pairingRequest()
        #expect(request.url?.absoluteString == "https://control.example/connect/v1/family/invites")
        #expect(request.httpMethod == "POST")
        let decoded = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
        #expect(decoded == ["kind": "web"])
    }
}

extension PalveniFamilyAPITests {
    @Test func appCodesAreSeparateFromWebsiteInvitationsAndOnlyAcceptPlainCodes() throws {
        #expect(API.accessCode(" me abcd-efgh-2345-6789 ") == "ME-ABCD-EFGH-2345-6789")
        #expect(API.accessCode("shabcdefgh23456789") == "SH-ABCD-EFGH-2345-6789")
        for code in ["https://example.invalid/ME-ABCD-EFGH-2345-6789", "ME-12345678",
                     "ABCD-EFGH-2345-6789", "XX-ABCD-EFGH-2345-6789", "SH-ＡBCD-EFGH-2345-6789"] {
            #expect(API.accessCode(code) == nil)
        }
        let api = try client()
        #expect(throws: API.Failure.self) { try api.claimRequest("ME-ABCD-EFGH-2345-6789") }
        let req = try api.accessRequest(.init(op: "guest", presenceKey: "key", nodeId: "n", services: ["books"], days: 7))
        #expect(req.url?.absoluteString == "https://control.example/connect/v1/family/access")
        #expect(req.httpMethod == "POST")
        let body = try JSONSerialization.jsonObject(with: #require(req.httpBody)) as? [String: Any]
        #expect(body?["nodeId"] as? String == "n")
        #expect(body?["services"] as? [String] == ["books"])
        #expect(body?["op"] as? String == "guest")
        #expect(body?["code"] == nil)
    }

    @Test func signedApprovalBindsModeDeviceAndChallengeAndExpires() throws {
        let key = String(repeating: "ab", count: 32)
        let json = """
        {"id":"fa_1","personal":true,"presenceKey":"\(key)","deviceKey":"\(key)",
        "expiresAt":1000,"comparison":"023456","challenge":"approval_abc",
        "targets":[{"id":"n","name":"NAS","locked":false,"services":[{"id":"m","name":"Music","kind":"http"}]}]}
        """
        let decode = { (text: String) in try JSONDecoder().decode(API.Access.Request.self, from: Data(text.utf8)) }
        let before = Date(timeIntervalSince1970: 999)
        let request = try decode(json)
        let payload = try request.approvalMessage(now: before)
        #expect(String(decoding: payload, as: UTF8.self) == "palveni-connect/access/v1|ME|fa_1|\(key)|023456|approval_abc")
        let guest = try decode(json.replacingOccurrences(of: "true", with: "false"))
        #expect(try guest.approvalMessage(now: before) != payload)
        #expect(throws: API.Failure.self) { try request.approvalMessage(now: Date(timeIntervalSince1970: 1000)) }
        let tampered = try decode(json.replacingOccurrences(of: "approval_abc", with: "approval_abc|test"))
        #expect(throws: API.Failure.self) { try tampered.approvalMessage(now: before) }
    }

    @Test func handoffReceiptsWaitForLockedNodesAndIgnoreOtherRequests() throws {
        let partial = try family(claims: #"[{"id":"fa_1_0","shareId":"s"},{"id":"fa_1_1"}]"#, received: ["s"])
        #expect(partial.accessStatus("fa_1") == .pending)
        let confirmed = try family(claims: #"[{"id":"fa_1_0","shareId":"s"}]"#, received: ["s"])
        #expect(confirmed.accessStatus("fa_1") == .approved)
        #expect(confirmed.accessStatus("fa_12") == .ended)
        let revoked = try family(claims: #"[{"id":"fa_1_0","shareId":"s"}]"#, received: [])
        #expect(revoked.accessStatus("fa_1") == .ended)
    }
}
