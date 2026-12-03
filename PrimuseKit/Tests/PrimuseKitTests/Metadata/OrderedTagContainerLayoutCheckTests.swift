import Foundation
import Testing
@testable import PrimuseKit

/// 标签结构写不了时,错误里说明是哪一项检查没过(只记日志),好分清是哪种文件。
@Suite struct OrderedTagContainerLayoutCheckTests {
    private func box(_ key: String, _ payload: Data = Data()) -> Data {
        OrderedTagContainer.integer(payload.count + 8, bytes: 4) + Data(key.utf8) + payload
    }

    @Test func flacPrecededByAnID3TagNamesTheSignatureCheck() throws {
        let flac = Data("fLaC".utf8) + Data([0x80, 0, 0, 34]) + Data(count: 34)
        #expect(try OrderedTagContainer.items(in: flac, format: .flac).count == 1)
        let id3 = Data("ID3".utf8) + Data([3, 0, 0, 0, 0, 0, 0])
        #expect(throws: OrderedTagContainer.Failure.unsupportedLayout(check: "flac.signature")) {
            try OrderedTagContainer.tagSnapshot(in: id3 + flac, format: .flac)
        }
        let unterminated = Data("fLaC".utf8) + Data([0x00, 0, 0, 34]) + Data(count: 34)
        #expect(throws: OrderedTagContainer.Failure.unsupportedLayout(check: "flac.noLastBlock")) {
            try OrderedTagContainer.items(in: unterminated, format: .flac)
        }
    }

    @Test func fragmentedMP4AndID3HeaderFlagsNameTheirChecks() {
        let fragmented = box("ftyp", Data("M4A ".utf8)) + box("moov") + box("moof")
        #expect(throws: OrderedTagContainer.Failure.unsupportedLayout(check: "mp4.fragmented")) {
            try OrderedTagContainer.items(in: fragmented, format: .m4a)
        }
        let unsynchronised = Data("ID3".utf8) + Data([3, 0, 0x80, 0, 0, 0, 0])
        #expect(throws: OrderedTagContainer.Failure.unsupportedLayout(check: "id3.headerFlags")) {
            try OrderedTagContainer.items(in: unsynchronised, format: .mp3)
        }
        let future = Data("ID3".utf8) + Data([5, 0, 0, 0, 0, 0, 0])
        #expect(throws: OrderedTagContainer.Failure.unsupportedLayout(check: "id3.version")) {
            try OrderedTagContainer.items(in: future, format: .mp3)
        }
    }

    @Test func onlyLayoutFailuresCarryACheck() {
        #expect(OrderedTagContainer.Failure.unsupportedLayout(check: "mp4.mvexOrCmov").unsupportedLayoutCheck == "mp4.mvexOrCmov")
        #expect(OrderedTagContainer.Failure.invalidEntry.unsupportedLayoutCheck == nil)
        #expect(OrderedTagContainer.Failure.staleEntry.unsupportedLayoutCheck == nil)
    }
}
