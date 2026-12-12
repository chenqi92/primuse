import Foundation
import Testing
@testable import PrimuseKit

@Suite("Scan stop notices")
struct ScanNoticePolicyTests {
    private func kind(signIn: Bool = false, missing: Bool = false, transient: Bool = false) -> ScanStopKind {
        ScanNoticePolicy.kind(of: .init(requiresSignIn: signIn, isMissingFolder: missing, isTransient: transient))
    }

    @Test("Sign-in comes first, then a missing folder, then interruptions")
    func kinds() {
        #expect(kind(signIn: true, missing: true, transient: true) == .signInRequired)
        #expect(kind(missing: true, transient: true) == .folderMissing)
        #expect(kind(transient: true) == .interrupted)
        #expect(kind() == .failed)
    }

    @Test("Interruptions are logged, never notified")
    func categories() {
        #expect(ScanNoticePolicy.noticeCategory(for: .signInRequired) == .scanNeedsSignIn)
        #expect(ScanNoticePolicy.noticeCategory(for: .folderMissing) == .scanFolderMissing)
        #expect(ScanNoticePolicy.noticeCategory(for: .failed) == .scanFailed)
        #expect(ScanNoticePolicy.noticeCategory(for: .interrupted) == nil)
    }

    @Test("Interruptions while away, or just after coming back, end as interruptions")
    func interruptionWhileAway() {
        #expect(ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: false, secondsSinceReturningToForeground: nil))
        #expect(ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: true, secondsSinceReturningToForeground: 4))
        #expect(ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: true, secondsSinceReturningToForeground: 0))
    }

    @Test("An interruption long after coming back is an ordinary failure")
    func interruptionInFront() {
        #expect(!ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: true, secondsSinceReturningToForeground: nil))
        #expect(!ScanNoticePolicy.treatsAsInterruption(
            kind: .interrupted, isApplicationActive: true,
            secondsSinceReturningToForeground: ScanNoticePolicy.resumeSettleWindow
        ))
        #expect(!ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: true, secondsSinceReturningToForeground: -1))
    }

    @Test("Problems the listener has to fix are never treated as interruptions")
    func otherKinds() {
        for stop in [ScanStopKind.signInRequired, .folderMissing, .failed] {
            #expect(!ScanNoticePolicy.treatsAsInterruption(kind: stop, isApplicationActive: false, secondsSinceReturningToForeground: nil))
            #expect(!ScanNoticePolicy.treatsAsInterruption(kind: stop, isApplicationActive: true, secondsSinceReturningToForeground: 1))
        }
    }
}
