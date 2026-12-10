import Foundation
import XCTest
@testable import PrimuseKit

final class AdaptiveStreamQualityPolicyContainerTests: XCTestCase {
    func testRejectsUntranscodedLosslessContainersForMP3Transcode() {
        // Raw FLAC magic bytes ("fLaC") even with generic octet-stream Content-Type
        let flacMagic: [UInt8] = [0x66, 0x4C, 0x61, 0x43, 0x00, 0x00, 0x00, 0x22]
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedStreamPrefix(
                contentType: "application/octet-stream",
                leadingBytes: flacMagic,
                expectedFormat: .mp3
            ),
            .rejectedUnexpectedContainer("flac")
        )
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedStreamPrefix(
                contentType: "audio/flac",
                leadingBytes: [],
                expectedFormat: .mp3
            ),
            .rejectedUnexpectedContainer("flac")
        )

        // Raw M4A / ALAC ISO-BMFF magic bytes ("....ftypM4A ")
        let m4aMagic: [UInt8] = [0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20]
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedStreamPrefix(
                contentType: "application/octet-stream",
                leadingBytes: m4aMagic,
                expectedFormat: .mp3
            ),
            .rejectedUnexpectedContainer("mp4")
        )
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedStreamPrefix(
                contentType: "audio/mp4",
                leadingBytes: [],
                expectedFormat: .mp3
            ),
            .rejectedUnexpectedContainer("mp4")
        )

        // Raw WAV ("RIFF....WAVE")
        let wavMagic: [UInt8] = [0x52, 0x49, 0x46, 0x46, 0x24, 0x80, 0x00, 0x00, 0x57, 0x41, 0x56, 0x45]
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedPayload(
                contentType: nil,
                byteCount: 32_768,
                leadingBytes: wavMagic,
                expectedFormat: .mp3
            ),
            .rejectedUnexpectedContainer("wav")
        )
    }

    func testAcceptsValidMP3AACAndOpusTranscodes() {
        let id3MP3: [UInt8] = [0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedPayload(
                contentType: "audio/mpeg",
                byteCount: 16_384,
                leadingBytes: id3MP3,
                expectedFormat: .mp3
            ),
            .accepted
        )

        let m4aAAC: [UInt8] = [0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D]
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedPayload(
                contentType: "audio/mp4",
                byteCount: 16_384,
                leadingBytes: m4aAAC,
                expectedFormat: .aac
            ),
            .accepted
        )

        let oggOpus: [UInt8] = [0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0x00, 0x00]
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedPayload(
                contentType: "audio/ogg; codecs=opus",
                byteCount: 16_384,
                leadingBytes: oggOpus,
                expectedFormat: .opus
            ),
            .accepted
        )
        XCTAssertEqual(
            AdaptiveStreamQualityPolicy.verifyTranscodedStreamPrefix(
                contentType: "audio/ogg",
                leadingBytes: oggOpus,
                expectedFormat: .mp3
            ),
            .rejectedUnexpectedContainer("ogg")
        )
    }
}
