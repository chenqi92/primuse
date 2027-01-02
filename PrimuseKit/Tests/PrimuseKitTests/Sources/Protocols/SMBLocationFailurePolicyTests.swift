import Foundation
import Testing
@testable import PrimuseKit

@Suite("SMB location failures")
struct SMBLocationFailurePolicyTests {
    private let posix = NSPOSIXErrorDomain
    private func code(_ value: POSIXErrorCode) -> Int { Int(value.rawValue) }

    @Test("A lost reply never replays a deletion at a potentially reused path")
    func lostReplyAfterDelete() {
        for failure in [POSIXErrorCode.ETIMEDOUT, .ENODATA, .ECONNRESET, .EPIPE, .ENOTCONN] {
            for cooling in [false, true] {
                #expect(SMBLocationFailurePolicy.firstFailure(
                    errorDomain: posix, errorCode: code(failure), operation: "delete", coolingDown: cooling
                ) == .invalidateAndFail)
            }
            #expect(SMBLocationFailurePolicy.firstFailure(
                errorDomain: posix, errorCode: code(failure), operation: "read", coolingDown: false
            ) == .reconnectAndRetry)
        }
        #expect(SMBLocationFailurePolicy.firstFailure(
            errorDomain: posix, errorCode: code(.EACCES), operation: "delete", coolingDown: false
        ) == .fail)
    }

    @Test("An empty reply reconnects once, but not while the location is cooling down")
    func emptyReplyReconnectsOnlyOutsideCooldown() {
        #expect(SMBLocationFailurePolicy.firstFailure(
            errorDomain: posix, errorCode: code(.ENODATA), coolingDown: false
        ) == .reconnectAndRetry)
        #expect(SMBLocationFailurePolicy.firstFailure(
            errorDomain: posix, errorCode: code(.ENODATA), coolingDown: true
        ) == .failUnreadable)
    }

    @Test("Transport errors reconnect; a plain answer from the server does not")
    func classifiesFirstFailures() {
        for transport in [POSIXErrorCode.ECONNRESET, .EPIPE, .ENOTCONN, .ETIMEDOUT, .ECONNABORTED, .ENETUNREACH] {
            #expect(SMBLocationFailurePolicy.firstFailure(
                errorDomain: posix, errorCode: code(transport), coolingDown: true
            ) == .reconnectAndRetry)
        }
        for answer in [POSIXErrorCode.ENOENT, .EACCES, .EEXIST] {
            #expect(SMBLocationFailurePolicy.firstFailure(
                errorDomain: posix, errorCode: code(answer), coolingDown: false
            ) == .fail)
        }
        #expect(SMBLocationFailurePolicy.firstFailure(
            errorDomain: NSURLErrorDomain, errorCode: NSURLErrorTimedOut, coolingDown: false
        ) == .fail)
    }

    @Test("Empty reply followed by not-found on a fresh session is an ordinary answer and keeps the new session")
    func emptyReplyThenNotFoundKeepsSession() {
        // 写回旁挂文件前对还不存在的文件问一句：新会话上答「没有」是正常结果，不是读不了，也不再断开刚建好的会话。
        let outcome = SMBLocationFailurePolicy.retryFailure(
            errorDomain: posix, errorCode: code(.ENOENT), firstWasEmptyReply: true
        )
        #expect(outcome.invalidatesConnection == false)
        #expect(outcome.isUnreadableLocation == false)
        #expect(outcome.recordsCooldown == false)
    }

    @Test("A second empty reply on a fresh session marks the location unreadable without dropping the session")
    func emptyReplyTwiceIsUnreadable() {
        let outcome = SMBLocationFailurePolicy.retryFailure(
            errorDomain: posix, errorCode: code(.ENODATA), firstWasEmptyReply: true
        )
        #expect(outcome.invalidatesConnection == false)
        #expect(outcome.isUnreadableLocation)
        #expect(outcome.recordsCooldown)
    }

    @Test("A not-found retry after a dropped connection is an ordinary missing path, not a broken session")
    func transportThenNotFound() {
        let outcome = SMBLocationFailurePolicy.retryFailure(
            errorDomain: posix, errorCode: code(.ENOENT), firstWasEmptyReply: false
        )
        #expect(outcome.invalidatesConnection == false)
        #expect(outcome.isUnreadableLocation == false)
        #expect(outcome.recordsCooldown == false)
    }

    @Test("A retry that fails on the transport again drops the new session")
    func retryTransportFailureInvalidates() {
        let outcome = SMBLocationFailurePolicy.retryFailure(
            errorDomain: posix, errorCode: code(.ECONNRESET), firstWasEmptyReply: true
        )
        #expect(outcome.invalidatesConnection)
        #expect(!outcome.isUnreadableLocation)
        // 不认识的错误照旧保守地断开。
        #expect(SMBLocationFailurePolicy.retryFailure(
            errorDomain: posix, errorCode: code(.EIO), firstWasEmptyReply: true
        ).invalidatesConnection)
    }

    @Test("The cooldown ledger is per operation and location, expires, and stays bounded")
    func ledgerCooldown() {
        var ledger = SMBLocationCooldownLedger(capacity: 2, cooldown: 60)
        let start = Date(timeIntervalSince1970: 1_000)
        ledger.recordUnreadable(operation: "list", location: "/Share/Albums/A", now: start)
        #expect(ledger.isCoolingDown(operation: "list", location: "/share/albums/a/", now: start.addingTimeInterval(30)))
        #expect(!ledger.isCoolingDown(operation: "download", location: "/Share/Albums/A", now: start))
        #expect(!ledger.isCoolingDown(operation: "list", location: "/Share/Albums/A", now: start.addingTimeInterval(61)))
        ledger.recordUnreadable(operation: "list", location: "/b", now: start)
        ledger.recordUnreadable(operation: "list", location: "/c", now: start)
        #expect(ledger.count == 2)
        #expect(!ledger.isCoolingDown(operation: "list", location: "/Share/Albums/A", now: start))
        ledger.forget(operation: "list", location: "/b")
        #expect(!ledger.isCoolingDown(operation: "list", location: "/b", now: start))
    }

    @Test("Location fingerprints carry no path text and are stable")
    func fingerprintIsSanitized() {
        let path = "/共享文件/音乐/华语/某张专辑 "
        let described = RemoteLocationFingerprint.describe(path)
        #expect(!described.contains("共享"))
        #expect(!described.contains("专辑"))
        #expect(described.contains("depth=4"))
        #expect(described.contains("nonASCII"))
        #expect(described.contains("trailingSpace"))
        #expect(RemoteLocationFingerprint.key(path) == RemoteLocationFingerprint.key(path + "/"))
        #expect(RemoteLocationFingerprint.key("/a/b") != RemoteLocationFingerprint.key("/a/c"))
        #expect(RemoteLocationFingerprint.describe("/Music/x.").contains("trailingDot"))
    }
}
