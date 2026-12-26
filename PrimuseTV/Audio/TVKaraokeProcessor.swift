#if os(tvOS)
import AVFoundation
import Darwin
import Foundation
import MediaToolbox
import os.lock
import PrimuseKit

/// Karaoke settings shared by every AVPlayer tap on Apple TV, and what the
/// taps report back. The render state itself lives in one
/// `TVKaraokeTapRenderer` per tap: AVPlayer may prepare the next item's tap
/// before it has released the previous one, so nothing a tap allocates can
/// be shared.
///
/// The tap callback is a realtime thread, so settings and stem leases cross
/// over through try-locks (`withLockIfAvailable`). Scalar settings live
/// separately from the active stem so 20 Hz parameter updates never contend
/// with stem lifetime management, and stems are pinned by an active-reader
/// count and reclaimed strictly off the audio thread.
final class TVKaraokeProcessor: @unchecked Sendable {
    struct Settings: Equatable, Sendable {
        var isActive = false
        /// 0 keeps the vocal, 1 removes it.
        var reduction: Float = 1
        var capturesVocal = false
        var bypassesVocalReduction = false
        /// Where stem frame 0 sits in the playing item: a CUE track's start
        /// in the whole file, 0 otherwise.
        var stemTimeOffset: Double = 0
        /// Karaoke key change in semitones; 0 bypasses the shifter.
        var keyShift = 0
    }

    struct Report: Sendable {
        var isEffectivelyMono = false
        var isProcessing = false
        var sampleRate: Double = 44_100
    }

    fileprivate struct StemReadLease {
        let id: UInt64
        let samples: UnsafePointer<Int16>
        let frames: Int
    }

    /// Pure value-type view read by the realtime audio thread (zero ARC operations).
    private struct ActiveStem {
        var id: UInt64 = 0
        var samples: UnsafePointer<Int16>?
        var frames = 0
        var activeReaders = 0
    }

    private struct RetiredStem {
        let id: UInt64
        let track: TVKaraokeStemTrack
        var activeReaders: Int
    }

    private struct StemState: @unchecked Sendable {
        var nextID: UInt64 = 1
        var active = ActiveStem()
        var activeTrack: TVKaraokeStemTrack?
        var retired: [RetiredStem] = []
    }

    fileprivate let settings = OSAllocatedUnfairLock(initialState: Settings())
    fileprivate let report = OSAllocatedUnfairLock(initialState: Report())
    private let stemState = OSAllocatedUnfairLock(initialState: StemState())
    /// Mono estimate of the removed vocal, for the reference melody.
    let vocalRing = TVKaraokeSampleRing(capacity: 1 << 16)

    func update(_ newValue: Settings) {
        if newValue.isActive || newValue.capturesVocal {
            vocalRing.prepareStorage()
        }
        settings.withLock { $0 = newValue }
    }

    /// Installs or removes the active AI vocal stem from a non-realtime thread.
    /// Returns `true` when at least one retired stem is still pinned by an in-flight
    /// render callback and should be reclaimed shortly via `reclaimRetiredStems()`.
    @discardableResult
    func setStem(_ track: TVKaraokeStemTrack?) -> Bool {
        let (reclaimed, hasPending): ([TVKaraokeStemTrack], Bool) = stemState.withLock { state in
            var readyToFree: [TVKaraokeStemTrack] = []
            if let previous = state.activeTrack {
                let previousID = state.active.id
                let previousReaders = state.active.activeReaders
                state.active = ActiveStem()
                state.activeTrack = nil
                if previousReaders > 0 {
                    state.retired.append(RetiredStem(id: previousID, track: previous, activeReaders: previousReaders))
                } else {
                    readyToFree.append(previous)
                }
            }
            if let track, track.frames > 0 {
                let id = state.nextID
                state.nextID &+= 1
                state.active = ActiveStem(id: id, samples: track.samples, frames: track.frames, activeReaders: 0)
                state.activeTrack = track
            }
            Self.collectFinishedRetiredStems(from: &state, into: &readyToFree)
            return (readyToFree, !state.retired.isEmpty)
        }
        // Release reclaimed tracks outside the lock on this non-realtime thread.
        _ = reclaimed
        return hasPending
    }

    /// Releases any retired stems whose render callbacks have finished.
    /// Must only be called from non-realtime threads.
    @discardableResult
    func reclaimRetiredStems() -> Bool {
        let (reclaimed, hasPending): ([TVKaraokeStemTrack], Bool) = stemState.withLock { state in
            guard !state.retired.isEmpty else { return ([], false) }
            var readyToFree: [TVKaraokeStemTrack] = []
            Self.collectFinishedRetiredStems(from: &state, into: &readyToFree)
            return (readyToFree, !state.retired.isEmpty)
        }
        _ = reclaimed
        return hasPending
    }

    var isEffectivelyMono: Bool { report.withLock { $0.isEffectivelyMono } }
    var isProcessing: Bool { report.withLock { $0.isProcessing } }
    /// Sample rate of the most recently prepared tap.
    var sampleRate: Double { report.withLock { $0.sampleRate } }
    var retiredStemCount: Int { stemState.withLock { $0.retired.count } }
    var hasActiveStem: Bool { stemState.withLock { $0.active.samples != nil && $0.active.frames > 0 } }

    /// Realtime audio thread: flushes any deferred releases and pins the current stem
    /// without blocking, allocating, or touching Swift reference counts.
    fileprivate func beginStemRead(
        flushing pending: UnsafeMutablePointer<UInt64>,
        pendingCount: inout Int
    ) -> StemReadLease? {
        stemState.withLockIfAvailableUnchecked { state in
            if pendingCount > 0 {
                for i in 0..<pendingCount {
                    Self.decrementReader(id: pending[i], in: &state)
                }
                pendingCount = 0
            }
            guard let samples = state.active.samples, state.active.frames > 0 else { return nil }
            state.active.activeReaders += 1
            return StemReadLease(id: state.active.id, samples: samples, frames: state.active.frames)
        } ?? nil
    }

    /// Realtime audio thread: unpins `id` without blocking or deallocating.
    /// If the lock is momentarily busy, queues `id` in the tap's fixed scratch array.
    fileprivate func endStemRead(
        id: UInt64,
        pending: UnsafeMutablePointer<UInt64>,
        pendingCount: inout Int,
        pendingCapacity: Int
    ) {
        let released = stemState.withLockIfAvailable { state -> Bool in
            Self.decrementReader(id: id, in: &state)
            return true
        } ?? false
        if !released, pendingCount < pendingCapacity {
            pending[pendingCount] = id
            pendingCount += 1
        }
    }

    /// Realtime audio thread: best-effort flush when no stem read is started.
    fileprivate func flushPendingReleasesNonBlocking(
        _ pending: UnsafeMutablePointer<UInt64>,
        count: inout Int
    ) {
        guard count > 0 else { return }
        _ = stemState.withLockIfAvailableUnchecked { state in
            for i in 0..<count {
                Self.decrementReader(id: pending[i], in: &state)
            }
            count = 0
        }
    }

    /// Non-realtime thread (`unprepare` / `deinit`): drains any pending release IDs
    /// and frees retired stems that are no longer pinned.
    fileprivate func flushPendingReleasesBlocking(
        _ pending: UnsafeMutablePointer<UInt64>,
        count: inout Int
    ) {
        guard count > 0 else { return }
        let reclaimed: [TVKaraokeStemTrack] = stemState.withLockUnchecked { state in
            for i in 0..<count {
                Self.decrementReader(id: pending[i], in: &state)
            }
            count = 0
            var readyToFree: [TVKaraokeStemTrack] = []
            Self.collectFinishedRetiredStems(from: &state, into: &readyToFree)
            return readyToFree
        }
        _ = reclaimed
    }

    private static func decrementReader(id: UInt64, in state: inout StemState) {
        if state.active.id == id {
            if state.active.activeReaders > 0 {
                state.active.activeReaders -= 1
            }
            return
        }
        for index in state.retired.indices where state.retired[index].id == id {
            if state.retired[index].activeReaders > 0 {
                state.retired[index].activeReaders -= 1
            }
            return
        }
    }

    private static func collectFinishedRetiredStems(
        from state: inout StemState,
        into readyToFree: inout [TVKaraokeStemTrack]
    ) {
        guard !state.retired.isEmpty else { return }
        state.retired.removeAll { entry in
            if entry.activeReaders == 0 {
                readyToFree.append(entry.track)
                return true
            }
            return false
        }
    }

    #if DEBUG
    func withSettingsLockHeldForTesting<T>(_ body: () throws -> T) rethrows -> T {
        try settings.withLockUnchecked { _ in try body() }
    }

    func beginStemReadForTesting() -> UInt64? {
        stemState.withLock { state -> UInt64? in
            guard state.active.samples != nil, state.active.frames > 0 else { return nil }
            state.active.activeReaders += 1
            return state.active.id
        }
    }

    func endStemReadForTesting(id: UInt64) {
        stemState.withLock { state in
            Self.decrementReader(id: id, in: &state)
        }
    }
    #endif
}

/// One tap's render state. Created with the tap, released in its
/// `finalize` callback.
final class TVKaraokeTapRenderer: @unchecked Sendable {
    private static let pendingReleaseCapacity = 32
    private let processor: TVKaraokeProcessor
    private var reducer: KaraokeVocalReducer?
    private var shifter: KaraokePitchShifter?
    private var cachedSettings = TVKaraokeProcessor.Settings()
    private var vocal: UnsafeMutablePointer<Float>?
    private var vocalCapacity = 0
    private var stemGain: Float = 0
    private var shiftedLastBuffer = false
    private var sampleRate: Double = 44_100
    private let shiftPointers = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
    private let pendingReleaseIDs = UnsafeMutablePointer<UInt64>.allocate(capacity: pendingReleaseCapacity)
    private var pendingReleaseCount = 0

    init(processor: TVKaraokeProcessor) {
        self.processor = processor
    }

    deinit {
        processor.flushPendingReleasesBlocking(pendingReleaseIDs, count: &pendingReleaseCount)
        vocal?.deallocate()
        shiftPointers.deallocate()
        pendingReleaseIDs.deallocate()
    }

    /// `prepare`: the tap's processing format is known.
    func configure(format: AudioStreamBasicDescription, maxFrames: Int) {
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isPlanar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 44_100
        if isFloat, isPlanar, format.mChannelsPerFrame == 2, format.mBitsPerChannel == 32 {
            reducer = KaraokeVocalReducer(sampleRate: sampleRate)
            shifter = KaraokePitchShifter(sampleRate: sampleRate, channelCount: 2)
        } else {
            reducer = nil
            shifter = nil
        }
        vocal?.deallocate()
        vocalCapacity = max(4_096, maxFrames)
        vocal = .allocate(capacity: vocalCapacity)
        vocal?.initialize(repeating: 0, count: vocalCapacity)
        let rate = sampleRate
        processor.report.withLock { $0.sampleRate = rate }
    }

    func unprepare() {
        processor.flushPendingReleasesBlocking(pendingReleaseIDs, count: &pendingReleaseCount)
        reducer = nil
        shifter = nil
    }

    /// `process`, after the source audio was pulled into `bufferList`.
    /// `sourceTime` is where the buffer starts in the item, in seconds.
    func process(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int,
        startOfStream: Bool,
        sourceTime: Double?
    ) {
        if let latest = processor.settings.withLockIfAvailable({ $0 }) {
            cachedSettings = latest
        }
        guard let reducer, frameCount > 0 else {
            if pendingReleaseCount > 0 {
                processor.flushPendingReleasesNonBlocking(pendingReleaseIDs, count: &pendingReleaseCount)
            }
            return
        }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let requiredBytes = frameCount * MemoryLayout<Float>.stride
        guard buffers.count == 2,
              Int(buffers[0].mDataByteSize) >= requiredBytes,
              Int(buffers[1].mDataByteSize) >= requiredBytes,
              let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return }
        if startOfStream {
            reducer.restartAfterDiscontinuity()
            processor.vocalRing.reset()
            shifter?.reset()
        }
        let settings = cachedSettings
        let reducesVocal = settings.isActive && !settings.bypassesVocalReduction
        defer { shiftKey(left: left, right: right, frameCount: frameCount, settings: settings) }

        // AI stem: pin the active track for the duration of this render callback so it
        // cannot be deallocated mid-read, and process arbitrarily large buffers in chunks
        // bounded by `vocalCapacity`.
        if let sourceTime, sourceTime.isFinite, let vocal,
           let lease = processor.beginStemRead(flushing: pendingReleaseIDs, pendingCount: &pendingReleaseCount) {
            defer {
                processor.endStemRead(
                    id: lease.id,
                    pending: pendingReleaseIDs,
                    pendingCount: &pendingReleaseCount,
                    pendingCapacity: Self.pendingReleaseCapacity
                )
            }
            let start = Int(((sourceTime - settings.stemTimeOffset) * sampleRate).rounded())
            let target: Float = reducesVocal ? settings.reduction : 0
            let from = stemGain
            stemGain = target
            let step = (target - from) / Float(frameCount)
            let scale: Float = 1 / 32_767
            var offset = 0
            while offset < frameCount {
                let count = min(vocalCapacity, frameCount - offset)
                for i in 0..<count {
                    let frame = offset + i
                    let index = start + frame
                    guard index >= 0, index < lease.frames else {
                        vocal[i] = 0
                        continue
                    }
                    let stemLeft = Float(lease.samples[2 * index]) * scale
                    let stemRight = Float(lease.samples[2 * index + 1]) * scale
                    let gain = from + step * Float(frame)
                    left[frame] -= gain * stemLeft
                    right[frame] -= gain * stemRight
                    vocal[i] = (stemLeft + stemRight) * 0.5
                }
                if settings.capturesVocal {
                    processor.vocalRing.write(vocal, count: count)
                }
                if reducer.phase != .bypassed {
                    reducer.process(
                        left: left + offset,
                        right: right + offset,
                        frameCount: count,
                        isActive: false,
                        reduction: 0
                    )
                }
                offset += count
            }
            _ = processor.report.withLockIfAvailable {
                $0.isEffectivelyMono = false
                $0.isProcessing = true
            }
            return
        }
        if pendingReleaseCount > 0 {
            processor.flushPendingReleasesNonBlocking(pendingReleaseIDs, count: &pendingReleaseCount)
        }
        stemGain = 0
        if !reducesVocal, reducer.phase == .bypassed { return }

        // Very large pulls (rare) are processed in slices the scratch fits.
        var offset = 0
        while offset < frameCount {
            let count = min(vocalCapacity, frameCount - offset)
            let vocalOut = settings.capturesVocal ? vocal : nil
            reducer.process(
                left: left + offset,
                right: right + offset,
                frameCount: count,
                isActive: reducesVocal,
                reduction: settings.reduction,
                vocal: vocalOut
            )
            if let vocalOut {
                processor.vocalRing.write(vocalOut, count: count)
            }
            offset += count
        }
        let mono = reducer.isEffectivelyMono
        let processing = reducer.phase != .bypassed
        _ = processor.report.withLockIfAvailable {
            $0.isEffectivelyMono = mono
            $0.isProcessing = processing
        }
    }

    /// The key change runs last, on whatever the vocal remover left.
    private func shiftKey(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int,
        settings: TVKaraokeProcessor.Settings
    ) {
        guard let shifter else { return }
        guard settings.isActive, settings.keyShift != 0 else {
            shiftedLastBuffer = false
            return
        }
        // Starting afresh avoids replaying stale audio from an earlier use.
        if !shiftedLastBuffer { shifter.reset() }
        shiftedLastBuffer = true
        shiftPointers[0] = left
        shiftPointers[1] = right
        shifter.process(
            UnsafeMutableBufferPointer(start: shiftPointers, count: 2),
            frameCount: frameCount,
            semitones: Double(settings.keyShift)
        )
    }
}

/// A vocal stem at the tap's sample rate, 16-bit interleaved stereo.
/// Immutable once built so the render thread can read it while pinned.
final class TVKaraokeStemTrack: @unchecked Sendable {
    private enum Backing: @unchecked Sendable {
        case owned(UnsafeMutablePointer<Int16>)
        case mapped(NSData)
    }

    let songID: String
    let frames: Int
    let sampleRate: Double
    let samples: UnsafePointer<Int16>
    private let backing: Backing

    init(songID: String, left: [Float], right: [Float], sampleRate: Double) {
        self.songID = songID
        frames = min(left.count, right.count)
        self.sampleRate = sampleRate
        let storage = UnsafeMutablePointer<Int16>.allocate(capacity: max(1, frames * 2))
        for i in 0..<frames {
            storage[2 * i] = Int16(max(-32_768, min(32_767, (left[i] * 32_767).rounded())))
            storage[2 * i + 1] = Int16(max(-32_768, min(32_767, (right[i] * 32_767).rounded())))
        }
        samples = UnsafePointer(storage)
        backing = .owned(storage)
    }

    private init(songID: String, mappedData: NSData, byteOffset: Int, frames: Int, sampleRate: Double) {
        self.songID = songID
        self.frames = frames
        self.sampleRate = sampleRate
        let pointer = mappedData.bytes.advanced(by: byteOffset)
        _ = madvise(UnsafeMutableRawPointer(mutating: mappedData.bytes), mappedData.length, MADV_SEQUENTIAL)
        samples = pointer.assumingMemoryBound(to: Int16.self)
        backing = .mapped(mappedData)
    }

    private init(songID: String, ownedSamples: UnsafeMutablePointer<Int16>, frames: Int, sampleRate: Double) {
        self.songID = songID
        self.frames = frames
        self.sampleRate = sampleRate
        samples = UnsafePointer(ownedSamples)
        backing = .owned(ownedSamples)
    }

    /// Loads a `.kvst` stem file on disk at `targetSampleRate`, memory-mapping directly
    /// when rates match and stream-resampling in bounded 8,192-frame chunks otherwise.
    static func load(fromFileAt url: URL, songID: String, targetSampleRate: Double) throws -> TVKaraokeStemTrack? {
        try Task.checkCancellation()
        guard targetSampleRate.isFinite, targetSampleRate > 0 else { return nil }
        let mapped = try NSData(contentsOf: url, options: .mappedIfSafe)
        let data = mapped as Data
        guard let header = KaraokeStemFile.header(of: data),
              header.sampleRate > 0, header.frames > 0 else { return nil }
        #if _endian(little)
        if abs(header.sampleRate - targetSampleRate) < 0.5 {
            return TVKaraokeStemTrack(
                songID: songID,
                mappedData: mapped,
                byteOffset: KaraokeStemFile.payloadByteOffset,
                frames: header.frames,
                sampleRate: targetSampleRate
            )
        }
        #endif
        return try decode(from: data, songID: songID, targetSampleRate: targetSampleRate)
    }

    /// Decodes and resamples a `.kvst` payload in bounded 8,192-frame chunks (looping
    /// `AVAudioConverter` until `.endOfStream`), writing Int16 samples directly to a
    /// file-backed mapping to avoid multi-copy full-track float buffers in RAM.
    static func decode(from data: Data, songID: String, targetSampleRate: Double) throws -> TVKaraokeStemTrack? {
        try Task.checkCancellation()
        guard targetSampleRate.isFinite, targetSampleRate > 0,
              let header = KaraokeStemFile.header(of: data),
              header.sampleRate > 0, header.frames > 0 else { return nil }

        let estimatedFrames = Int(ceil(Double(header.frames) * targetSampleRate / header.sampleRate)) + 4_096
        if abs(header.sampleRate - targetSampleRate) < 0.5 {
            let payloadBytes = header.frames * 4
            let startOffset = KaraokeStemFile.payloadByteOffset
            guard data.count >= startOffset + payloadBytes else { return nil }
            return try makeBackedTrack(songID: songID, sampleRate: targetSampleRate, frameCapacity: header.frames) { writeChunk in
                let chunkFrames = 8_192
                var scratch = [Int16](repeating: 0, count: chunkFrames * 2)
                var offset = 0
                while offset < header.frames {
                    try Task.checkCancellation()
                    let count = min(chunkFrames, header.frames - offset)
                    data.withUnsafeBytes { raw in
                        for i in 0..<count {
                            let base = startOffset + (offset + i) * 4
                            scratch[2 * i] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: base, as: Int16.self))
                            scratch[2 * i + 1] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: base + 2, as: Int16.self))
                        }
                    }
                    try scratch.withUnsafeBufferPointer { buffer in
                        try writeChunk(UnsafeBufferPointer(rebasing: buffer.prefix(count * 2)))
                    }
                    offset += count
                }
                return header.frames
            }
        }

        let chunkCapacity: AVAudioFrameCount = 8_192
        guard let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: header.sampleRate, channels: 2),
              let targetFormat = AVAudioFormat(standardFormatWithSampleRate: targetSampleRate, channels: 2),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
              let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkCapacity),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: chunkCapacity) else {
            return nil
        }

        return try makeBackedTrack(songID: songID, sampleRate: targetSampleRate, frameCapacity: estimatedFrames) { writeChunk in
            var scratch = [Int16](repeating: 0, count: Int(chunkCapacity) * 2)
            var sourceOffset = 0
            var writtenFrames = 0
            var inputError: Error?
            var emptyPasses = 0

            while true {
                try Task.checkCancellation()
                outputBuffer.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: outputBuffer, error: &conversionError) { requested, inputStatus in
                    guard sourceOffset < header.frames,
                          let srcChannels = sourceBuffer.floatChannelData else {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    let count = min(header.frames - sourceOffset, Int(min(chunkCapacity, requested)))
                    guard count > 0, KaraokeStemFile.readFrames(
                        data,
                        range: sourceOffset..<(sourceOffset + count),
                        left: srcChannels[0],
                        right: srcChannels[1]
                    ) else {
                        inputError = CocoaError(.fileReadCorruptFile)
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    sourceBuffer.frameLength = AVAudioFrameCount(count)
                    sourceOffset += count
                    inputStatus.pointee = .haveData
                    return sourceBuffer
                }
                if let inputError { throw inputError }
                if let conversionError { throw conversionError }
                guard status != .error else { throw CocoaError(.fileReadCorruptFile) }
                let count = Int(outputBuffer.frameLength)
                if count > 0, let channels = outputBuffer.floatChannelData {
                    for i in 0..<count {
                        scratch[2 * i] = Int16(max(-32_768, min(32_767, (channels[0][i] * 32_767).rounded())))
                        scratch[2 * i + 1] = Int16(max(-32_768, min(32_767, (channels[1][i] * 32_767).rounded())))
                    }
                    try scratch.withUnsafeBufferPointer { buffer in
                        try writeChunk(UnsafeBufferPointer(rebasing: buffer.prefix(count * 2)))
                    }
                    writtenFrames += count
                    emptyPasses = 0
                } else {
                    emptyPasses += 1
                }
                if status == .endOfStream { break }
                guard emptyPasses < 3 else { throw CocoaError(.fileReadCorruptFile) }
            }
            guard writtenFrames > 0 else { throw CocoaError(.fileReadCorruptFile) }
            return writtenFrames
        }
    }

    private static func makeBackedTrack(
        songID: String,
        sampleRate: Double,
        frameCapacity: Int,
        produce: ((UnsafeBufferPointer<Int16>) throws -> Void) throws -> Int
    ) throws -> TVKaraokeStemTrack {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-karaoke-stem-\(UUID().uuidString).pcm")
        if FileManager.default.createFile(atPath: tempURL.path, contents: nil) {
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let handle = try FileHandle(forWritingTo: tempURL)
            let totalFrames: Int
            do {
                totalFrames = try produce { chunk in
                    let raw = UnsafeRawBufferPointer(chunk)
                    guard !raw.isEmpty else { return }
                    try handle.write(contentsOf: raw)
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard totalFrames > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let mapped = try NSData(contentsOf: tempURL, options: .mappedIfSafe)
            guard mapped.length >= totalFrames * 4 else { throw CocoaError(.fileReadCorruptFile) }
            // Unlinking after mmap keeps the vnode alive until NSData deallocates, guaranteeing zero leaked temp files.
            return TVKaraokeStemTrack(
                songID: songID,
                mappedData: mapped,
                byteOffset: 0,
                frames: totalFrames,
                sampleRate: sampleRate
            )
        }

        // Fallback if temporary directory is unavailable: single direct Int16 allocation.
        guard frameCapacity > 0, frameCapacity <= Int.max / 2 else { throw CocoaError(.fileReadCorruptFile) }
        let storage = UnsafeMutablePointer<Int16>.allocate(capacity: frameCapacity * 2)
        var writtenSamples = 0
        do {
            let totalFrames = try produce { chunk in
                guard writtenSamples + chunk.count <= frameCapacity * 2 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if let base = chunk.baseAddress, !chunk.isEmpty {
                    (storage + writtenSamples).update(from: base, count: chunk.count)
                }
                writtenSamples += chunk.count
            }
            guard totalFrames > 0, totalFrames * 2 <= writtenSamples else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return TVKaraokeStemTrack(songID: songID, ownedSamples: storage, frames: totalFrames, sampleRate: sampleRate)
        } catch {
            storage.deallocate()
            throw error
        }
    }

    func onsets() -> [KaraokeOnset] {
        let mono = (0..<frames).map { (Float(samples[2 * $0]) + Float(samples[2 * $0 + 1])) / 65_534 }
        return KaraokeOnsetDetector.onsets(in: mono, sampleRate: sampleRate)
    }

    deinit {
        if case .owned(let storage) = backing {
            storage.deallocate()
        }
    }
}

/// Single-writer ring for the render thread: writes never block (a busy
/// reader just costs that block), reads copy the newest samples.
final class TVKaraokeSampleRing: @unchecked Sendable {
    private struct State {
        var storage: [Float]
        var written = 0
        var consumed = 0
    }

    let capacity: Int
    private let state: OSAllocatedUnfairLock<State>

    init(capacity: Int) {
        self.capacity = capacity
        state = OSAllocatedUnfairLock(initialState: State(storage: []))
    }

    func prepareStorage() {
        let capacity = self.capacity
        let needsAllocation = state.withLock { $0.storage.isEmpty }
        guard needsAllocation else { return }
        let allocated = [Float](repeating: 0, count: capacity)
        state.withLock { state in
            if state.storage.isEmpty {
                state.storage = allocated
            }
        }
    }

    func write(_ samples: UnsafePointer<Float>, count: Int) {
        let capacity = self.capacity
        // The pointer is only read synchronously inside the lock.
        _ = state.withLockIfAvailableUnchecked { state in
            guard state.storage.count == capacity else { return }
            for i in 0..<count {
                state.storage[(state.written + i) % capacity] = samples[i]
            }
            state.written += count
        }
    }

    /// The newest `count` samples when enough new ones arrived since the
    /// last read.
    func readLatest(_ count: Int) -> [Float]? {
        let capacity = self.capacity
        return state.withLock { state -> [Float]? in
            guard state.storage.count == capacity, count <= capacity, state.written >= count, state.written > state.consumed else { return nil }
            let start = state.written - count
            state.consumed = state.written
            return (0..<count).map { state.storage[(start + $0) % capacity] }
        }
    }

    func reset() {
        _ = state.withLockIfAvailable { $0.consumed = $0.written }
    }
}
#endif
