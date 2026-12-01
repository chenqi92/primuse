import XCTest
@testable import Primuse

/// 歌词写入、替换、删除等到时限还没完成时，用户看到的应该是「连接超时」，
/// 而不是取消错误那句看不懂的通用描述。
@MainActor
final class LyricsWritebackFailureTextTests: XCTestCase {
    private var timeoutText: String { String(localized: "error_connection_timeout") }

    func testAWriteThatRanOutOfTimeIsReportedAsATimeout() {
        XCTAssertEqual(
            LyricsWriteback.failureDescription(CancellationError(), isSaveCancelled: false),
            timeoutText
        )
        XCTAssertFalse(timeoutText.isEmpty)
        XCTAssertNotEqual(timeoutText, "error_connection_timeout", "The text must come from the string table.")
    }

    func testASaveTheUserCancelledIsNotCalledATimeout() {
        XCTAssertNotEqual(
            LyricsWriteback.failureDescription(CancellationError(), isSaveCancelled: true),
            timeoutText
        )
    }

    func testOtherFailuresKeepTheirOwnDescription() {
        let refused = URLError(.cannotConnectToHost)
        XCTAssertEqual(
            LyricsWriteback.failureDescription(refused, isSaveCancelled: false),
            SourceErrorPresentation.userFacingDescription(refused)
        )
        XCTAssertEqual(
            LyricsWriteback.failureDescription(URLError(.timedOut), isSaveCancelled: false),
            timeoutText
        )
    }
}
