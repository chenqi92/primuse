import Foundation
import XCTest
@testable import PrimuseKit

final class OfflineFileCarryOverPolicyTests: XCTestCase {
    private typealias File = OfflineFileCarryOverPolicy.File
    private let day = Date(timeIntervalSince1970: 1_700_000_000)

    private func file(_ path: String, size: Int64 = 4_096, modified: Date? = nil, revision: String? = nil) -> File {
        File(path: path, size: size, modified: modified, revision: revision)
    }

    func testAnotherScanFolderHoldingTheSameFileKeepsTheDownload() {
        let result = OfflineFileCarryOverPolicy.destinations(
            removed: [file("/old/Album/01.flac", modified: day)],
            present: [file("/new/Album/01.flac", modified: day), file("/new/Album/02.flac", modified: day)]
        )
        XCTAssertEqual(result, ["/old/Album/01.flac": "/new/Album/01.flac"])
    }

    func testChangedBytesAreNeverCarriedOver() {
        let old = file("/old/Album/01.flac", modified: day, revision: "a")
        for other in [
            file("/new/Album/01.flac", size: 5_000, modified: day, revision: "a"),
            file("/new/Album/01.flac", modified: day.addingTimeInterval(60)),
            file("/new/Album/01.flac", modified: day, revision: "b"),
            file("/new/Album/1.flac", modified: day, revision: "a"),
            file("/new/Album/01.flac", size: 0, modified: day, revision: "a"),
        ] {
            XCTAssertEqual(OfflineFileCarryOverPolicy.destinations(removed: [old], present: [other]), [:], other.path)
        }
    }

    /// 服务器什么版本信息都不给时，同名同大小还不够，上一级目录也要同名。
    func testWithoutVersionInformationTheAlbumFolderMustMatch() {
        let old = file("/old/Album/01.flac")
        XCTAssertEqual(
            OfflineFileCarryOverPolicy.destinations(removed: [old], present: [file("/new/Album/01.flac")]),
            ["/old/Album/01.flac": "/new/Album/01.flac"]
        )
        XCTAssertEqual(OfflineFileCarryOverPolicy.destinations(removed: [old], present: [file("/new/Other/01.flac")]), [:])
    }

    func testCopiesPreferTheMatchingFolderAndTiesAreLeftAlone() {
        let old = file("/old/Album/01.flac", modified: day)
        let sameFolder = file("/new/Album/01.flac", modified: day), elsewhere = file("/new/Best/01.flac", modified: day)
        XCTAssertEqual(
            OfflineFileCarryOverPolicy.destinations(removed: [old], present: [elsewhere, sameFolder]),
            ["/old/Album/01.flac": "/new/Album/01.flac"]
        )
        XCTAssertEqual(OfflineFileCarryOverPolicy.destinations(
            removed: [old], present: [elsewhere, file("/new/Live/01.flac", modified: day)]
        ), [:])
    }

    /// 两份旧文件不能都搬到同一份新文件名下。
    func testOnePresentFileTakesOnlyItsOwnCounterpart() {
        let present = [file("/new/A/01.flac", modified: day)]
        XCTAssertEqual(OfflineFileCarryOverPolicy.destinations(
            removed: [file("/old/A/01.flac", modified: day), file("/old/B/01.flac", modified: day)], present: present
        ), ["/old/A/01.flac": "/new/A/01.flac"])
        XCTAssertEqual(OfflineFileCarryOverPolicy.destinations(
            removed: [file("/x/B/01.flac", modified: day), file("/y/B/01.flac", modified: day)], present: present
        ), [:])
    }

    func testCueTracksOnOneFileCountOnce() {
        let old = file("/old/Album/disc.flac", modified: day), new = file("/new/Album/disc.flac", modified: day)
        XCTAssertEqual(
            OfflineFileCarryOverPolicy.destinations(removed: [old, old, old], present: [new, new, new]),
            ["/old/Album/disc.flac": "/new/Album/disc.flac"]
        )
    }

    func testVeryLargeGroupsAreNotGuessed() {
        let many = (0...OfflineFileCarryOverPolicy.largestGroup).map { file("/old/\($0)/01.flac", modified: day) }
        XCTAssertEqual(
            OfflineFileCarryOverPolicy.destinations(removed: many, present: [file("/new/3/01.flac", modified: day)]), [:]
        )
    }
}
