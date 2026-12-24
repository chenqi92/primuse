import Foundation
import Testing
@testable import PrimuseKit

@Suite("Audio duration policy")
struct AudioDurationPolicyTests {
    @Test("DTS fallback uses full-rate DTS instead of generic lossy bitrate")
    func dtsFallbackEstimate() {
        let duration = AudioDurationPolicy.fallbackEstimate(
            fileSize: 60_819_456,
            format: .dts
        )
        #expect(abs(duration - 316.768) < 0.001)
    }

    @Test("An uncompressed disc image is not estimated as a lossy file")
    func uncompressedFallbackEstimate() {
        // 26:32.72 的 44.1kHz/16bit 整轨,按 192 kbps 估会变成三个多小时。
        for format in [AudioFormat.wav, .aiff, .aif] {
            let duration = AudioDurationPolicy.fallbackEstimate(fileSize: 280_955_852, format: format)
            #expect(abs(duration - 1_592.72) < 0.01)
        }
    }

    @Test("The last CUE track keeps a sensible length when the image header does not")
    func lastCueTrackDuration() {
        func track(end: TimeInterval?, known: TimeInterval = 0, format: AudioFormat = .wav) -> Song {
            Song(id: "track", title: "Sample Track 8", duration: known, fileFormat: format, filePath: "/Sample.wav",
                 sourceID: "source", fileSize: 280_955_852, cueSheetPath: "/Sample.cue", cueStartTime: 1_390, cueEndTime: end)
        }
        func duration(_ song: Song, image: TimeInterval, bitRate: Int? = 1_411) -> TimeInterval {
            AudioDurationPolicy.cueTrackDuration(of: song, start: 1_390, fileDuration: image, bitRateKbps: bitRate)
        }
        #expect(abs(duration(track(end: nil), image: 1_592.72) - 202.72) < 0.001)
        #expect(duration(track(end: 1_500), image: 0) == 110)
        // 长度写成 0(只量到开头一段)、写成 0xFFFFFFFF:都按文件大小算。
        #expect(abs(duration(track(end: nil), image: 1.5) - 202.72) < 1)
        #expect(abs(duration(track(end: nil), image: 24_347.9) - 202.72) < 1)
        // 算不出来时留着已经知道的,不退回 0。
        #expect(duration(track(end: nil, known: 200), image: 0, bitRate: nil) == 200)
        #expect(duration(track(end: nil, known: 200, format: .flac), image: 0) == 200)
        #expect(duration(track(end: nil, format: .flac), image: 0) == 0)
    }

    @Test("Standalone DTS uses a parsed bitrate when available")
    func standaloneDTSUsesParsedBitRate() throws {
        let duration = try #require(AudioDurationPolicy.provisionalStandaloneDTSDuration(
            fileSize: 57_600_000,
            bitRateKbps: 768,
            fileExtension: ".DTS"
        ))
        #expect(abs(duration - 600) < 0.001)
    }

    @Test("Standalone DTS falls back to full-rate core duration")
    func standaloneDTSUsesCoreFallback() throws {
        let duration = try #require(AudioDurationPolicy.provisionalStandaloneDTSDuration(
            fileSize: 60_819_456,
            fileExtension: "dts"
        ))
        #expect(abs(duration - 316.768) < 0.001)
    }

    @Test("DTS-in-WAV is estimated only after the caller classifies it")
    func dtsInWaveUsesCoreFallback() throws {
        let duration = try #require(AudioDurationPolicy.provisionalStandaloneDTSDuration(
            fileSize: 60_819_456,
            fileExtension: "wav"
        ))
        #expect(abs(duration - 316.768) < 0.001)
    }

    @Test("DTS-HD containers are not estimated from the core bitrate")
    func dtsHDEstimateIsRejected() {
        #expect(AudioDurationPolicy.provisionalStandaloneDTSDuration(
            fileSize: 60_819_456,
            fileExtension: "dtshd"
        ) == nil)
        #expect(AudioDurationPolicy.provisionalStandaloneDTSDuration(
            fileSize: 60_819_456,
            fileExtension: "dts-hd"
        ) == nil)
    }

    @Test("A zero DTS duration is repaired without replacing a valid value")
    func storedDTSDurationRepair() throws {
        let repaired = try #require(AudioDurationPolicy.repairedStoredDTSDuration(
            stored: 0,
            fileSize: 60_819_456,
            bitRateKbps: nil,
            fileExtension: "dts",
            format: .dts
        ))
        #expect(abs(repaired - 316.768) < 0.001)
        #expect(AudioDurationPolicy.repairedStoredDTSDuration(
            stored: 316.813,
            fileSize: 60_819_456,
            bitRateKbps: nil,
            fileExtension: "dts",
            format: .dts
        ) == nil)
    }

    @Test("Stored DTS repair rejects non-DTS formats and DTS-HD files")
    func storedDTSRepairScope() {
        #expect(AudioDurationPolicy.repairedStoredDTSDuration(
            stored: 0,
            fileSize: 60_819_456,
            bitRateKbps: nil,
            fileExtension: "dts",
            format: .mp3
        ) == nil)
        #expect(AudioDurationPolicy.repairedStoredDTSDuration(
            stored: 0,
            fileSize: 60_819_456,
            bitRateKbps: nil,
            fileExtension: "dtshd",
            format: .dts
        ) == nil)
    }

    @Test("Complete-file decoder corrects an inflated scan duration")
    func completeFileDurationIsAuthoritative() {
        #expect(!AudioDurationPolicy.shouldIgnoreResolvedDuration(
            resolved: 316.813,
            stored: 2_534.144,
            fileSize: 60_819_456,
            bitRateKbps: nil,
            format: .dts,
            formatRequiresCompleteLocalFile: true
        ))
    }

    @Test("Partial range duration remains rejected for streamable files")
    func partialRangeDurationIsRejected() {
        #expect(AudioDurationPolicy.shouldIgnoreResolvedDuration(
            resolved: 30,
            stored: 300,
            fileSize: 12_000_000,
            bitRateKbps: 320,
            format: .mp3,
            formatRequiresCompleteLocalFile: false
        ))
    }

    @Test("Legacy 192 kbps DTS estimates migrate to the full-rate estimate")
    func legacyDTSEstimateIsCorrected() throws {
        let fileSize: Int64 = 43_165_697
        let legacy = Double(fileSize) * 8.0 / 192_000.0
        let corrected = try #require(AudioDurationPolicy.correctedLegacyStoredDuration(
            stored: legacy,
            fileSize: fileSize,
            format: .dts
        ))
        #expect(abs(corrected - legacy / 8.0) < 0.001)
    }

    @Test("Authoritative and non-DTS durations are not migrated")
    func validDurationsArePreserved() {
        let fileSize: Int64 = 43_165_697
        let correctedEstimate = AudioDurationPolicy.fallbackEstimate(fileSize: fileSize, format: .dts)
        #expect(AudioDurationPolicy.correctedLegacyStoredDuration(
            stored: correctedEstimate,
            fileSize: fileSize,
            format: .dts
        ) == nil)
        #expect(AudioDurationPolicy.correctedLegacyStoredDuration(
            stored: correctedEstimate * 8,
            fileSize: fileSize,
            format: .mp3
        ) == nil)
    }

    @Test("Playback handoff uses a decoder-updated library duration")
    func playbackHandoffUsesLatestDuration() {
        #expect(AudioDurationPolicy.playbackHandoffDuration(
            snapshot: 0,
            latestLibrary: 248.028979
        ) == 248.028979)

        #expect(AudioDurationPolicy.playbackHandoffDuration(
            snapshot: 300,
            latestLibrary: 248
        ) == 248)
    }

    @Test("Playback handoff preserves a valid snapshot when the library duration is unusable")
    func playbackHandoffPreservesSnapshot() {
        #expect(AudioDurationPolicy.playbackHandoffDuration(
            snapshot: 248,
            latestLibrary: nil
        ) == 248)
        #expect(AudioDurationPolicy.playbackHandoffDuration(
            snapshot: 248,
            latestLibrary: 0
        ) == 248)
        #expect(AudioDurationPolicy.playbackHandoffDuration(
            snapshot: .nan,
            latestLibrary: .infinity
        ) == 0)
    }
}

@Suite("Remote metadata memory policy")
struct RemoteMetadataReadPolicyTests {
    @Test("Growing a metadata probe fetches only bytes beyond its existing prefix")
    func expansionReusesPrefix() async throws {
        let payload = Data((0..<800_000).map { UInt8(truncatingIfNeeded: $0) })
        var requests: [Range<Int64>] = []
        var head = Data(payload.prefix(256 * 1024))
        for target in [400_000, 800_000] {
            head = try await RemoteMetadataReadPolicy.extendingHead(head, to: target) { offset, length in
                requests.append(offset..<(offset + length))
                return payload.subdata(in: Int(offset)..<Int(offset + length))
            }
        }
        #expect(head == payload)
        #expect(requests == [262_144..<400_000, 400_000..<800_000])
    }

    @Test("An empty or oversized range cannot be appended as valid tag bytes")
    func expansionRejectsInvalidSuffix() async {
        for suffix in [Data(), Data(repeating: 1, count: 5)] {
            await #expect(throws: URLError.self) {
                try await RemoteMetadataReadPolicy.extendingHead(Data([0, 1]), to: 6) { _, _ in suffix }
            }
        }
    }

    @Test("A short range preserves its true extent for the next expansion")
    func expansionKeepsShortReadOffsets() async throws {
        let first = try await RemoteMetadataReadPolicy.extendingHead(Data([0, 1]), to: 6) { offset, length in
            #expect(offset == 2 && length == 4)
            return Data([2, 3])
        }
        let complete = try await RemoteMetadataReadPolicy.extendingHead(first, to: 6) { offset, length in
            #expect(offset == 4 && length == 2)
            return Data([4, 5])
        }
        #expect(complete == Data(0..<6))
    }

    @Test("Large libraries start with a bounded 256 KB slice")
    func initialReadIsBounded() {
        #expect(RemoteMetadataReadPolicy.initialReadSize(fileSize: 80_000_000) == 256 * 1024)
        #expect(RemoteMetadataReadPolicy.initialReadSize(fileSize: 12_345) == 12_345)
        #expect(RemoteMetadataReadPolicy.initialReadSize(
            fileSize: 80_000_000,
            fileExtension: "MP3"
        ) == 256 * 1024)
        #expect(RemoteMetadataReadPolicy.initialReadSize(
            fileSize: 80_000_000,
            fileExtension: "flac"
        ) == 4 * 1024 * 1024)
    }

    @Test("An ID3 declaration includes MPEG probe bytes but never exceeds 4 MB")
    func id3ExpansionIsBounded() {
        #expect(RemoteMetadataReadPolicy.expandedReadSize(
            fileSize: 20_000_000,
            currentByteCount: 256 * 1024,
            declaredID3ByteCount: 700_000,
            metadataInsufficient: false
        ) == 700_000 + RemoteMetadataReadPolicy.mp3FrameProbeByteCount)
        #expect(RemoteMetadataReadPolicy.expandedReadSize(
            fileSize: 20_000_000,
            currentByteCount: 256 * 1024,
            declaredID3ByteCount: 8 * 1024 * 1024,
            metadataInsufficient: false
        ) == 4 * 1024 * 1024)
    }

    @Test("A failed first parse may retry but remains file-size bounded")
    func insufficientMetadataExpansionIsBounded() {
        #expect(RemoteMetadataReadPolicy.expandedReadSize(
            fileSize: 900_000,
            currentByteCount: 256 * 1024,
            declaredID3ByteCount: nil,
            metadataInsufficient: true
        ) == 900_000)
    }

    @Test("FLAC expansion follows a truncated picture block exactly")
    func flacPictureExpansionUsesDeclaredBlockSize() {
        var data = Data([0x66, 0x4C, 0x61, 0x43])
        data.append(flacBlockHeader(type: 0, length: 34, isLast: false))
        data.append(Data(repeating: 0, count: 34))
        let pictureLength = 553_238
        data.append(flacBlockHeader(type: 6, length: pictureLength, isLast: false))
        let pictureBodyStart = data.count
        data.append(Data(repeating: 0, count: 256 * 1024 - data.count))

        #expect(RemoteMetadataReadPolicy.expandedFLACReadSize(
            fileSize: 15_000_000,
            currentData: data
        ) == pictureBodyStart + pictureLength + 4)
        #expect(RemoteMetadataReadPolicy.flacHeadReadPlan(fileSize: 15_000_000, currentData: data)?.isPicture == true)
        data[pictureBodyStart - 4] = 4 // VORBIS_COMMENT with the same length
        #expect(RemoteMetadataReadPolicy.flacHeadReadPlan(fileSize: 15_000_000, currentData: data)?.isPicture == false)
    }

    @Test("A final FLAC padding body does not trigger useless network reads")
    func finalFLACPaddingNeedsNoExpansion() {
        var data = Data([0x66, 0x4C, 0x61, 0x43])
        data.append(flacBlockHeader(type: 0, length: 34, isLast: false))
        data.append(Data(repeating: 0, count: 34))
        data.append(flacBlockHeader(type: 1, length: 2 * 1024 * 1024, isLast: true))

        #expect(RemoteMetadataReadPolicy.expandedFLACReadSize(
            fileSize: 20_000_000,
            currentData: data
        ) == nil)
    }

    @Test("FLAC metadata expansion never exceeds four megabytes")
    func flacExpansionIsBounded() {
        var data = Data([0x66, 0x4C, 0x61, 0x43])
        data.append(flacBlockHeader(type: 6, length: 8 * 1024 * 1024, isLast: true))

        #expect(RemoteMetadataReadPolicy.expandedFLACReadSize(
            fileSize: 30_000_000,
            currentData: data
        ) == RemoteMetadataReadPolicy.maximumHeadByteCount)
    }

    @Test("An album cover beyond the scan limit can be read without downloading padding or audio")
    func rereadFLACArtworkBeyondScanLimit() async throws {
        let padding = 6 * 1024 * 1024
        var head = Data("fLaC".utf8)
        head.append(flacBlockHeader(type: 1, length: padding, isLast: false))
        let nextBlock = Int64(head.count + padding)
        let picture = Data([0, 0, 0, 3]) + Data(repeating: 0x4a, count: 5 * 1024 * 1024)
        let metadata = flacBlockHeader(type: 6, length: picture.count, isLast: true) + picture
        var reads: [Range<Int64>] = []
        let cover = try await RemoteMetadataReadPolicy.readFLACArtwork(
            head: head, fileSize: nextBlock + Int64(metadata.count) + 32_000_000,
            fetch: { offset, size in
                let range = offset..<(offset + size)
                reads.append(range)
                guard range.lowerBound >= nextBlock, range.upperBound <= nextBlock + Int64(metadata.count)
                else { throw URLError(.badServerResponse) }
                let start = Int(offset - nextBlock)
                return metadata.subdata(in: start..<(start + Int(size)))
            }, decodePicture: { $0 }
        )
        #expect(cover == picture)
        #expect(reads.count == 2)
        #expect(reads.first?.upperBound == reads.last?.lowerBound)
    }

    @Test("A front cover wins over another picture and a truncated range is retryable")
    func rereadFLACArtworkSelectsFrontAndReportsTruncation() async throws {
        let back = Data([0, 0, 0, 4]) + Data(repeating: 0x42, count: 32)
        let front = Data([0, 0, 0, 3]) + Data(repeating: 0x46, count: 32)
        var file = Data("fLaC".utf8)
        file.append(flacBlockHeader(type: 6, length: back.count, isLast: false) + back)
        file.append(flacBlockHeader(type: 6, length: front.count, isLast: true) + front)
        let cover = try await RemoteMetadataReadPolicy.readFLACArtwork(
            head: file, fileSize: Int64(file.count),
            fetch: { _, _ in throw URLError(.resourceUnavailable) }, decodePicture: { $0 }
        )
        #expect(cover == front)
        let piecemeal = try await RemoteMetadataReadPolicy.readFLACArtwork(
            head: file.prefix(10), fileSize: Int64(file.count),
            fetch: { offset, length in
                let start = Int(offset)
                return file.subdata(in: start..<(start + min(9, Int(length))))
            }, decodePicture: { $0 }
        )
        #expect(piecemeal == front)
        await #expect(throws: URLError.self) {
            try await RemoteMetadataReadPolicy.readFLACArtwork(
                head: file.prefix(10), fileSize: Int64(file.count),
                fetch: { _, _ in Data() }, decodePicture: { $0 }
            )
        }
    }

    @Test("The display byte budget can reach a small cover past padding and defers oversized pictures")
    func displayFLACArtworkSkipsPaddingWithinBudget() async throws {
        let padding = 6 * 1024 * 1024
        let head = Data("fLaC".utf8) + flacBlockHeader(type: 1, length: padding, isLast: false)
        let pictureStart = Int64(head.count + padding)
        for size in [800, 8 * 1024 * 1024] {
            let header = flacBlockHeader(type: 6, length: size, isLast: true)
            var transferred: Int64 = 0
            let result = try await RemoteMetadataReadPolicy.readFLACArtwork(
                head: head, fileSize: pictureStart + 4 + Int64(size), maximumFetchedBytes: 1024,
                maximumRequests: 3, fetch: { offset, length in
                    #expect(offset == pictureStart)
                    transferred += length
                    var bytes = header
                    bytes.append(Data(repeating: 0, count: Int(length) - header.count))
                    return bytes
                }, decodePicture: { $0 }
            )
            #expect(transferred <= 1024)
            #expect(result?.count == (size <= 1024 ? size : nil))
        }
    }

    @Test("A truncated MP3 duration is corrected without replacing a Xing duration")
    func truncatedMP3DurationCorrection() {
        #expect(RemoteMetadataReadPolicy.correctedMP3Duration(
            parsed: 0,
            fileSize: 5_000_000,
            bitRateKbps: 192,
            providedByteCount: 256 * 1024
        ) == Double(5_000_000) / (192 * 125))

        #expect(RemoteMetadataReadPolicy.correctedMP3Duration(
            parsed: 8,
            fileSize: 5_000_000,
            bitRateKbps: 192,
            providedByteCount: 256 * 1024
        ) == Double(5_000_000) / (192 * 125))

        #expect(RemoteMetadataReadPolicy.correctedMP3Duration(
            parsed: 205,
            fileSize: 5_000_000,
            bitRateKbps: 192,
            providedByteCount: 256 * 1024
        ) == 205)

        #expect(RemoteMetadataReadPolicy.correctedMP3Duration(
            parsed: 8,
            fileSize: 300_000,
            bitRateKbps: 192,
            providedByteCount: 256 * 1024
        ) == 8)

        #expect(RemoteMetadataReadPolicy.correctedMP3Duration(
            parsed: 0,
            fileSize: 5_000_000,
            bitRateKbps: nil,
            providedByteCount: 256 * 1024
        ) == Double(5_000_000) / Double(RemoteMetadataReadPolicy.defaultMP3BitRateKbps * 125))
    }

    private func flacBlockHeader(type: UInt8, length: Int, isLast: Bool) -> Data {
        Data([
            type | (isLast ? 0x80 : 0),
            UInt8((length >> 16) & 0xFF),
            UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF),
        ])
    }

    @Test("Large ID3 artwork is excluded from the MP3 duration estimate")
    func durationExcludesLeadingID3Bytes() {
        let audioBytes: Int64 = 7_200_000
        let id3Bytes = 360_000
        #expect(RemoteMetadataReadPolicy.correctedMP3Duration(
            parsed: 8,
            fileSize: audioBytes + Int64(id3Bytes),
            bitRateKbps: 192,
            providedByteCount: 256 * 1024,
            leadingMetadataByteCount: id3Bytes
        ) == Double(audioBytes) / (192 * 125))
    }

    @Test("Container tail probes grow progressively and stay file bounded")
    func containerTailReadsAreBounded() {
        #expect(RemoteMetadataReadPolicy.containerTailReadSizes(fileSize: 8_000_000) == [
            256 * 1024,
            1024 * 1024,
            4 * 1024 * 1024,
        ])
        #expect(RemoteMetadataReadPolicy.containerTailReadSizes(fileSize: 500_000) == [
            256 * 1024,
            500_000,
        ])
    }

    // MARK: - 回填首段大小

    @Test("不取封面时首段只读 32 KB")
    func backfillReadsACompactHeadWhenArtworkIsNotWanted() {
        // 标签自带长度声明、回填侧有按需扩展路径的格式。
        for ext in ["mp3", "MP3", "flac", "ogg", "oga", "opus", "spx", "speex", "wma"] {
            #expect(RemoteMetadataReadPolicy.backfillInitialHeadByteCount(
                declaredFileExtension: ext, needsEmbeddedArtwork: false
            ) == 32 * 1024)
        }
    }

    @Test("还要取封面时保持整段 256 KB")
    func backfillKeepsTheFullHeadWhenArtworkIsStillNeeded() {
        // 封面多半就落在前 256 KB 里: 一次取回比小段加补读少一次往返,
        // 总字节也更少。
        for ext in ["mp3", "flac", "ogg", "opus", "wma"] {
            #expect(RemoteMetadataReadPolicy.backfillInitialHeadByteCount(
                declaredFileExtension: ext, needsEmbeddedArtwork: true
            ) == 256 * 1024)
        }
    }

    @Test("头部没有长度声明的格式保持整段 256 KB")
    func backfillKeepsTheFullHeadForFormatsWithoutADeclaredHeadTagLength() {
        // M4A 的 moov 可能整个在尾部, APE/WAV 头部没有可依赖的长度声明 ——
        // 缩小首段只会把一次读取拆成一次读取加一次兜底。
        for ext in ["m4a", "mp4", "alac", "ape", "wav", "aiff", "dsf", ""] {
            #expect(RemoteMetadataReadPolicy.backfillInitialHeadByteCount(
                declaredFileExtension: ext, needsEmbeddedArtwork: false
            ) == 256 * 1024)
        }
    }

    @Test("小首段遇到超长 ID3 仍按声明补齐, 不退回 4 MB 顶格")
    func compactHeadStillLetsATruncatedID3ExpandToItsDeclaredLength() {
        let declared = 200 * 1024
        let expanded = RemoteMetadataReadPolicy.expandedReadSize(
            fileSize: 8_000_000,
            currentByteCount: 32 * 1024,
            declaredID3ByteCount: declared,
            metadataInsufficient: false
        )
        #expect(expanded == declared + RemoteMetadataReadPolicy.mp3FrameProbeByteCount)
    }
}

@Suite("MPEG frame header parser")
struct MPEGFrameHeaderParserTests {
    @Test("Reads MP3 bitrate and sample rate after an ID3 tag")
    func parsesConsecutiveMPEG1LayerIIIFrames() {
        var data = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0, 0, 0, 0])
        data.append(makeMP3Frame())
        data.append(makeMP3Frame())

        #expect(MPEGFrameHeaderParser.parse(data) == MPEGFrameAudioInfo(
            sampleRate: 44_100,
            bitRateKbps: 128
        ))
    }

    @Test("Rejects an isolated sync-like pattern when a following frame disagrees")
    func rejectsFalseSyncPattern() {
        var data = Data([0xFF, 0xFB, 0x90, 0x64])
        data.append(Data(repeating: 0, count: 500))
        #expect(MPEGFrameHeaderParser.parse(data) == nil)
    }

    private func makeMP3Frame() -> Data {
        // MPEG-1 Layer III, 128 kbps, 44.1 kHz, no padding => 417 bytes.
        var frame = Data([0xFF, 0xFB, 0x90, 0x64])
        frame.append(Data(repeating: 0, count: 413))
        return frame
    }
}
