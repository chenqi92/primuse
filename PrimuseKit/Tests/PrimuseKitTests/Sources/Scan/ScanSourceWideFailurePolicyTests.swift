import Foundation
import Testing
@testable import PrimuseKit

@Suite("Scan source-wide failures")
struct ScanSourceWideFailurePolicyTests {
    @Test("A failure that belongs to one folder or file lets the scan go on")
    func ordinaryFailuresContinue() {
        #expect(ScanSourceWideFailurePolicy.action(for: nil, during: .listing) == .continueScan)
        #expect(ScanSourceWideFailurePolicy.action(for: nil, during: .fileRead) == .continueScan)
    }

    @Test("Sign-in, credential, account access and rate limits stop the walk wherever they show up")
    func accountFailuresStopTheWalk() {
        let failures: [ScanSourceWideFailure] = [.signInRejected, .credentialUnavailable, .accountAccessDenied, .rateLimited]
        for failure in failures {
            #expect(ScanSourceWideFailurePolicy.action(for: failure, during: .listing) == .stopWalk)
            #expect(ScanSourceWideFailurePolicy.action(for: failure, during: .fileRead) == .stopWalk)
        }
    }

    @Test("An exhausted download quota only stops file reads; a listing refused for it stops the walk")
    func downloadQuota() {
        #expect(ScanSourceWideFailurePolicy.action(for: .downloadQuotaExhausted, during: .fileRead) == .stopRemoteReads)
        #expect(ScanSourceWideFailurePolicy.action(for: .downloadQuotaExhausted, during: .listing) == .stopWalk)
    }
}
