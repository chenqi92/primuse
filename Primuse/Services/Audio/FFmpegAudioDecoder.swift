@preconcurrency import AVFoundation
import Foundation
import PrimuseKit

private final class FFmpegOperationRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var pendingResult: Result<Value, any Error>?
    private var didResolve = false
    private var didStart = false

    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        lock.lock()
        if let pendingResult {
            self.pendingResult = nil
            lock.unlock()
            continuation.resume(with: pendingResult)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    @discardableResult
    func resolve(_ result: Result<Value, any Error>) -> Bool {
        lock.lock()
        guard !didResolve else {
            lock.unlock()
            return false
        }
        didResolve = true
        let continuation = continuation
        self.continuation = nil
        if continuation == nil { pendingResult = result }
        lock.unlock()
        continuation?.resume(with: result)
        return true
    }

    /// Resolves from the watchdog/cancellation side. The side effect runs while
    /// the race lock is held, so a worker that has already started cannot report
    /// itself available between the control-plane win and opening the circuit.
    @discardableResult
    func resolveFromControl(
        _ result: Result<Value, any Error>,
        onStarted: () -> Void
    ) -> Bool {
        lock.lock()
        guard !didResolve else {
            lock.unlock()
            return false
        }
        didResolve = true
        if didStart { onStarted() }
        let continuation = continuation
        self.continuation = nil
        if continuation == nil { pendingResult = result }
        lock.unlock()
        continuation?.resume(with: result)
        return true
    }

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !didResolve else { return false }
        didStart = true
        return true
    }

}

/// A serial execution lane with a token-owned circuit breaker. Playback and
/// metadata probing use separate lanes so an optional whole-file duration scan
/// can never starve realtime packet reads. Each lane can retain at most one
/// uninterruptible vnode call while its circuit rejects all later work.
private final class FFmpegBlockingLane: @unchecked Sendable {
    let name: String
    let queue: DispatchQueue
    private let lock = NSLock()
    private var unavailableToken: UUID?

    init(label: String, qos: DispatchQoS) {
        name = label.hasSuffix("probe-worker") ? "probe" : "playback"
        queue = DispatchQueue(label: label, qos: qos)
    }

    var isUnavailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return unavailableToken != nil
    }

    @discardableResult
    func markUnavailable(for token: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard unavailableToken == nil else { return false }
        unavailableToken = token
        return true
    }

    @discardableResult
    func markAvailable(for token: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard unavailableToken == token else { return false }
        unavailableToken = nil
        return true
    }
}

private struct FFmpegReadSnapshot: Sendable {
    let buffer: AVAudioPCMBuffer?
    let presentationTime: TimeInterval
    let hasPresentationTime: Bool
}

struct FFmpegFileInfoSnapshot: Sendable {
    let duration: TimeInterval
    let sampleRate: Double
    let channelCount: Int
    let bitDepth: Int
    let bitRateKbps: Int
    let codecName: String
    let scene: String?
    let output: String?

    init(_ info: FFmpegAudioFileInfo) {
        duration = info.duration
        sampleRate = info.sampleRate
        channelCount = info.channelCount
        bitDepth = info.bitDepth
        bitRateKbps = info.bitRateKbps
        codecName = info.codecName
        scene = info.spatialLayout
        output = info.outputLayout
    }
}

/// What FFmpeg's demuxer knows about a file beyond its PCM: technical
/// properties plus the container's own tags and attached cover.
struct FFmpegContainerMetadata: Sendable {
    let info: AudioFileInfo
    let tags: [(key: String, value: String)]
    let coverArtData: Data?
}

/// Runs all potentially blocking FFmpeg calls on a private serial queue. The
/// bridge's AVIO interrupt callback normally aborts stalled I/O first; this
/// outer deadline is the control-plane fallback for a dead mounted filesystem
/// whose vnode read never returns to FFmpeg to poll that callback.
private final class FFmpegBridgeWorker: @unchecked Sendable {
    enum LaneKind {
        case playback
        case probe
    }

    private static let bridgeIOTimeout: TimeInterval = 15
    private static let outerOperationTimeout: TimeInterval = 16
    private static let watchdogQueue = DispatchQueue(
        label: "com.welape.yuanyin.ffmpeg-watchdog",
        qos: .userInitiated
    )
    /// Current/gapless decoders share one process-wide lane. If a dead vnode
    /// traps read(2), later playback sessions fail immediately instead of
    /// leaking another blocked thread per skipped track.
    private static let playbackLane = FFmpegBlockingLane(
        label: "com.welape.yuanyin.ffmpeg-worker",
        qos: .userInitiated
    )
    /// Metadata/content probing is isolated from realtime packet reads, but is
    /// independently serial and circuit-bounded for the same dead-mount case.
    private static let probeLane = FFmpegBlockingLane(
        label: "com.welape.yuanyin.ffmpeg-probe-worker",
        qos: .utility
    )
    private let lane: FFmpegBlockingLane
    private let lock = NSLock()
    private let watchdog: DispatchSourceTimer
    private var bridge: FFmpegDecoderBridge?
    private var isCancelled = false
    private var nextOperationID: UInt64 = 0
    private var activeOperationID: UInt64?
    private var activeDeadlineNanos: UInt64 = 0
    private var activeTimeoutHandler: (@Sendable () -> Void)?

    init(laneKind: LaneKind = .playback) {
        lane = laneKind == .playback ? Self.playbackLane : Self.probeLane
        let timer = DispatchSource.makeTimerSource(queue: Self.watchdogQueue)
        watchdog = timer
        // 十几秒的期限,一秒看一次就够:每个解码器在放歌的全程里都带着这个定时器。
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.fireTimeoutIfNeeded() }
        timer.resume()
    }

    deinit { watchdog.cancel() }

    func open(_ url: URL, route: AV3APlaybackRoute?) async throws -> TimeInterval {
        try await performBlocking {
            let bridge = try FFmpegDecoderBridge(
                url: url,
                ioTimeout: Self.bridgeIOTimeout
            )
            guard self.install(bridge) else { throw CancellationError() }
            if let route {
                bridge.configureAV3A(headphones: route.headphones, maximumChannels: 2)
                route.didOpen(FFmpegFileInfoSnapshot(bridge.fileInfo))
            }
            return bridge.fileInfo.duration
        }
    }

    func probe(_ url: URL) async throws -> FFmpegFileInfoSnapshot {
        try await performBlocking {
            FFmpegFileInfoSnapshot(try FFmpegDecoderBridge.probeURL(url))
        }
    }

    func probeMetadata(_ url: URL) async throws -> FFmpegContainerMetadata {
        try await performBlocking {
            let info = try FFmpegDecoderBridge.probeMetadata(for: url)
            return FFmpegContainerMetadata(
                info: AudioFileInfo(
                    duration: info.duration,
                    sampleRate: info.sampleRate,
                    channelCount: info.channelCount,
                    bitDepth: info.bitDepth > 0 ? info.bitDepth : nil,
                    bitRate: info.bitRateKbps > 0 ? info.bitRateKbps : nil,
                    format: info.codecName.uppercased()
                ),
                tags: info.tags.compactMap { pair in
                    pair.count == 2 ? (key: pair[0], value: pair[1]) : nil
                },
                coverArtData: info.coverArtData
            )
        }
    }

    func canDecode(_ url: URL) async throws -> Bool {
        try await performBlocking {
            try FFmpegDecoderBridge.decodeSupport(for: url).boolValue
        }
    }

    func containsDTSSync(_ url: URL) async throws -> Bool {
        try await performBlocking {
            try FFmpegDecoderBridge.dtsSyncResult(for: url).boolValue
        }
    }

    func seek(to time: TimeInterval) async throws {
        try await performBlocking {
            let bridge = try self.requireBridge()
            _ = try bridge.seek(toTime: time)
        }
    }

    func readNextBuffer() async throws -> FFmpegReadSnapshot {
        try await performBlocking {
            let result = try self.requireBridge().readNextBuffer()
            return FFmpegReadSnapshot(
                buffer: result.buffer,
                presentationTime: result.presentationTime,
                hasPresentationTime: result.hasPresentationTime
            )
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let bridge = bridge
        lock.unlock()
        bridge?.cancel()
    }

    private func install(_ bridge: FFmpegDecoderBridge) -> Bool {
        lock.lock()
        if isCancelled {
            lock.unlock()
            bridge.cancel()
            return false
        }
        self.bridge = bridge
        lock.unlock()
        return true
    }

    private func requireBridge() throws -> FFmpegDecoderBridge {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled, let bridge else { throw CancellationError() }
        return bridge
    }

    fileprivate func performBlocking<Value: Sendable>(
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        guard !lane.isUnavailable else { throw URLError(.timedOut) }
        let race = FFmpegOperationRace<Value>()
        let operationToken = UUID()
        let operationID = registerTimeout { [weak self, lane] in
            if race.resolveFromControl(.failure(URLError(.timedOut)), onStarted: {
                if lane.markUnavailable(for: operationToken) {
                    plog("FFmpeg \(lane.name) I/O operation exceeded 16s; opening circuit until the blocked worker returns")
                }
            }) {
                self?.cancel()
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                lane.queue.async { [self, lane] in
                    // Queue wait is bounded too, but once this operation owns
                    // the lane it receives a fresh full I/O budget. Otherwise
                    // a healthy request queued behind a 15-second cooperative
                    // timeout would start with only about one second remaining.
                    // If the queue-wait deadline already won, its handler is
                    // about to resolve the continuation. Do not start the
                    // operation in that narrow handoff window: doing so would
                    // make the stale timeout look like an in-flight I/O stall
                    // and unnecessarily open the lane circuit.
                    guard refreshTimeout(for: operationID) else { return }
                    guard race.begin() else {
                        finishTimeout(for: operationID)
                        return
                    }
                    let result = Result { try operation() }
                    finishTimeout(for: operationID)
                    race.resolve(result)
                    if lane.markAvailable(for: operationToken) {
                        plog("FFmpeg \(lane.name) I/O worker returned; closing circuit")
                    }
                }
            }
        } onCancel: {
            self.finishTimeout(for: operationID)
            if race.resolveFromControl(.failure(CancellationError()), onStarted: {
                if self.lane.markUnavailable(for: operationToken) {
                    plog("FFmpeg \(self.lane.name) I/O operation was cancelled while blocked; opening circuit until the worker returns")
                }
            }) {
                self.cancel()
            }
        }
    }

    private func registerTimeout(
        _ handler: @escaping @Sendable () -> Void
    ) -> UInt64 {
        lock.lock()
        nextOperationID &+= 1
        let operationID = nextOperationID
        activeOperationID = operationID
        let timeoutNanos = UInt64(Self.outerOperationTimeout * 1_000_000_000)
        let now = DispatchTime.now().uptimeNanoseconds
        activeDeadlineNanos = now > UInt64.max - timeoutNanos
            ? UInt64.max : now + timeoutNanos
        activeTimeoutHandler = handler
        lock.unlock()
        return operationID
    }

    private func finishTimeout(for operationID: UInt64) {
        lock.lock()
        if activeOperationID == operationID {
            activeOperationID = nil
            activeDeadlineNanos = 0
            activeTimeoutHandler = nil
        }
        lock.unlock()
    }

    private func refreshTimeout(for operationID: UInt64) -> Bool {
        lock.lock()
        guard activeOperationID == operationID else {
            lock.unlock()
            return false
        }
        let timeoutNanos = UInt64(Self.outerOperationTimeout * 1_000_000_000)
        let now = DispatchTime.now().uptimeNanoseconds
        activeDeadlineNanos = now > UInt64.max - timeoutNanos
            ? UInt64.max : now + timeoutNanos
        lock.unlock()
        return true
    }

    private func fireTimeoutIfNeeded() {
        lock.lock()
        guard activeOperationID != nil,
              activeDeadlineNanos > 0,
              DispatchTime.now().uptimeNanoseconds >= activeDeadlineNanos else {
            lock.unlock()
            return
        }
        activeOperationID = nil
        activeDeadlineNanos = 0
        let handler = activeTimeoutHandler
        activeTimeoutHandler = nil
        lock.unlock()
        handler?()
    }
}

private final class FFmpegInputBufferBox: @unchecked Sendable {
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

/// Coalesces small decoded PCM buffers into native-sized ones before they reach
/// the playback pump. A DTS frame is 512 samples and an AAC packet 1024, so a
/// per-frame handoff pushes roughly 20x more buffers per second than the native
/// decoder's 8192-frame buffers, and every one of them costs the main actor
/// several jobs. Instances are used from a single decode task only, so the
/// scratch buffer needs no locking.
final class PCMBufferAccumulator {
    private let policy: PCMBufferCoalescingPolicy
    private var plan: PCMBufferCoalescingPlan
    private let maximumIncomingFrames: AVAudioFrameCount
    private var scratch: AVAudioPCMBuffer?

    init(
        policy: PCMBufferCoalescingPolicy = PCMBufferCoalescingPolicy(),
        maximumIncomingFrames: AVAudioFrameCount = 8192
    ) {
        self.policy = policy
        self.plan = PCMBufferCoalescingPlan(policy: policy)
        self.maximumIncomingFrames = max(1, maximumIncomingFrames)
    }

    /// Absorbs one decoded buffer and returns the buffers to yield, in order.
    func absorb(_ buffer: AVAudioPCMBuffer) throws -> [AVAudioPCMBuffer] {
        guard buffer.frameLength > 0 else { return [] }
        let action = plan.absorb(
            incomingFrames: Int(buffer.frameLength),
            formatKey: Self.formatKey(for: buffer.format)
        )
        switch action {
        case .passThrough:
            return [buffer]
        case .buffer:
            try append(buffer)
            return []
        case .appendThenFlush:
            try append(buffer)
            return takeScratch().map { [$0] } ?? []
        case .flushThenBuffer:
            let flushed = takeScratch()
            try append(buffer)
            return flushed.map { [$0] } ?? []
        }
    }

    /// End of stream: returns whatever is still accumulated.
    func finish() -> [AVAudioPCMBuffer] {
        guard plan.finish() else {
            scratch = nil
            return []
        }
        return takeScratch().map { [$0] } ?? []
    }

    /// Hands the accumulation buffer off to the caller. The pump retains a
    /// yielded buffer until playback consumes it, so the next accumulation
    /// always starts on a freshly allocated one.
    private func takeScratch() -> AVAudioPCMBuffer? {
        guard let scratch, scratch.frameLength > 0 else {
            self.scratch = nil
            return nil
        }
        self.scratch = nil
        return scratch
    }

    private func append(_ buffer: AVAudioPCMBuffer) throws {
        let destination = try scratchBuffer(
            for: buffer.format,
            appending: buffer.frameLength
        )
        try Self.copy(
            buffer,
            into: destination,
            atFrameOffset: destination.frameLength
        )
        destination.frameLength += buffer.frameLength
    }

    /// Lazily allocates the accumulation buffer for the current output format.
    /// Capacity is the target size plus one maximum input, which is the bound
    /// the coalescing plan guarantees; an unexpectedly large input grows the
    /// buffer instead of overflowing it.
    private func scratchBuffer(
        for format: AVAudioFormat,
        appending incomingFrames: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        let pending = scratch?.frameLength ?? 0
        let required = pending + incomingFrames
        if let scratch,
           scratch.format == format,
           scratch.frameCapacity >= required {
            return scratch
        }
        let capacity = max(
            AVAudioFrameCount(policy.targetFrameCount) + maximumIncomingFrames,
            required
        )
        guard let allocated = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: capacity
        ) else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        allocated.frameLength = 0
        if let scratch, scratch.frameLength > 0, scratch.format == format {
            // Only reached when a single input is larger than the reserve.
            try Self.copy(scratch, into: allocated, atFrameOffset: 0)
            allocated.frameLength = scratch.frameLength
        }
        scratch = allocated
        return allocated
    }

    static func formatKey(for format: AVAudioFormat) -> String {
        "\(format.sampleRate)|\(format.channelCount)|\(format.commonFormat.rawValue)|\(format.isInterleaved)"
    }

    private static func copy(
        _ source: AVAudioPCMBuffer,
        into destination: AVAudioPCMBuffer,
        atFrameOffset frameOffset: AVAudioFrameCount
    ) throws {
        let format = destination.format
        guard source.format.commonFormat == format.commonFormat,
              source.format.channelCount == format.channelCount,
              source.format.isInterleaved == format.isInterleaved,
              frameOffset + source.frameLength <= destination.frameCapacity else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        let frames = Int(source.frameLength)
        let channelCount = Int(format.channelCount)
        let offset = Int(frameOffset)
        switch format.commonFormat {
        case .pcmFormatFloat32:
            try copyChannels(
                from: source.floatChannelData,
                to: destination.floatChannelData,
                frames: frames,
                channelCount: channelCount,
                isInterleaved: format.isInterleaved,
                frameOffset: offset
            )
        case .pcmFormatInt16:
            try copyChannels(
                from: source.int16ChannelData,
                to: destination.int16ChannelData,
                frames: frames,
                channelCount: channelCount,
                isInterleaved: format.isInterleaved,
                frameOffset: offset
            )
        case .pcmFormatInt32:
            try copyChannels(
                from: source.int32ChannelData,
                to: destination.int32ChannelData,
                frames: frames,
                channelCount: channelCount,
                isInterleaved: format.isInterleaved,
                frameOffset: offset
            )
        default:
            // Float64 and the compressed common formats are never produced by
            // these decoders' output format; refuse rather than copy garbage.
            throw AudioDecoderError.bufferAllocationFailed
        }
    }

    private static func copyChannels<Sample>(
        from source: UnsafePointer<UnsafeMutablePointer<Sample>>?,
        to destination: UnsafePointer<UnsafeMutablePointer<Sample>>?,
        frames: Int,
        channelCount: Int,
        isInterleaved: Bool,
        frameOffset: Int
    ) throws {
        guard let source, let destination, frames > 0, channelCount > 0 else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        let sampleStride = MemoryLayout<Sample>.stride
        if isInterleaved {
            // One packed block: every channel of a frame sits side by side.
            memcpy(
                destination[0].advanced(by: frameOffset * channelCount),
                source[0],
                frames * channelCount * sampleStride
            )
        } else {
            for channel in 0..<channelCount {
                memcpy(
                    destination[channel].advanced(by: frameOffset),
                    source[channel],
                    frames * sampleStride
                )
            }
        }
    }
}

/// Broad compatibility fallback built on the LGPL-only FFmpeg runtime.
/// SFBAudioEngine remains the first choice for formats it supports; this
/// decoder covers DTS/DTS-HD, DTS-CD WAV, Dolby, WMA/ATRAC and other formats,
/// and also acts as the content-probing last resort for mislabeled files.
struct AV3APlaybackRoute: Sendable {
    let headphones: Bool
    let didOpen: @Sendable (FFmpegFileInfoSnapshot) -> Void
}

final class FFmpegAudioDecoder: PrimuseAudioDecoder {
    static func containsAV3A(_ url: URL) async -> Bool {
        guard url.isFileURL, let format = AudioFormat.from(fileExtension: url.pathExtension),
              format == .mp4 || format == .m4a else { return false }
        let worker = FFmpegBridgeWorker(laneKind: .probe)
        return (try? await worker.performBlocking {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var probe = ContainerCodecProbe(container: format, fileSize: Int64(clamping: try file.seekToEnd()))
            while case .read(let offset, let length) = probe.step {
                try file.seek(toOffset: UInt64(offset))
                probe.consume(try file.read(upToCount: Int(length)) ?? Data())
            }
            return probe.step == .finished(.av3a)
        }) ?? false
    }

    static let preferredExtensions: Set<String> = [
        "av3a", "aac", "dts", "dtshd", "ac3", "eac3", "ec3", "mlp", "truehd", "thd",
        "wma", "asf", "xma", "oma", "aa3", "at3", "atrac", "amr",
        "awb", "tak", "tta", "wv", "ape", "mpc", "mpp", "shn", "spx",
        "qoa", "dsf", "dff", "dtswav",
        "mka", "webm", "weba", "mp2", "mpa", "mp1", "m2a", "w64", "rf64", "bw64", "ra"
    ]

    func canDecode(url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        // This synchronous protocol hook must never touch a potentially dead
        // mounted filesystem. Content sniffing is routed through the bounded
        // async probe lane by playback, scanning and download call sites.
        return Self.preferredExtensions.contains(ext)
    }

    func canDecodeAsync(url: URL) async throws -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        if Self.preferredExtensions.contains(ext) { return true }
        let worker = FFmpegBridgeWorker(laneKind: .probe)
        if ext == "wav" {
            return try await worker.containsDTSSync(url)
        }
        return try await worker.canDecode(url)
    }

    static func dataContainsDTSSync(_ data: Data) -> Bool {
        FFmpegDecoderBridge.dataContainsDTSSync(data)
    }

    private static func mayBeRawADTS(_ url: URL) -> Bool {
        url.isFileURL && ["aac", "adts"].contains(url.pathExtension.lowercased())
    }

    /// 裸 ADTS AAC 的解复用器按码率估时长(实测 12.03 秒的文件报 12.94 秒), 播放层又拿解码器
    /// 报的时长改写曲库, 会把读标签时逐帧数出的准确值冲掉。完整的本地文件逐帧数一遍;
    /// 认不出帧(ADIF、改了扩展名的别的格式)时返回 nil, 照用 FFmpeg 的。
    static func adtsFrameCountDuration(for url: URL) -> TimeInterval? {
        guard mayBeRawADTS(url),
              let info = ADTSStreamParser.parseFile(at: url),
              info.duration.isFinite, info.duration > 0 else { return nil }
        return info.duration
    }

    /// Tags and cover for containers only FFmpeg opens. Runs on the bounded
    /// probe lane like `fileInfo(for:)`.
    func containerMetadata(for url: URL) async throws -> FFmpegContainerMetadata {
        guard url.isFileURL else { throw AudioDecoderError.unsupportedFormat(url.pathExtension) }
        return try await FFmpegBridgeWorker(laneKind: .probe).probeMetadata(url)
    }

    func fileInfo(for url: URL) async throws -> AudioFileInfo {
        let info = try await FFmpegBridgeWorker(laneKind: .probe).probe(url)
        return AudioFileInfo(
            duration: Self.adtsFrameCountDuration(for: url) ?? info.duration,
            sampleRate: info.sampleRate,
            channelCount: info.channelCount,
            bitDepth: info.bitDepth > 0 ? info.bitDepth : nil,
            bitRate: info.bitRateKbps > 0 ? info.bitRateKbps : nil,
            format: info.codecName.uppercased()
        )
    }

    func decode(
        from url: URL,
        outputFormat: AVAudioFormat
    ) -> AudioBufferStream {
        decode(
            from: url,
            outputFormat: outputFormat,
            startingAt: nil,
            onResolveSourceLength: nil
        )
    }

    func decode(
        from url: URL,
        outputFormat: AVAudioFormat,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)?
    ) -> AudioBufferStream {
        decode(
            from: url,
            outputFormat: outputFormat,
            startingAt: nil,
            onResolveSourceLength: onResolveSourceLength
        )
    }

    /// Opens one decoder session and performs a demuxer-level seek before
    /// yielding PCM. This avoids decoding an entire album image from frame zero.
    func decode(
        from url: URL,
        outputFormat: AVAudioFormat,
        startingAt startTime: TimeInterval?,
        vividRoute: AV3APlaybackRoute? = nil,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)?
    ) -> AudioBufferStream {
        AudioBufferStreamFactory.make { continuation in
            let worker = FFmpegBridgeWorker()
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let duration = try await worker.open(url, route: vividRoute)
                    if let onResolveSourceLength, Self.mayBeRawADTS(url) {
                        // 逐帧数要把整个文件读一遍, 不挡第一块 PCM。
                        Task.detached(priority: .utility) {
                            let resolved = Self.adtsFrameCountDuration(for: url) ?? duration
                            if resolved > 0 { onResolveSourceLength(resolved) }
                        }
                    } else if duration > 0 {
                        onResolveSourceLength?(duration)
                    }
                    if let startTime, startTime > 0 {
                        try await worker.seek(to: startTime)
                    }

                    var converter: AVAudioConverter?
                    var converterSourceFormat: AVAudioFormat?
                    // One decoded frame per yielded buffer would hand the pump
                    // ~94 buffers a second for DTS; coalesce to native size.
                    let accumulator = PCMBufferAccumulator()
                    var exactSeekTarget = startTime.flatMap { $0 > 0 ? $0 : nil }
                    while !Task.isCancelled {
                        let result = try await worker.readNextBuffer()
                        guard var sourceBuffer = result.buffer else { break }
                        if sourceBuffer.frameLength == 0 { continue }
                        if let target = exactSeekTarget,
                           result.hasPresentationTime,
                           sourceBuffer.format.sampleRate > 0 {
                            let bufferStart = result.presentationTime
                            let bufferEnd = bufferStart
                                + Double(sourceBuffer.frameLength) / sourceBuffer.format.sampleRate
                            if bufferEnd <= target {
                                continue
                            }
                            if bufferStart < target {
                                let skip = AVAudioFrameCount(
                                    ((target - bufferStart) * sourceBuffer.format.sampleRate)
                                        .rounded(.down)
                                )
                                if skip >= sourceBuffer.frameLength {
                                    continue
                                }
                                if skip > 0 {
                                    sourceBuffer = try Self.slice(
                                        sourceBuffer,
                                        skipping: skip
                                    )
                                }
                            }
                            exactSeekTarget = nil
                        } else if exactSeekTarget != nil {
                            exactSeekTarget = nil
                        }

                        if let existingConverter = converter,
                           converterSourceFormat != sourceBuffer.format {
                            for output in try Self.drain(
                                converter: existingConverter,
                                outputFormat: outputFormat
                            ) {
                                for coalesced in try accumulator.absorb(output) {
                                    try await AudioBufferStreamFactory.yieldWithBackpressure(
                                        coalesced,
                                        to: continuation
                                    )
                                }
                            }
                            converter = nil
                            converterSourceFormat = nil
                        }

                        let outputBuffer: AVAudioPCMBuffer
                        if sourceBuffer.format == outputFormat {
                            outputBuffer = sourceBuffer
                        } else {
                            if converter == nil || converterSourceFormat != sourceBuffer.format {
                                guard let newConverter = AVAudioConverter(
                                    from: sourceBuffer.format,
                                    to: outputFormat
                                ) else {
                                    throw AudioDecoderError.converterCreationFailed
                                }
                                newConverter.usePlaybackResampling()
                                converter = newConverter
                                converterSourceFormat = sourceBuffer.format
                            }
                            guard let converter else {
                                throw AudioDecoderError.converterCreationFailed
                            }
                            outputBuffer = try Self.convert(
                                sourceBuffer,
                                to: outputFormat,
                                using: converter
                            )
                        }
                        if outputBuffer.frameLength > 0 {
                            for coalesced in try accumulator.absorb(outputBuffer) {
                                try await AudioBufferStreamFactory.yieldWithBackpressure(
                                    coalesced,
                                    to: continuation
                                )
                            }
                        }
                    }
                    if let converter {
                        for output in try Self.drain(
                            converter: converter,
                            outputFormat: outputFormat
                        ) {
                            for coalesced in try accumulator.absorb(output) {
                                try await AudioBufferStreamFactory.yieldWithBackpressure(
                                    coalesced,
                                    to: continuation
                                )
                            }
                        }
                    }
                    try Task.checkCancellation()
                    // The tail of the track lives in the accumulator; it must
                    // reach the pump before the stream closes.
                    for remainder in accumulator.finish() {
                        try await AudioBufferStreamFactory.yieldWithBackpressure(
                            remainder,
                            to: continuation
                        )
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                worker.cancel()
                task.cancel()
            }
        }
    }

    private static func convert(
        _ source: AVAudioPCMBuffer,
        to outputFormat: AVAudioFormat,
        using converter: AVAudioConverter
    ) throws -> AVAudioPCMBuffer {
        let ratio = outputFormat.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(source.frameLength) * ratio)) + 64
        guard let output = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: max(1, capacity)
        ) else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        let input = FFmpegInputBufferBox(source)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if let buffer = input.take() {
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        if let conversionError { throw conversionError }
        if status == .error {
            throw AudioDecoderError.decodingFailed("FFmpeg PCM conversion failed")
        }
        return output
    }

    private static func drain(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat
    ) throws -> [AVAudioPCMBuffer] {
        var drained: [AVAudioPCMBuffer] = []
        while true {
            guard let output = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: 8192
            ) else {
                throw AudioDecoderError.bufferAllocationFailed
            }
            var conversionError: NSError?
            let status = converter.convert(
                to: output,
                error: &conversionError
            ) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if let conversionError { throw conversionError }
            if status == .error {
                throw AudioDecoderError.decodingFailed("FFmpeg PCM converter drain failed")
            }
            if output.frameLength > 0 { drained.append(output) }
            if status == .endOfStream || output.frameLength == 0 { return drained }
        }
    }

    private static func slice(
        _ source: AVAudioPCMBuffer,
        skipping: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        let count = source.frameLength - skipping
        guard count > 0,
              let destination = AVAudioPCMBuffer(
                  pcmFormat: source.format,
                  frameCapacity: count
              ) else {
            throw AudioDecoderError.bufferAllocationFailed
        }
        destination.frameLength = count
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
        let byteCount = Int(count) * bytesPerFrame
        for index in sourceBuffers.indices {
            guard let sourceData = sourceBuffers[index].mData,
                  let destinationData = destinationBuffers[index].mData,
                  sourceOffset + byteCount
                    <= Int(sourceBuffers[index].mDataByteSize) else {
                throw AudioDecoderError.bufferAllocationFailed
            }
            memcpy(
                destinationData,
                sourceData.advanced(by: sourceOffset),
                byteCount
            )
        }
        return destination
    }
}
