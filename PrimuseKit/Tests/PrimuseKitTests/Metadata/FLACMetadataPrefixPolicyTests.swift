import Foundation
import Testing
@testable import PrimuseKit

struct FLACMetadataPrefixPolicyTests {
    private static func makeBlock(type: UInt8, isLast: Bool, payload: Data) -> Data {
        let headerByte = isLast ? (type | 0x80) : (type & 0x7F)
        let length = payload.count
        var block = Data([
            headerByte,
            UInt8((length >> 16) & 0xFF),
            UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF),
        ])
        block.append(payload)
        return block
    }

    private static func makeTruncatedBlockHeader(type: UInt8, isLast: Bool, declaredLength: Int) -> Data {
        let headerByte = isLast ? (type | 0x80) : (type & 0x7F)
        return Data([
            headerByte,
            UInt8((declaredLength >> 16) & 0xFF),
            UInt8((declaredLength >> 8) & 0xFF),
            UInt8(declaredLength & 0xFF),
        ])
    }

    @Test func completeChainReturnsFalse() {
        var flac = Data("fLaC".utf8)
        flac.append(Self.makeBlock(type: 0, isLast: false, payload: Data(repeating: 0, count: 34)))
        flac.append(Self.makeBlock(type: 6, isLast: true, payload: Data(repeating: 0xAB, count: 64)))
        flac.append(Data([0xFF, 0xF8, 0x00, 0x00]))

        #expect(!FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: flac))
    }

    @Test func truncatedPictureBlockReturnsTrue() {
        var prefix = Data("fLaC".utf8)
        prefix.append(Self.makeBlock(type: 0, isLast: false, payload: Data(repeating: 0, count: 34)))
        prefix.append(Self.makeTruncatedBlockHeader(type: 6, isLast: false, declaredLength: 529_468))
        prefix.append(Data(repeating: 0x00, count: 1024))

        #expect(FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: prefix))
    }

    @Test func truncatedFinalPaddingBlockReturnsTrue() {
        var prefix = Data("fLaC".utf8)
        prefix.append(Self.makeBlock(type: 0, isLast: false, payload: Data(repeating: 0, count: 34)))
        prefix.append(Self.makeBlock(type: 6, isLast: false, payload: Data(repeating: 0x11, count: 128)))
        prefix.append(Self.makeTruncatedBlockHeader(type: 1, isLast: true, declaredLength: 32_768))

        #expect(FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: prefix))
    }

    @Test func truncatedHeaderBeforeLastBlockReturnsTrue() {
        var prefix = Data("fLaC".utf8)
        prefix.append(Self.makeBlock(type: 0, isLast: false, payload: Data(repeating: 0, count: 34)))

        #expect(FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: prefix))
        #expect(FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: Data("fLaC".utf8)))
    }

    @Test func id3v2WrappedFLACRespectsChainCompleteness() {
        let id3Payload = Data(repeating: 0x20, count: 16)
        var id3 = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, UInt8(id3Payload.count)])
        id3.append(id3Payload)

        var complete = id3
        complete.append(Data("fLaC".utf8))
        complete.append(Self.makeBlock(type: 0, isLast: true, payload: Data(repeating: 0, count: 34)))
        #expect(!FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: complete))

        var truncated = id3
        truncated.append(Data("fLaC".utf8))
        truncated.append(Self.makeBlock(type: 0, isLast: false, payload: Data(repeating: 0, count: 34)))
        truncated.append(Self.makeTruncatedBlockHeader(type: 6, isLast: true, declaredLength: 100_000))
        truncated.append(Data(repeating: 0, count: 128))
        #expect(FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: truncated))
    }

    @Test func nonFLACDataAndEmbeddedFLACStringReturnFalse() {
        var mp3WithLiteral = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10])
        mp3WithLiteral.append(Data("encoded fLaC!!!!".utf8))
        mp3WithLiteral.append(Data([0xFF, 0xFB, 0x90, 0x64]))

        #expect(!FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: mp3WithLiteral))
        #expect(!FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: Data()))
        #expect(!FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: Data([0x00, 0x00, 0x00, 0x18])))
    }

    @Test func nonZeroStartIndexSliceIsHandledSafely() {
        var padded = Data(repeating: 0xAA, count: 12)
        padded.append(Data("fLaC".utf8))
        padded.append(Self.makeBlock(type: 0, isLast: false, payload: Data(repeating: 0, count: 34)))
        padded.append(Self.makeTruncatedBlockHeader(type: 6, isLast: true, declaredLength: 4096))
        let slice = padded[12...]

        #expect(slice.startIndex == 12)
        #expect(FLACMetadataPrefixPolicy.hasIncompleteMetadataChain(in: slice))
    }
}
