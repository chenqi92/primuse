import XCTest
import PrimuseKit
@testable import Primuse

/// 调试开关 `PRIMUSE_DEBUG_SCAN_SOURCE` 按名字或 id 前缀找源:名字完全相同的优先,前缀太短不算,找不到为 nil。
@MainActor
final class DebugScanSourceAtLaunchTests: XCTestCase {
    private func source(_ id: String, _ name: String) -> MusicSource {
        MusicSource(id: id, name: name, type: .navidrome, host: "https://nav.example.invalid", username: "u")
    }

    func testANameWinsOverAnIDPrefixAndShortPrefixesDoNotMatch() {
        let sources = [source("abcdef-1111", "Synthetic One"), source("123456-2222", "abcdef")]
        XCTAssertEqual(DebugScanSourceAtLaunch.matchingSource("Synthetic One", in: sources)?.id, "abcdef-1111")
        XCTAssertEqual(
            DebugScanSourceAtLaunch.matchingSource(" abcdef ", in: sources)?.id, "123456-2222",
            "an exact name wins over an id prefix"
        )
        XCTAssertEqual(DebugScanSourceAtLaunch.matchingSource("123456", in: sources)?.id, "123456-2222")
        XCTAssertNil(DebugScanSourceAtLaunch.matchingSource("12345", in: sources), "prefixes under six characters")
        XCTAssertNil(DebugScanSourceAtLaunch.matchingSource("", in: sources))
        XCTAssertNil(DebugScanSourceAtLaunch.matchingSource("missing-source", in: sources))
    }
}
