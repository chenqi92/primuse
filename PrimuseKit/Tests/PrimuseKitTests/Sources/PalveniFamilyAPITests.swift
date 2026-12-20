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
