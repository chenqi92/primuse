@preconcurrency import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine

private final class ConverterInputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        defer { buffer = nil }
        return buffer
    }
}

/// Carries the InputSource — and the decoder opened on top of it — across the
/// hop onto the decode session's blocking lane. Both live entirely inside one
/// session: the lane creates, uses and closes the decoder, and the async pump
/// only reads its frame position between two awaited lane operations, so no
/// two threads ever touch either value at the same time.
private final class InputSourceBox: @unchecked Sendable {
    let value: InputSource
    var decoder: (any SFBAudioEngine.PCMDecoding)?
    init(_ value: InputSource) { self.value = value }
}

/// Per-session serial lane for SFBAudioEngine's synchronous InputSource calls.
private struct SFBInputSourceDecodeLane: Sendable {
    let queue: DispatchQueue
    let source: InputSourceBox

    init(source: InputSourceBox) {
        self.source = source
        queue = DispatchQueue(
            label: "com.welape.primuse.sfb-input-decode",
            qos: .userInitiated
        )
    }

    func perform<Value: Sendable>(
        _ operation: @escaping @Sendable (InputSourceBox) throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [source] in
                continuation.resume(with: Result { try operation(source) })
            }
        }
    }

    func decodeChunk(
        into buffer: AVAudioPCMBuffer,
        length: AVAudioFrameCount
    ) async throws {
        try await perform { box in
            guard let decoder = box.decoder else {
                throw AudioDecoderError.decodingFailed("Native input source closed")
            }
            try decoder.decode(into: buffer, length: length)
            // Some native decoders report a failed InputSource read as zero
            // frames. Preserve that failure instead of treating it as EOF.
            if buffer.frameLength == 0,
               let error = (box.value as? CloudInputSourceObjC)?.lastReadError {
                throw error
            }
        }
    }

    func closeDecoder() async {
        _ = try? await perform { box in
            if let decoder = box.decoder {
                try? decoder.close()
            }
            box.decoder = nil
        }
    }
}

private final class LocalDecoderCloseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder: (any SFBAudioEngine.PCMDecoding)?

    init(_ decoder: any SFBAudioEngine.PCMDecoding) {
        self.decoder = decoder
    }

    func decodeChunk(into buffer: AVAudioPCMBuffer, length: AVAudioFrameCount) throws {
        try lock.withLock {
            guard let decoder else { throw CancellationError() }
            try decoder.decode(into: buffer, length: length)
        }
    }

    func close() {
        lock.withLock {
            guard let active = decoder else { return }
            decoder = nil
            try? active.close()
        }
    }
}

final class NativeAudioDecoder: PrimuseAudioDecoder {
    private let bufferFrameCount: AVAudioFrameCount = 8192

    /// 解码循环里碰到「0 帧且无进度」时的退避节奏与放弃阈值。退避避免截断文件
    /// 100% CPU 空转; 阈值给 HTTP 流式源足够的缓冲等待时间(网络抖动), 只有持续
    /// 无进度才判死流退出。
    fileprivate static let decodeStallBackoffNanos: UInt64 = 15_000_000   // 15ms
    fileprivate static let maxDecodeStallNanos: UInt64 = 8_000_000_000    // 8s 无进度→放弃

    func canDecode(url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        guard ext != "tta" else { return false }
        if SFBAudioEngine.AudioDecoder.handlesPaths(withExtension: ext)
            || SFBAudioEngine.DSDDecoder.handlesPaths(withExtension: ext) {
            return true
        }
        guard Self.isGenericOrMissingExtension(ext),
              let detected = Self.sniffNativeContainerExtension(at: url) else {
            return false
        }
        return SFBAudioEngine.AudioDecoder.handlesPaths(withExtension: detected)
            || SFBAudioEngine.DSDDecoder.handlesPaths(withExtension: detected)
    }

    private static func isGenericOrMissingExtension(_ ext: String) -> Bool {
        if ext.isEmpty || ext == "bin" || ext == "raw" || ext == "dat" || ext == "tmp" {
            return true
        }
        return AudioFormat.from(fileExtension: ext) == nil
    }

    static func sniffNativeContainerExtension(at url: URL) -> String? {
        guard url.isFileURL,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64 * 1_024), !head.isEmpty else {
            return nil
        }
        var signature = AudioFileSignaturePolicy.inspect(head)
        if signature == .unknown,
           let id3Bytes = EmbeddedTagMetadataParser.id3TagByteCount(in: head),
           id3Bytes > head.count,
           (try? handle.seek(toOffset: UInt64(id3Bytes))) != nil,
           let postID3 = try? handle.read(upToCount: 64 * 1_024),
           !postID3.isEmpty {
            signature = AudioFileSignaturePolicy.inspect(postID3)
        }
        // Never allow NativeAudioDecoder to claim a DTS-in-WAV image or an
        // FFmpeg-preferred container disguised under an empty / .bin extension.
        guard signature != .unknown,
              signature != .dtsInWave,
              let ext = signature.parserFileExtension,
              ext != "tta",
              AudioFormat.from(fileExtension: ext)?.prefersFFmpegDecoder != true else {
            return nil
        }
        return ext
    }

    func fileInfo(for url: URL) async throws -> AudioFileInfo {
        try Self.requireFileURL(url)
        if isDSD(url) {
            let decoder = try SFBAudioEngine.DSDDecoder(url: url)
            try decoder.open()
            let format = decoder.processingFormat
            let packetCount = decoder.count
            // One SFBAudioEngine DSD packet carries eight 1-bit samples.
            let duration = packetCount > 0 && format.sampleRate > 0
                ? Double(packetCount) * 8 / format.sampleRate : 0
            try? decoder.close()
            return AudioFileInfo(
                duration: duration,
                sampleRate: format.sampleRate,
                channelCount: Int(format.channelCount),
                bitDepth: 1,
                bitRate: nil,
                format: url.pathExtension.uppercased()
            )
        }

        // Try SFBAudioEngine first for broader format support
        let decoder = try Self.makeSafeDecoder(url: url)
        try decoder.open()
        let format = decoder.processingFormat
        let totalFrames = decoder.length
        let duration = totalFrames > 0 ? Double(totalFrames) / format.sampleRate : 0
        try? decoder.close()

        return AudioFileInfo(
            duration: duration,
            sampleRate: format.sampleRate,
            channelCount: Int(format.channelCount),
            bitDepth: Int(format.settings[AVLinearPCMBitDepthKey] as? Int ?? 0),
            format: url.pathExtension.uppercased()
        )
    }

    /// Decode by streaming from a custom `InputSource` backed by `CloudPlaybackSource`.
    func decode(
        from inputSource: InputSource,
        outputFormat: AVAudioFormat,
        startingAt startTime: TimeInterval? = nil,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)? = nil,
        onDecoderOpened: (@Sendable () -> Void)? = nil,
        lengthCanWait: Bool = false
    ) -> AudioBufferStream {
        // SFBAudioEngine's InputSource isn't formally Sendable but it's
        // safe to hand off across one Task boundary — the decoder owns
        // it from then on. Box it to silence the strict-concurrency check.
        let inputBox = InputSourceBox(inputSource)
        // Reads served by a synchronous bridge over an asynchronous fetch
        // must not park a cooperative-pool thread; give them their own lane.
        let lane = AudioDecodeBlockingLanePolicy.requiresDedicatedBlockingLane(
            sourceKind: Self.decodeSourceKind(of: inputSource)
        ) ? SFBInputSourceDecodeLane(source: inputBox) : nil
        return AudioBufferStreamFactory.make { continuation in
            let task = Task {
                do {
                    let prepared: (framesToDiscard: AVAudioFramePosition, defersLength: Bool)
                    if let lane {
                        prepared = try await lane.perform { box in
                            try self.prepareInputDecoder(box, startingAt: startTime, lengthCanWait: lengthCanWait)
                        }
                    } else {
                        prepared = try self.prepareInputDecoder(inputBox, startingAt: startTime, lengthCanWait: lengthCanWait)
                    }
                    guard let decoder = inputBox.decoder else {
                        throw AudioDecoderError.decodingFailed("Native input source closed")
                    }
                    onDecoderOpened?()
                    try await self.runDecode(
                        decoder: decoder,
                        outputFormat: outputFormat,
                        framesToDiscard: prepared.framesToDiscard,
                        continuation: continuation,
                        onResolveSourceLength: onResolveSourceLength,
                        blockingLane: lane,
                        defersLength: prepared.defersLength
                    )
                    if let lane {
                        await lane.closeDecoder()
                    } else if let opened = inputBox.decoder {
                        try? opened.close()
                        inputBox.decoder = nil
                    }
                    continuation.finish()
                } catch {
                    if let lane {
                        await lane.closeDecoder()
                    } else if let opened = inputBox.decoder {
                        try? opened.close()
                        inputBox.decoder = nil
                    }
                    if let sourceError = (inputBox.value as? CloudInputSourceObjC)?.lastReadError,
                       SourceManager.isMissingFileError(sourceError) {
                        continuation.finish(throwing: sourceError)
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                if let lane {
                    Task { await lane.closeDecoder() }
                }
            }
        }
    }

    private func prepareInputDecoder(
        _ box: InputSourceBox,
        startingAt startTime: TimeInterval?,
        lengthCanWait: Bool
    ) throws -> (framesToDiscard: AVAudioFramePosition, defersLength: Bool) {
        let usesCoreAudio = try Self.prefersCoreAudio(for: box.value)
        // Asking Core Audio for the length of an unindexed MP3 reads every
        // frame. Defer that scan for streamed MP3s even under another suffix.
        let defersLength = lengthCanWait && usesCoreAudio
        let prepared = try prepareDecoder(
            startingAt: startTime,
            reopenAfterFailedSeek: false,
            allowDecodeAndDiscardFallback: false,
            seekClampsToLength: !defersLength
        ) {
            try Self.makeSafeDecoder(inputSource: box.value, usesCoreAudio: usesCoreAudio)
        }
        box.decoder = prepared.decoder
        return (prepared.framesToDiscard, defersLength)
    }

    private static func decodeSourceKind(of inputSource: InputSource) -> AudioDecodeSourceKind {
        guard let url = inputSource.url else { return .cloudInputSource }
        if url.isFileURL { return .localFileURL }
        switch url.scheme {
        case "http", "https", "primuse-http":
            return .httpInputSource
        default:
            return .cloudInputSource
        }
    }

    /// Protocol-witness signature for `PrimuseAudioDecoder.decode`.
    func decode(from url: URL, outputFormat: AVAudioFormat) -> AudioBufferStream {
        decode(from: url, outputFormat: outputFormat, dsdMode: .pcm, onResolveSourceLength: nil)
    }

    func decode(
        from url: URL,
        outputFormat: AVAudioFormat,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)?
    ) -> AudioBufferStream {
        decode(from: url, outputFormat: outputFormat, dsdMode: .pcm, onResolveSourceLength: onResolveSourceLength)
    }

    func decode(
        from url: URL,
        outputFormat: AVAudioFormat,
        startingAt startTime: TimeInterval?,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)?
    ) -> AudioBufferStream {
        decode(
            from: url,
            outputFormat: outputFormat,
            dsdMode: .pcm,
            startingAt: startTime,
            onResolveSourceLength: onResolveSourceLength
        )
    }

    func decode(
        from url: URL,
        outputFormat: AVAudioFormat,
        dsdMode: DSDPlaybackMode,
        startingAt startTime: TimeInterval? = nil,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)?,
        onLocalDecoderOpened: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil
    ) -> AudioBufferStream {
        AudioBufferStreamFactory.make { continuation in
            let closeLock = NSLock()
            nonisolated(unsafe) var activeCloseBox: LocalDecoderCloseBox?
            @Sendable func closeActiveDecoder() {
                let box = closeLock.withLock { () -> LocalDecoderCloseBox? in
                    defer { activeCloseBox = nil }
                    return activeCloseBox
                }
                box?.close()
            }
            let task = Task {
                defer { closeActiveDecoder() }
                do {
                    try Self.requireFileURL(url)
                    let prepared = try self.prepareDecoder(
                        startingAt: startTime,
                        reopenAfterFailedSeek: true,
                        allowDecodeAndDiscardFallback: true
                    ) {
                        if self.isDSD(url) {
                            let memInput = PlaybackResourcePriorityController.shouldLoadLocalFileIntoMemory(url: url)
                                ? (try? InputSource(for: url, flags: .loadFilesInMemory))
                                : nil
                            switch dsdMode {
                            case .dop:
                                if let memInput { return try SFBAudioEngine.DoPDecoder(inputSource: memInput) }
                                return try SFBAudioEngine.DoPDecoder(url: url)
                            case .automatic, .pcm:
                                // SFBAudioEngine's native converter deliberately
                                // supports DSD64. Higher-rate DSD falls back to the
                                // FFmpeg PCM path in AudioPlayerService.
                                if let memInput { return try SFBAudioEngine.DSDPCMDecoder(inputSource: memInput) }
                                return try SFBAudioEngine.DSDPCMDecoder(url: url)
                            }
                        }
                        return try Self.makeSafeDecoder(url: url)
                    }
                    let box = LocalDecoderCloseBox(prepared.decoder)
                    let cancelledBeforeInstall = closeLock.withLock { () -> Bool in
                        if Task.isCancelled { return true }
                        activeCloseBox = box
                        return false
                    }
                    if cancelledBeforeInstall {
                        box.close()
                        throw CancellationError()
                    }
                    onLocalDecoderOpened?({ closeActiveDecoder() })
                    plog("🎵 SFBDecoder: file=\(url.lastPathComponent)")
                    try await self.runDecode(
                        decoder: prepared.decoder,
                        outputFormat: outputFormat,
                        framesToDiscard: prepared.framesToDiscard,
                        continuation: continuation,
                        onResolveSourceLength: onResolveSourceLength,
                        localCloseBox: box
                    )
                    closeActiveDecoder()
                    continuation.finish()
                } catch {
                    closeActiveDecoder()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                closeActiveDecoder()
                task.cancel()
            }
        }
    }

    private static let coreAudioPreferredExtensions: Set<String> = ["mp1", "mp2", "mp3", "au", "snd"]

    private static func makeSafeDecoder(url: URL) throws -> SFBAudioEngine.AudioDecoder {
        let input: InputSource
        if PlaybackResourcePriorityController.shouldLoadLocalFileIntoMemory(url: url),
           let memoryLoaded = try? InputSource(for: url, flags: .loadFilesInMemory) {
            input = memoryLoaded
        } else {
            input = try InputSource(for: url)
        }
        let ext = url.pathExtension.lowercased()
        if isGenericOrMissingExtension(ext),
           let detected = sniffNativeContainerExtension(at: url) {
            if detected == "flac" {
                return try SFBAudioEngine.AudioDecoder(inputSource: input, decoderName: .FLAC)
            }
            if ["mp3", "wav", "aiff", "caf", "m4a", "au"].contains(detected) {
                return try SFBAudioEngine.AudioDecoder(inputSource: input, decoderName: .coreAudio)
            }
        }
        return try makeSafeDecoder(inputSource: input, usesCoreAudio: prefersCoreAudio(for: input))
    }

    private static func prefersCoreAudio(for input: InputSource) throws -> Bool {
        let ext = input.url?.pathExtension.lowercased() ?? ""
        if coreAudioPreferredExtensions.contains(ext) { return true }
        if AudioFormat.from(fileExtension: ext)?.isTrackerModule == true { return false }
        if !input.isOpen { try input.open() }
        guard input.supportsSeeking else { return false }
        let originalOffset = try input.offset
        var readError: Error?
        let matched = FFmpegDecoderBridge.hasMPEGAudioFrames { offset, length in
            do {
                if offset > 0, let size = try? input.length, size >= 0, offset >= size { return nil }
                try input.seek(toOffset: offset)
                return try input.read(length: .init(length))
            } catch {
                readError = error
                return nil
            }
        }
        try input.seek(toOffset: originalOffset)
        if let readError { throw readError }
        return matched
    }

    private static func makeSafeDecoder(
        inputSource: InputSource, usesCoreAudio: Bool
    ) throws -> SFBAudioEngine.AudioDecoder {
        if usesCoreAudio {
            return try SFBAudioEngine.AudioDecoder(inputSource: inputSource, decoderName: .coreAudio)
        }
        // SFB otherwise hands .s3m to its MPEG decoder and can fail on .it.
        if let url = inputSource.url,
           AudioFormat.from(fileExtension: url.pathExtension)?.isTrackerModule == true {
            return try SFBAudioEngine.AudioDecoder(inputSource: inputSource, decoderName: .module)
        }
        return try requireSafeDecoder(SFBAudioEngine.AudioDecoder(inputSource: inputSource))
    }

    private static func requireSafeDecoder(_ decoder: SFBAudioEngine.AudioDecoder) throws -> SFBAudioEngine.AudioDecoder {
        // SFB can misidentify PCM bytes as MPEG and write beyond its internal
        // frame buffer (0.14.0 still copies frames without a length check).
        // Reject before open; Swift cannot catch that Objective-C exception,
        // and the existing fallback probes the content.
        if let mpegClass = NSClassFromString("SFBMPEGDecoder"), decoder.isKind(of: mpegClass) {
            throw AudioDecoderError.unsupportedFormat("MPEG")
        }
        // SFB's packed 24-bit True Audio path crashes during PCM buffer release.
        // Check the selected decoder too, because extensions can be incorrect.
        if let trueAudioClass = NSClassFromString("SFBTrueAudioDecoder"), decoder.isKind(of: trueAudioClass) {
            throw AudioDecoderError.unsupportedFormat("TTA")
        }
        return decoder
    }

    /// Shared decode loop reading PCM from `decoder` and yielding `outputFormat` buffers.
    private func runDecode(
        decoder: any SFBAudioEngine.PCMDecoding,
        outputFormat: AVAudioFormat,
        framesToDiscard initialFramesToDiscard: AVAudioFramePosition = 0,
        continuation: AudioBufferStream.Continuation,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)? = nil,
        blockingLane: SFBInputSourceDecodeLane? = nil,
        localCloseBox: LocalDecoderCloseBox? = nil,
        defersLength: Bool = false
    ) async throws {
        let sourceFormat = decoder.processingFormat
        if decoder is SFBAudioEngine.DoPDecoder,
           outputFormat != Self.dopPlaybackFormat(for: sourceFormat) {
            throw AudioDecoderError.decodingFailed("DoP requires its original carrier rate and channels")
        }
        let totalFrames = defersLength ? -1 : decoder.length
        let startPosition = defersLength ? max(0, decoder.position) : 0
        var framesToDiscard = max(0, initialFramesToDiscard)

        plog("🎵 SFBDecoder: sourceFormat=sr\(sourceFormat.sampleRate)/ch\(sourceFormat.channelCount) length=\(defersLength ? "at end" : String(totalFrames)) outputFormat=sr\(outputFormat.sampleRate)/ch\(outputFormat.channelCount)")

        if let onResolveSourceLength, sourceFormat.sampleRate > 0, totalFrames > 0 {
            let durationSeconds = Double(totalFrames) / sourceFormat.sampleRate
            onResolveSourceLength(durationSeconds)
        }

        if sourceFormat == outputFormat {
            plog("🎵 SFBDecoder: direct read (formats match)")
            var stallNanos: UInt64 = 0
            while !Task.isCancelled,
                  totalFrames < 0 || decoder.position < totalFrames {
                let framesToRead: AVAudioFrameCount
                if totalFrames >= 0 {
                    framesToRead = AVAudioFrameCount(
                        min(Int64(bufferFrameCount), totalFrames - decoder.position)
                    )
                } else {
                    framesToRead = bufferFrameCount
                }
                guard var buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: framesToRead) else {
                    throw AudioDecoderError.bufferAllocationFailed
                }
                let positionBefore = decoder.position
                if let blockingLane {
                    try await blockingLane.decodeChunk(into: buffer, length: framesToRead)
                } else if let localCloseBox {
                    try localCloseBox.decodeChunk(into: buffer, length: framesToRead)
                } else {
                    try decoder.decode(into: buffer, length: framesToRead)
                }
                if buffer.frameLength > 0 {
                    stallNanos = 0
                    if framesToDiscard > 0 {
                        let discarded = min(
                            framesToDiscard,
                            AVAudioFramePosition(buffer.frameLength)
                        )
                        framesToDiscard -= discarded
                        if discarded == AVAudioFramePosition(buffer.frameLength) {
                            continue
                        }
                        buffer = try Self.slice(
                            buffer,
                            skipping: AVAudioFrameCount(discarded)
                        )
                    }
                    try await AudioBufferStreamFactory.yieldWithBackpressure(
                        buffer,
                        to: continuation
                    )
                } else if defersLength, decoder.position <= positionBefore {
                    break
                } else if decoder.position <= positionBefore {
                    stallNanos += Self.decodeStallBackoffNanos
                    if stallNanos >= Self.maxDecodeStallNanos { break }
                    try await Task.sleep(nanoseconds: Self.decodeStallBackoffNanos)
                }
            }
        } else {
            guard let converter = AVAudioConverter(from: sourceFormat, to: outputFormat) else {
                throw AudioDecoderError.converterCreationFailed
            }
            if decoder is SFBAudioEngine.DoPDecoder { converter.dither = false }
            converter.usePlaybackResampling()
            if AudioChannelConversionPolicy.requiresDownmix(
                sourceChannelCount: Int(sourceFormat.channelCount),
                outputChannelCount: Int(outputFormat.channelCount)
            ) {
                converter.downmix = true
                plog("🔊 Native decoder downmix enabled: ch\(sourceFormat.channelCount) → ch\(outputFormat.channelCount)")
            }
            var stallNanos: UInt64 = 0
            while !Task.isCancelled,
                  totalFrames < 0 || decoder.position < totalFrames {
                let framesToRead: AVAudioFrameCount
                if totalFrames >= 0 {
                    framesToRead = AVAudioFrameCount(
                        min(Int64(bufferFrameCount), totalFrames - decoder.position)
                    )
                } else {
                    framesToRead = bufferFrameCount
                }
                guard var inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: framesToRead) else {
                    throw AudioDecoderError.bufferAllocationFailed
                }
                let positionBefore = decoder.position
                if let blockingLane {
                    try await blockingLane.decodeChunk(into: inputBuffer, length: framesToRead)
                } else if let localCloseBox {
                    try localCloseBox.decodeChunk(into: inputBuffer, length: framesToRead)
                } else {
                    try decoder.decode(into: inputBuffer, length: framesToRead)
                }
                if inputBuffer.frameLength == 0 {
                    if decoder.position > positionBefore {
                        stallNanos = 0
                        continue
                    }
                    if defersLength { break }
                    stallNanos += Self.decodeStallBackoffNanos
                    if stallNanos >= Self.maxDecodeStallNanos { break }
                    try await Task.sleep(nanoseconds: Self.decodeStallBackoffNanos)
                    continue
                }
                stallNanos = 0
                if framesToDiscard > 0 {
                    let discarded = min(
                        framesToDiscard,
                        AVAudioFramePosition(inputBuffer.frameLength)
                    )
                    framesToDiscard -= discarded
                    if discarded == AVAudioFramePosition(inputBuffer.frameLength) {
                        continue
                    }
                    inputBuffer = try Self.slice(
                        inputBuffer,
                        skipping: AVAudioFrameCount(discarded)
                    )
                }
                let converterInput = ConverterInputBuffer(inputBuffer)

                let outputFrameCapacity = AVAudioFrameCount(
                    Double(inputBuffer.frameLength) * outputFormat.sampleRate / sourceFormat.sampleRate
                ) + 64
                guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputFrameCapacity) else {
                    throw AudioDecoderError.bufferAllocationFailed
                }
                var error: NSError?
                converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                    if let input = converterInput.take() {
                        outStatus.pointee = .haveData
                        return input
                    }
                    outStatus.pointee = .noDataNow
                    return nil
                }
                if let error {
                    throw error
                }
                if outputBuffer.frameLength > 0 {
                    try await AudioBufferStreamFactory.yieldWithBackpressure(
                        outputBuffer,
                        to: continuation
                    )
                }
            }
            try await drain(
                converter: converter,
                outputFormat: outputFormat,
                continuation: continuation
            )
        }

        if defersLength, !Task.isCancelled, let onResolveSourceLength,
           sourceFormat.sampleRate > 0, decoder.position > startPosition {
            onResolveSourceLength(Double(decoder.position) / sourceFormat.sampleRate)
        }
    }

    private struct PreparedDecoder {
        let decoder: any SFBAudioEngine.PCMDecoding
        let framesToDiscard: AVAudioFramePosition
    }

    /// Prefer the decoder's native seek, but preserve the old always-works
    /// behaviour for formats or custom InputSources that cannot seek. A failed
    /// URL-backed seek is reopened from frame zero before falling back. Custom
    /// InputSources are kept open because closing `CloudInputSourceObjC`
    /// intentionally releases its fetch closure; SFB seek failures leave their
    /// frame position unchanged in the unsupported-seek case.
    private func prepareDecoder(
        startingAt startTime: TimeInterval?,
        reopenAfterFailedSeek: Bool,
        allowDecodeAndDiscardFallback: Bool,
        seekClampsToLength: Bool = true,
        makeDecoder: () throws -> any SFBAudioEngine.PCMDecoding
    ) throws -> PreparedDecoder {
        var decoder = try makeDecoder()
        try decoder.open()
        guard let target = seekTarget(
            decoder: decoder,
            startTime: startTime,
            clampsToLength: seekClampsToLength
        ) else {
            return PreparedDecoder(decoder: decoder, framesToDiscard: 0)
        }

        guard decoder.supportsSeeking else {
            guard allowDecodeAndDiscardFallback else {
                if reopenAfterFailedSeek { try? decoder.close() }
                throw AudioDecoderError.seekUnavailable
            }
            plog("⚠️ SFBDecoder: decoder is not seekable; falling back to decode-and-discard through frame \(target)")
            return PreparedDecoder(
                decoder: decoder,
                framesToDiscard: max(0, target - max(0, decoder.position))
            )
        }

        do {
            Self.decodeFirstFrameBeforeFLACSeek(decoder)
            try decoder.seek(to: target)
            return PreparedDecoder(decoder: decoder, framesToDiscard: 0)
        } catch {
            let seekError = error
            if reopenAfterFailedSeek {
                try? decoder.close()
                decoder = try makeDecoder()
                try decoder.open()
            }

            let currentPosition = max(0, decoder.position)
            guard currentPosition <= target else {
                if reopenAfterFailedSeek { try? decoder.close() }
                throw seekError
            }
            guard allowDecodeAndDiscardFallback else {
                if reopenAfterFailedSeek { try? decoder.close() }
                plog("⚠️ SFBDecoder: remote native seek failed; refusing unbounded decode-and-discard through frame \(target)")
                throw AudioDecoderError.seekUnavailable
            }
            plog("⚠️ SFBDecoder: native seek failed (\(seekError.localizedDescription)); falling back to decode-and-discard through frame \(target)")
            return PreparedDecoder(
                decoder: decoder,
                framesToDiscard: target - currentPosition
            )
        }
    }

    /// Before 0.14.0, SFB's FLAC decoder checked each decoded frame against
    /// the one before it, and until the first frame that header was all zeros:
    /// a seek straight after `open()` read as a channel-count change and
    /// aborted the decoder. Decoding one frame first gives the check a real
    /// header; the seek then replaces what is left of that frame.
    private static func decodeFirstFrameBeforeFLACSeek(_ decoder: any SFBAudioEngine.PCMDecoding) {
        guard let flacClass = NSClassFromString("SFBFLACDecoder"),
              (decoder as? NSObject)?.isKind(of: flacClass) == true,
              decoder.position == 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: 1) else { return }
        // If this read fails the seek fails too and takes the usual fallback.
        try? decoder.decode(into: buffer, length: 1)
    }

    /// Without `clampsToLength` the target is used as asked: a seek past the
    /// end then decodes nothing, which reads as having reached the end.
    private func seekTarget(
        decoder: any SFBAudioEngine.PCMDecoding,
        startTime: TimeInterval?,
        clampsToLength: Bool
    ) -> AVAudioFramePosition? {
        guard let startTime,
              startTime.isFinite,
              startTime > 0,
              decoder.processingFormat.sampleRate > 0 else { return nil }
        let requested = AVAudioFramePosition(
            (startTime * decoder.processingFormat.sampleRate).rounded(.down)
        )
        guard clampsToLength else { return max(0, requested) }
        return decoder.length > 0
            ? min(max(0, requested), decoder.length - 1)
            : max(0, requested)
    }

    private static func slice(
        _ source: AVAudioPCMBuffer,
        skipping: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        guard skipping < source.frameLength else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        let frameCount = source.frameLength - skipping
        guard let destination = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: frameCount
        ) else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        destination.frameLength = frameCount

        let bytesPerFrame = Int(
            source.format.streamDescription.pointee.mBytesPerFrame
        )
        guard bytesPerFrame > 0 else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(
            source.mutableAudioBufferList
        )
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(
            destination.mutableAudioBufferList
        )
        guard sourceBuffers.count == destinationBuffers.count else {
            throw AudioDecoderError.bufferAllocationFailed
        }

        let sourceOffset = Int(skipping) * bytesPerFrame
        let byteCount = Int(frameCount) * bytesPerFrame
        for index in sourceBuffers.indices {
            guard let sourceData = sourceBuffers[index].mData,
                  let destinationData = destinationBuffers[index].mData,
                  sourceOffset + byteCount <= Int(sourceBuffers[index].mDataByteSize),
                  byteCount <= Int(destinationBuffers[index].mDataByteSize) else {
                throw AudioDecoderError.bufferAllocationFailed
            }
            memcpy(destinationData, sourceData.advanced(by: sourceOffset), byteCount)
            destinationBuffers[index].mDataByteSize = UInt32(byteCount)
        }
        return destination
    }

    private func drain(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        continuation: AudioBufferStream.Continuation
    ) async throws {
        while !Task.isCancelled {
            guard let output = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: bufferFrameCount
            ) else {
                throw AudioDecoderError.bufferAllocationFailed
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if let error { throw error }
            if output.frameLength > 0 {
                try await AudioBufferStreamFactory.yieldWithBackpressure(
                    output,
                    to: continuation
                )
            }
            if status == .endOfStream || output.frameLength == 0 { return }
            if status == .error {
                throw AudioDecoderError.decodingFailed("Native PCM converter drain failed")
            }
        }
    }

    private static func dopPlaybackFormat(for carrier: AVAudioFormat) -> AVAudioFormat? {
        #if os(macOS)
        // AVAudioPlayerNode can silently disconnect on SFB's packed 24-bit format.
        // Float32 represents every signed 24-bit word exactly at the same rate and layout.
        if let layout = carrier.channelLayout {
            return AVAudioFormat(standardFormatWithSampleRate: carrier.sampleRate, channelLayout: layout)
        }
        return AVAudioFormat.standardFloatPCM(sampleRate: carrier.sampleRate, channels: carrier.channelCount)
        #else
        return carrier
        #endif
    }

    func dsdOutputFormat(for url: URL, mode: DSDPlaybackMode) throws -> AVAudioFormat? {
        try Self.requireFileURL(url)
        guard isDSD(url) else { return nil }
        let decoder: any SFBAudioEngine.PCMDecoding
        switch mode {
        case .dop:
            decoder = try SFBAudioEngine.DoPDecoder(url: url)
        case .automatic, .pcm:
            decoder = try SFBAudioEngine.DSDPCMDecoder(url: url)
        }
        try decoder.open()
        let format = decoder.processingFormat
        try? decoder.close()
        return mode == .dop ? Self.dopPlaybackFormat(for: format) : format
    }

    /// Probe DSD output format off the caller's executor.
    nonisolated func dsdOutputFormatOffMain(
        for url: URL,
        mode: DSDPlaybackMode
    ) async throws -> sending AVAudioFormat? {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try self.dsdOutputFormat(for: url, mode: mode) })
            }
        }
    }

    func isDSD(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "dsf" || ext == "dff" { return true }
        guard Self.isGenericOrMissingExtension(ext),
              let detected = Self.sniffNativeContainerExtension(at: url) else { return false }
        return detected == "dsf" || detected == "dff"
    }

    /// SFBAudioEngine's URL initializers assert instead of returning an error
    /// when handed a non-file URL. Keep that Objective-C precondition behind a
    /// throwing Swift boundary so failed remote-stream setup cannot terminate
    /// the process.
    private static func requireFileURL(_ url: URL) throws {
        guard url.isFileURL else {
            throw URLError(.unsupportedURL, userInfo: [NSURLErrorKey: url])
        }
    }
}

enum AudioDecoderError: Error, LocalizedError {
    case bufferAllocationFailed
    case converterCreationFailed
    case unsupportedFormat(String)
    case decodingFailed(String)
    case seekUnavailable

    var errorDescription: String? {
        switch self {
        case .bufferAllocationFailed:
            return String(localized: "error_audio_buffer_allocation")
        case .converterCreationFailed:
            return String(localized: "error_audio_converter_creation")
        case .unsupportedFormat(let format):
            return String(
                format: String(localized: "error_audio_unsupported_format %@"),
                format
            )
        case .decodingFailed(let message):
            return String(format: String(localized: "error_audio_decoding %@"), message)
        case .seekUnavailable:
            return String(localized: "error_audio_seek_requires_local_file")
        }
    }
}
