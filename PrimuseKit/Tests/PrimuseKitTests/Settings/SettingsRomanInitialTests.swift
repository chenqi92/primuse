import XCTest
@testable import PrimuseKit

final class SettingsRomanInitialTests: XCTestCase {
    func testPhoneticShortcutsAndFullMatchesCanCoexist() {
        let index = SettingsSearchIndex(documents: [
            .init(id: "audio", title: "音频缓存", path: "本地"),
            .init(id: "lock", title: "锁屏歌词", path: "显示"),
            .init(id: "exact", title: "YPHC", path: "其他"),
            .init(id: "english", title: "Sync Playback Gain Control", path: "General")
        ])
        XCTAssertEqual(index.search("ｙｐＨＣ"), ["exact", "audio"])
        XCTAssertEqual(index.search("spgc"), ["lock"])
        XCTAssertEqual(index.search("yin pin huan cun"), ["audio"])
        XCTAssertFalse(index.search("s").contains("audio"))
        XCTAssertTrue(index.search("...").isEmpty)
    }

    func testLatinAcronymsRemainIntactAheadOfChineseInitials() {
        let index = SettingsSearchIndex(documents: [
            .init(id: "audio", title: "USB 输出", path: "声音"),
            .init(id: "path", title: "路由", path: "USBSC"),
            .init(id: "other", title: "Use Strong Bass Sound Control", path: "Main")
        ])
        XCTAssertEqual(index.search("USB-SC"), ["audio", "path"])
        XCTAssertEqual(index.search("usb shu chu"), ["audio"])
    }

    func testInitialMatchesRemainStableAndBelowExplicitKeywords() {
        let index = SettingsSearchIndex(documents: [
            .init(id: "one", title: "歌词翻译", path: "一"),
            .init(id: "two", title: "歌词翻译", path: "二"),
            .init(id: "alias", title: "字幕", path: "三", keywords: ["gcfy"])
        ])
        XCTAssertEqual(index.search("GC-FY"), ["alias", "one", "two"])
    }
}
