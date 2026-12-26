import AVFoundation
import Foundation
import Observation
import os
import PrimuseKit
#if canImport(UIKit)
import UIKit
#endif

/// Reads the vocal-estimate and microphone rings off the main actor and
/// turns their newest windows into MIDI notes.
actor KaraokePitchAnalyzer {
    struct Reading: Sendable {
        var reference: Double?
        var sung: Double?
    }

    /// Voice needs nothing above ~1.1 kHz, so windows are halved in rate
    /// before YIN: a quarter of the work for the same resolution.
    private static let decimation = 2
    private static let analysisWindow = 2_048
    /// The vocal estimate carries other centred instruments; only confident
    /// readings count as melody.
    private static let referenceConfidence = 0.8
    private static let sungConfidence = 0.6

    private let vocalRing: KaraokeSampleRing
    private let microphoneRing: KaraokeSampleRing
    private var vocalDetector: KaraokePitchDetector?
    private var microphoneDetector: KaraokePitchDetector?
    private var raw = [Float](repeating: 0, count: analysisWindow * decimation)
    private var window = [Float](repeating: 0, count: analysisWindow)

    init(vocalRing: KaraokeSampleRing, microphoneRing: KaraokeSampleRing) {
        self.vocalRing = vocalRing
        self.microphoneRing = microphoneRing
    }

    func analyze(vocalSampleRate: Double, microphoneSampleRate: Double) -> Reading {
        vocalDetector = detector(vocalDetector, rate: vocalSampleRate)
        microphoneDetector = detector(microphoneDetector, rate: microphoneSampleRate)
        var reading = Reading()
        if let estimate = latestPitch(from: vocalRing, detector: vocalDetector),
           estimate.confidence >= Self.referenceConfidence {
            reading.reference = estimate.midiNote
        }
        if let estimate = latestPitch(from: microphoneRing, detector: microphoneDetector),
           estimate.confidence >= Self.sungConfidence {
            reading.sung = estimate.midiNote
        }
        return reading
    }

    private func detector(_ current: KaraokePitchDetector?, rate: Double) -> KaraokePitchDetector? {
        let decimatedRate = rate / Double(Self.decimation)
        guard rate > 0 else { return nil }
        if let current, current.sampleRate == decimatedRate { return current }
        return KaraokePitchDetector(sampleRate: decimatedRate, windowSize: Self.analysisWindow)
    }

    private func latestPitch(
        from ring: KaraokeSampleRing,
        detector: KaraokePitchDetector?
    ) -> KaraokePitchEstimate? {
        guard let detector else { return nil }
        let count = Self.analysisWindow * Self.decimation
        let fresh = raw.withUnsafeMutableBufferPointer { ring.readLatest(count, into: $0.baseAddress!) }
        guard fresh else { return nil }
        for index in 0..<Self.analysisWindow {
            // Pair averaging doubles as a crude anti-alias filter.
            window[index] = (raw[index * 2] + raw[index * 2 + 1]) * 0.5
        }
        return window.withUnsafeBufferPointer { detector.detect($0) }
    }
}

/// A finished song sung with the microphone on.
struct KaraokePerformance: Identifiable, Sendable {
    let id = UUID()
    let songTitle: String
    let artistName: String
    let summary: KaraokeScoreSummary
    let bestLineText: String?
    var recordingURL: URL?
}

/// Everything karaoke mode does while the karaoke stage is open. Closing
/// the stage ends the session and puts playback back exactly as it was.
@MainActor
@Observable
final class KaraokeSession {

    let player: AudioPlayerService
    @ObservationIgnored private let engine: AudioEngine
    @ObservationIgnored private let defaults: UserDefaults

    /// 1 keeps the original vocal, 0 removes it.
    var vocalLevel: Double {
        didSet {
            // @Observable 把 didSet 挪到底层存储上，这里回写走的是带观察的 setter，
            // 会再进一次 didSet；不比较就回写会无限递归把栈撑爆。
            let clamped = vocalLevel.isFinite ? min(1, max(0, vocalLevel)) : Self.defaultVocalLevel
            guard clamped == vocalLevel else {
                vocalLevel = clamped
                return
            }
            defaults.set(vocalLevel, forKey: Self.vocalLevelKey)
            applyRenderSettings()
        }
    }

    var keyShift = 0 {
        didSet {
            let clamped = KaraokeKeyShiftPolicy.clamped(keyShift)
            guard clamped == keyShift else {
                keyShift = clamped
                return
            }
            applyRenderSettings()
        }
    }

    var part: KaraokePart = .all {
        didSet {
            guard part != oldValue else { return }
            rebuildScorer()
        }
    }

    private(set) var isActive = false
    private(set) var availability: KaraokeAvailability = .noSong
    private(set) var isEffectivelyMono = false
    private(set) var songID: String?
    private(set) var stageLyrics = KaraokeLyricsSnapshot()
    private(set) var isLoadingLyrics = false
    /// The library's instrumental version of the playing song, when one exists.
    private(set) var instrumentalCompanion: Song?
    /// What is playing is an instrumental (a paired companion or a backing
    /// track played directly): nothing to reduce, lyrics come from the original.
    private var isInstrumentalFile = false
    let embeddedAudio = EmbeddedKaraokePlayback()
    /// Title of the sung original the lyrics were borrowed from.
    private(set) var lyricsBorrowedFromTitle: String?
    private var isSwitchingFile = false

    /// Only turning this on requests a model download.
    var aiSeparationEnabled: Bool {
        didSet {
            defaults.set(aiSeparationEnabled, forKey: Self.aiSeparationKey)
            if aiSeparationEnabled {
                separation.downloadModel()
            } else {
                removeStem()
            }
        }
    }
    let separation = KaraokeSeparationService.shared

    /// Practice speed; the key stays. Not kept once the stage closes.
    var practiceRate: Double = 1 {
        didSet {
            guard practiceRate != oldValue else { return }
            applyPracticeRate()
            if isPracticing, isRecording { finishRecording() }
        }
    }
    /// The lines being played over and over.
    private(set) var loop: KaraokePracticePolicy.Loop?

    /// Brings the original vocal back while the singer is silent in their line.
    var vocalAssistEnabled: Bool {
        didSet {
            defaults.set(vocalAssistEnabled, forKey: Self.vocalAssistKey)
            applyRenderSettings()
        }
    }
    /// The original vocal is helping out right now.
    private(set) var isVocalAssisting = false
    /// The stage shows the key, speed, AI and other tuning rows, not just
    /// the one-line summary of them. Remembered across visits.
    var isTuningExpanded: Bool {
        didSet { defaults.set(isTuningExpanded, forKey: Self.tuningExpandedKey) }
    }
    /// Assist gave up for this song: the microphone hears the playback.
    private(set) var isVocalAssistSuppressed = false
    /// The AI stem for this song is loaded into the playback graph.
    private(set) var isStemActive = false
    /// The stem is aligned with what is playing and being subtracted.
    private(set) var isStemLocked = false

    private(set) var microphoneState: MicrophoneState = .off
    private(set) var canMonitor = false
    var isMonitoring = false {
        didSet { microphone.monitorVolume = isMonitoring && canMonitor ? 1 : 0 }
    }
    private(set) var pitchHistory: [PitchPoint] = []
    private(set) var liveLineScore: KaraokeLineScore?
    private(set) var runningScore: Int?
    var completedPerformance: KaraokePerformance?
    /// Why the last tap on finish or record had nothing to do; shown for a
    /// moment instead of the button silently doing nothing.
    private(set) var transportHint: TransportHint?
    @ObservationIgnored private var transportHintTask: Task<Void, Never>?

    private(set) var isRecording = false
    private(set) var isMixingRecording = false
    private(set) var lastRecordingURL: URL?
    private(set) var recordingFailed = false

    @ObservationIgnored private let microphone: KaraokeMicrophone
    @ObservationIgnored private let analyzer: KaraokePitchAnalyzer
    @ObservationIgnored private var scorer = KaraokeScorer(lines: [])
    @ObservationIgnored private var referenceTrack = KaraokePitchTrack()
    @ObservationIgnored private var lyrics: [LyricLine] = []
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsTask: Task<Void, Never>?
    @ObservationIgnored private var isAnalyzing = false
    @ObservationIgnored private var songTitle = ""
    @ObservationIgnored private var artistName = ""
    @ObservationIgnored private var accompanimentWriter: KaraokeTakeWriter?
    @ObservationIgnored private var accompanimentTapNode: AVAudioNode?
    @ObservationIgnored private var companionTask: Task<Void, Never>?
    /// Set while switching between a song and its instrumental: the change to
    /// this id keeps the lyrics, timing and score of the performance.
    @ObservationIgnored private var carriedSongID: String?
    @ObservationIgnored private var pairedOriginal: Song?
    @ObservationIgnored private var stemSongID: String?
    @ObservationIgnored private var stemTrack: KaraokeStemTrack?
    @ObservationIgnored private var retiredStems: [KaraokeStemTrack] = []
    @ObservationIgnored private var stemLoadTask: Task<Void, Never>?
    /// Songs whose failed separation this visit already retried on its own.
    // crash-pattern: allow song-id-collection-property songs visited during the current KaraokeStage session (<= dozens)
    @ObservationIgnored private var autoRetriedSeparationSongIDs: Set<String> = []
    @ObservationIgnored private var lockPolicy = KaraokeStemLockPolicy()
    @ObservationIgnored private var lockPolicyEpoch = -1
    /// 开着 ReplayGain 时人声轨要按播放的音量缩放再减(`KaraokeRenderControl.stemScale`)。
    @ObservationIgnored private var stemGain = KaraokeStemGainEstimator()
    /// 「只听伴奏」把人声轨连同对齐结果交给了伴唱:收尾时别把它从消除单元上撤下。
    @ObservationIgnored private var stemHandedToSingAlong = false
    @ObservationIgnored private var isAligning = false
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var pausedRecordingTicks = 0
    @ObservationIgnored private var appliedWordOverlay: WordLyricsTimingOverlay?
    @ObservationIgnored private var vocalAssist = KaraokeVocalAssistPolicy()
    /// A jump back to the loop start is on its way; the playhead still
    /// reads past the end until it lands.
    @ObservationIgnored private var loopJumpIssuedAt: Date?
    /// Headphones: the returning original cannot reach the microphone.
    @ObservationIgnored private var assistRouteAllows = false
    @ObservationIgnored private var observedAlignmentRevision: UInt = 0

    init(player: AudioPlayerService, defaults: UserDefaults = .standard) {
        self.player = player
        engine = player.audioEngine
        self.defaults = defaults
        vocalLevel = defaults.object(forKey: Self.vocalLevelKey) as? Double ?? Self.defaultVocalLevel
        aiSeparationEnabled = Self.initialAISeparationEnabled(
            stored: defaults.object(forKey: Self.aiSeparationKey) as? Bool,
            modelState: KaraokeSeparationService.shared.modelState
        )
        vocalAssistEnabled = defaults.object(forKey: Self.vocalAssistKey) as? Bool ?? true
        isTuningExpanded = defaults.bool(forKey: Self.tuningExpandedKey)
        let microphone = KaraokeMicrophone()
        self.microphone = microphone
        analyzer = KaraokePitchAnalyzer(
            vocalRing: player.audioEngine.karaokeControl.vocalRing,
            microphoneRing: microphone.ring
        )
    }
}

extension KaraokeSession {
    enum MicrophoneState: Equatable {
        case off
        case starting
        case on
        case denied
        case unavailable
    }

    /// A step the singer has to take before finish or record can work.
    enum TransportHint: Equatable {
        case finishNeedsMicrophone
        case finishNeedsSinging
        case recordNeedsMicrophone
        case practicing
    }

    struct PitchPoint: Equatable {
        var time: TimeInterval
        var reference: Double?
        var sung: Double?
    }

    static let vocalLevelKey = "karaokeVocalLevel"
    static let aiSeparationKey = "karaokeAISeparationEnabled"
    static let vocalAssistKey = "karaokeVocalAssistEnabled"
    static let tuningExpandedKey = "karaokeTuningExpanded"
    static let defaultVocalLevel = 0.1
    /// Seconds of pitch history the stage draws.
    static let pitchHistoryDuration: TimeInterval = 5

    /// 实际听到的调: 播放速度旁的整体升降调(#332)加上舞台上的这一份。舞台上写的是它,
    /// 「原调」就是歌曲本来的调;两份在引擎里各存各的,写进节点的是和。
    var heardKeyShift: Int {
        PlaybackPitchPolicy.combinedSemitones(user: player.requestedPitchSemitones, karaoke: keyShift)
    }
    var stageLines: [LyricLine] { stageLyrics.lines }
    var windows: [KaraokeLineWindow] { stageLyrics.windows }
    var hasDuetParts: Bool { stageLyrics.hasDuetParts }
    var isPlayingInstrumental: Bool { isInstrumentalFile || embeddedAudio.isBacking }
    var bypassesVocalReduction: Bool { isPlayingInstrumental || embeddedAudio.isStemMix }
    var isSwitchingTrack: Bool { isSwitchingFile || embeddedAudio.isPreparing }
    /// Slowed down or looping: nothing is scored or recorded meanwhile.
    var isPracticing: Bool { loop != nil || practiceRate < 1 }
    /// Line-level lyrics are being swept word by word on the sung vocal.
    var usesInferredWordTiming: Bool { stageLyrics.usesInferredWordTiming }
    /// Ticks (50 ms) of continuous pause before a take is closed, so a
    /// resume that is still settling does not end it.
    private static let recordingPauseTicks = 40

    /// The switch only reads as on when it can take effect or is on its way:
    /// with the model gone (never fetched, or deleted) it starts off. A model
    /// already on the device from before the switch defaulted to off keeps it on.
    private static func initialAISeparationEnabled(
        stored: Bool?,
        modelState: KaraokeSeparationService.ModelState
    ) -> Bool {
        switch modelState {
        case .ready: stored ?? true
        case .downloading: stored ?? false
        case .notDownloaded, .failed, .unsupportedSystem: false
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !isActive else { return }
        isActive = true
        stemHandedToSingAlong = false
        loadEmbeddedTracks(for: player.currentSong)
        // 伴唱开着时先把它挂的人声轨撤下,舞台这一拍再装自己的(两边共用一个消除单元)。
        KaraokeSingAlong.shared.karaokeWillStart()
        engine.karaokeControl.stemFadeDuration = 0
        player.setKaraokeSessionActive(true)
        #if DEBUG
        startDebugPractice()
        #endif
        tick()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, self.isActive else { return }
                self.tick()
            }
        }
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        tickTask?.cancel()
        tickTask = nil
        lyricsTask?.cancel()
        lyricsTask = nil
        companionTask?.cancel()
        companionTask = nil
        transportHintTask?.cancel()
        transportHintTask = nil
        if isRecording { finishRecording() }
        stopMicrophone()
        if let song = player.currentSong, player.embeddedKaraokeFile?.songID == song.id {
            _ = player.switchEmbeddedKaraokeAudio(nil, for: song)
        }
        embeddedAudio.reset()
        removeStem()
        loop = nil
        player.karaokePracticeRate = nil
        player.applyPlaybackRate()
        let control = engine.karaokeControl
        control.isActive = false
        control.bridgesStem = false
        control.capturesVocal = false
        if !stemHandedToSingAlong { control.stemScale = 1 }
        engine.applyKaraokePitch(cents: 0)
        player.setKaraokeSessionActive(false)
        // 舞台关了,开着的伴唱接回来(「只听伴奏」交过来的人声轨在这一拍里接上)。
        KaraokeSingAlong.shared.karaokeDidStop()
    }

    /// 「只听伴奏」:打开伴唱(原唱音量用它自己记住的那一档),把已经装好、对齐好的人声轨原样
    /// 交给它,再像关舞台一样收掉麦克风、打分、录音、练习与升降调。人声轨一直挂在消除单元上、
    /// 锁定也不作废,所以交接时不会先漏一下原唱。舞台还没有人声轨(还在分离、没开 AI)时
    /// 伴唱自己去装。之后由调用方按各自的方式离开舞台。
    func handOffToSingAlong() {
        guard isActive else { return }
        let singAlong = KaraokeSingAlong.shared
        singAlong.setEnabled(true)
        if KaraokeSingAlongPolicy.handsStemOver(
            isSingAlongEnabled: singAlong.isEnabled,
            stageHasStem: isStemActive && stemTrack != nil,
            stemSongMatchesPlaying: stemSongID != nil && stemSongID == player.currentSong?.id,
            isPlayingInstrumental: isPlayingInstrumental
        ), let track = stemTrack, let songID = stemSongID {
            singAlong.receiveStem(.init(
                track: track,
                songID: songID,
                lockPolicy: lockPolicy,
                lockPolicyEpoch: lockPolicyEpoch,
                gain: stemGain
            ))
            stemHandedToSingAlong = true
            stemLoadTask?.cancel()
            stemLoadTask = nil
            stemTrack = nil
            stemSongID = nil
            isStemActive = false
            isStemLocked = false
            plog("🎤 Karaoke: handing the stem over to sing-along \(songID.prefix(8))")
        }
        stop()
    }

    /// Switches playback to the effects graph, which karaoke needs.
    func useEffectsOutput() {
        player.playbackSettings.outputMode = .effects
    }

    // MARK: - Ticking

    private func tick() {
        let song = player.currentSong
        availability = KaraokeAvailability.resolve(
            hasSong: song != nil,
            isAppleMusic: player.isAppleMusicMode,
            isCasting: player.isCastingMode,
            isHighFidelityOutput: player.outputMode(for: song) == .highFidelity
        )
        if song?.id != songID {
            songDidChange(to: song)
        }
        updateStem()
        updateWordTiming()
        applyRenderSettings()
        isEffectivelyMono = !isStemActive && engine.karaokeControl.isEffectivelyMono
        tickCount &+= 1
        if isStemActive, tickCount % 5 == 0 {
            alignStemIfIdle()
        }
        followLoop()

        // A take ends when the playback graph rebuilds or stays paused.
        if isRecording, accompanimentTapNode !== engine.karaokeRecordingTapNode {
            finishRecording()
        } else if isRecording, !player.isPlaying {
            pausedRecordingTicks += 1
            if pausedRecordingTicks >= Self.recordingPauseTicks { finishRecording() }
        } else {
            pausedRecordingTicks = 0
        }
        if microphoneState == .on {
            if player.isPlaying { _ = microphone.restartLocalCaptureIfNeeded() }
            canMonitor = AudioSessionManager.shared.outputRouteSupportsMicrophoneMonitoring
            if !canMonitor, isMonitoring { isMonitoring = false }
            assistRouteAllows = canMonitor || AudioSessionManager.shared.outputRouteIsBluetooth
            analyzeIfIdle()
        }
    }

    private func applyRenderSettings() {
        let control = engine.karaokeControl
        let processes = isActive && playbackPassesThroughKaraokeGraph
        let reduces = processes && !bypassesVocalReduction
        // With an AI stem loaded the graph subtracts it instead.
        control.isActive = reduces && !isStemActive
        control.bridgesStem = reduces && isStemActive
        control.capturesVocal = reduces && microphoneState == .on
        let time = player.interpolatedTime()
        let factor = KaraokeDuetGatePolicy.reductionFactor(windows: windows, part: part, at: time)
        if !vocalAssistApplies { vocalAssist.standDown() }
        let assist = vocalAssist.advance(to: time)
        control.reduction = Float((1 - vocalLevel) * assist) * factor
        control.stemScale = Float(stemGain.scale(appliesTo: player))
        let assisting = vocalAssist.level > 0.5
        if assisting != isVocalAssisting { isVocalAssisting = assisting }
        if vocalAssist.isSuppressed != isVocalAssistSuppressed { isVocalAssistSuppressed = vocalAssist.isSuppressed }
        engine.applyKaraokePitch(
            cents: processes ? KaraokeKeyShiftPolicy.cents(forSemitones: keyShift) : 0
        )
    }

    private var vocalAssistApplies: Bool {
        vocalAssistEnabled && microphoneState == .on && assistRouteAllows
            && !bypassesVocalReduction && player.isPlaying
    }

    private func songDidChange(to song: Song?) {
        loadEmbeddedTracks(for: song)
        if let song, song.id == carriedSongID {
            // Same performance, other recording of it: keep lyrics and score.
            carriedSongID = nil
            songID = song.id
            isInstrumentalFile = song.id != pairedOriginal?.id
            referenceTrack.removeAll()
            return
        }
        carriedSongID = nil
        pairedOriginal = nil
        vocalAssist.reset()
        loop = nil
        instrumentalCompanion = nil
        appliedWordOverlay = nil
        isInstrumentalFile = false
        lyricsBorrowedFromTitle = nil
        companionTask?.cancel()
        concludePerformance()
        if isRecording { finishRecording() }
        songID = song?.id
        songTitle = song?.title ?? ""
        artistName = song?.artistName ?? ""
        lyrics = []
        stageLyrics = KaraokeLyricsSnapshot()
        part = .all
        pitchHistory = []
        referenceTrack.removeAll()
        rebuildScorer()
        guard let song else {
            loadLyrics(for: nil)
            return
        }
        let target = Self.companionCandidate(song)
        let playsBackingTrack = KaraokeCompanionPolicy.isInstrumental(target)
        isInstrumentalFile = playsBackingTrack
        if playsBackingTrack {
            // Its own file rarely has lyrics; wait for the original's.
            isLoadingLyrics = true
        } else {
            loadLyrics(for: song)
        }
        findCompanion(for: song, target: target, playsBackingTrack: playsBackingTrack)
    }

    nonisolated static func companionCandidate(_ song: Song) -> KaraokeCompanionCandidate {
        KaraokeCompanionCandidate(
            id: song.id,
            title: song.title,
            artistName: song.artistName,
            albumTitle: song.albumTitle,
            duration: song.duration,
            filePath: song.filePath,
            sourceID: song.sourceID
        )
    }

    /// Looks the library over off the main actor: the backing track of a sung
    /// song, or the sung original of a backing track.
    private func findCompanion(for song: Song, target: KaraokeCompanionCandidate, playsBackingTrack: Bool) {
        guard let library = player.library else {
            if playsBackingTrack { loadLyrics(for: song) }
            return
        }
        let expectedID = song.id
        companionTask = Task { @MainActor [weak self] in
            let reader: LibraryCatalogReader?
            if let active = PlaybackCatalogAccess.reader(for: library) {
                reader = active
            } else {
                reader = await library.catalogReaderCaughtUp()
            }
            guard let reader else {
                guard !Task.isCancelled, let self, self.songID == expectedID else { return }
                self.applyCompanion(nil, for: song, playsBackingTrack: playsBackingTrack)
                return
            }
            let match = try? await reader.read { catalog in
                try KaraokeSession.catalogCompanion(for: target, playsBackingTrack: playsBackingTrack, in: catalog)
            }
            guard !Task.isCancelled, let self, self.songID == expectedID else { return }
            self.applyCompanion(match, for: song, playsBackingTrack: playsBackingTrack)
        }
    }

    private func applyCompanion(_ match: Song?, for song: Song, playsBackingTrack: Bool) {
        if playsBackingTrack {
            if let original = match {
                pairedOriginal = original
                lyricsBorrowedFromTitle = original.title
                loadLyrics(for: original, expectedSongID: song.id)
            } else {
                loadLyrics(for: song)
            }
        } else {
            instrumentalCompanion = match
        }
    }

    /// 在目录上找伴奏或原唱:库内顺序流式地看可见歌曲,只留去掉版本标记后标题相同的
    /// (`KaraokeCompanionPolicy` 本来就只在这些里挑,先后不变),再交给同一套挑法。结果有界。
    nonisolated static func catalogCompanion(
        for target: KaraokeCompanionCandidate,
        playsBackingTrack: Bool,
        in catalog: LibraryCatalog
    ) throws -> Song? {
        let base = KaraokeCompanionPolicy.baseTitle(target.title)
        guard !base.isEmpty else { return nil }
        var songsByID: [String: Song] = [:]
        var candidates: [KaraokeCompanionCandidate] = []
        try catalog.forEachSong(.visible) { _, song in
            // 与 `bestMatch` 的头一道筛子同一个折叠规则;过了再比完整的去标记标题。
            guard song.id != target.id,
                  companionFolded(song.title).hasPrefix(base),
                  KaraokeCompanionPolicy.baseTitle(song.title) == base else { return true }
            candidates.append(companionCandidate(song))
            if songsByID[song.id] == nil { songsByID[song.id] = song }
            return true
        }
        let match = playsBackingTrack
            ? KaraokeCompanionPolicy.original(for: target, in: candidates)
            : KaraokeCompanionPolicy.instrumental(for: target, in: candidates)
        return match.flatMap { songsByID[$0.id] }
    }

    /// `KaraokeCompanionPolicy.folded` 的同一规则(Kit 里不公开):只留小写字母与数字。
    nonisolated private static func companionFolded(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                let value = scalar.value
                if (0x30...0x39).contains(value) || (0x61...0x7A).contains(value) {
                    result.append(scalar)
                } else if (0x41...0x5A).contains(value), let lowered = Unicode.Scalar(value + 0x20) {
                    result.append(lowered)
                }
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                result.append(contentsOf: String(scalar).lowercased().unicodeScalars)
            }
        }
        return String(result)
    }

    // MARK: - AI separation

    /// Loads, prepares or drops the AI stem to match what is playing.
    private func updateStem() {
        if aiSeparationEnabled, separation.modelState == .notDownloaded { aiSeparationEnabled = false }
        let song = player.currentSong
        let wanted = aiSeparationEnabled
            && embeddedAudio.selected == nil
            && separation.modelState == .ready
            && playbackPassesThroughKaraokeGraph
            && !bypassesVocalReduction
            ? song : nil
        guard let wanted else {
            if stemSongID != nil { removeStem() }
            return
        }
        let graphRate = engine.outputFormat?.sampleRate ?? 0
        if stemSongID == wanted.id, stemTrack.map({ abs($0.sampleRate - graphRate) < 0.5 }) ?? true {
            return
        }
        if stemSongID != wanted.id || stemTrack != nil {
            removeStem()
        }
        switch separation.state(for: wanted) {
        case .ready:
            guard graphRate > 0, stemLoadTask == nil else { return }
            stemSongID = wanted.id
            stemLoadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let track = await self.separation.loadStem(for: wanted, graphSampleRate: graphRate)
                self.stemLoadTask = nil
                guard self.stemSongID == wanted.id, let track else {
                    if self.stemSongID == wanted.id { self.stemSongID = nil }
                    return
                }
                self.stemTrack = track
                self.engine.karaokeControl.installStem(track)
                self.isStemActive = true
                plog("🎤 Karaoke: AI stem loaded frames=\(track.frames) rate=\(Int(track.sampleRate))")
                self.lockPolicy.reset()
            }
        case .idle:
            if let sourceManager = player.sourceManager {
                separation.prepare(wanted, sourceManager: sourceManager)
            }
        case .failed:
            // Once per visit it tries again by itself: the usual causes are
            // one-offs (the app was in the background, the file could not be
            // fetched just then). After that the retry button is the way.
            guard !autoRetriedSeparationSongIDs.contains(wanted.id),
                  let sourceManager = player.sourceManager else { return }
            autoRetriedSeparationSongIDs.insert(wanted.id)
            plog("🎤 Karaoke: retrying failed separation once \(wanted.id.prefix(8))")
            separation.prepare(wanted, sourceManager: sourceManager)
        case .preparing, .separating, .unsupported:
            break
        }
    }

    /// Why the playing song's separation failed, if it did.
    var currentSeparationFailureReason: String? {
        player.currentSong.flatMap { separation.songFailureReasons[$0.id] }
    }

    /// The separation state of what is playing, for the stage.
    var currentSeparationState: KaraokeSeparationService.SongState? {
        player.currentSong.map { separation.state(for: $0) }
    }

    func retrySeparation() {
        guard let song = player.currentSong, let sourceManager = player.sourceManager else { return }
        separation.prepare(song, sourceManager: sourceManager)
    }

    private func removeStem() {
        stemLoadTask?.cancel()
        stemLoadTask = nil
        stemSongID = nil
        // Withdraw it from the render thread first, then keep the samples
        // alive a moment: a render cycle may already hold their address.
        // 交给伴唱的那一份已经不归舞台:留在消除单元上,由伴唱接着减。
        if !stemHandedToSingAlong {
            engine.karaokeControl.installStem(nil)
        }
        if let track = stemTrack {
            retiredStems.append(track)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.retiredStems.removeAll { $0 === track }
            }
        }
        stemTrack = nil
        isStemActive = false
        isStemLocked = false
        lockPolicy.reset()
        stemGain.reset()
        if !stemHandedToSingAlong {
            engine.karaokeControl.stemScale = 1
        }
    }

    /// Correlates the newest playback with the stem off the main actor and
    /// publishes the offset once two matches agree.
    private func alignStemIfIdle() {
        guard !isAligning, playbackPassesThroughKaraokeGraph, let track = stemTrack, player.isPlaying else { return }
        let control = engine.karaokeControl
        let epoch = control.currentEpoch
        if epoch != lockPolicyEpoch {
            lockPolicy.reset()
            lockPolicyEpoch = epoch
        }
        isStemLocked = control.isStemLocked
        let window = 8_192
        guard let live = control.inputRing.latestWindow(window) else { return }
        let rate = track.sampleRate
        let search = KaraokeStemAligner.searchWindow(
            playbackTime: player.interpolatedTime(),
            outputPresentationLatency: engine.outputPresentationLatency,
            sampleRate: rate,
            windowLength: window,
            isLocked: control.isStemLocked
        )
        isAligning = true
        Task { @MainActor [weak self] in
            let result = await KaraokeStemAlignmentResult.compute(
                track: track,
                live: live.samples,
                windowLength: window,
                predictedIndex: search.predictedIndex,
                radius: search.radius
            )
            guard let self else { return }
            self.isAligning = false
            guard self.stemTrack === track,
                  control.currentEpoch == epoch,
                  let result,
                  result.match.confidence >= KaraokeStemAligner.lockConfidence else { return }
            let match = result.match
            let delta = match.stemIndex - (live.endIndex - window)
            if let adopted = self.lockPolicy.record(delta: delta) {
                control.publishLock(delta: adopted, epoch: epoch)
                plog("🎤 Karaoke: stem locked delta=\(adopted) confidence=\(String(format: "%.2f", match.confidence))")
            }
            if let gain = result.gain, delta == self.lockPolicy.lockedDelta {
                self.stemGain.record(gain)
            }
            self.isStemLocked = control.isStemLocked
        }
    }

    // MARK: - Backing track

    var alternateCompanion: Song? { isInstrumentalFile ? pairedOriginal : instrumentalCompanion }

    func toggleCompanionFile() {
        if isInstrumentalFile { switchToOriginal() } else { switchToInstrumental() }
    }

    /// Plays the library's backing track from the same position; lyrics and
    /// the running score carry over.
    func switchToInstrumental() {
        guard let companion = instrumentalCompanion, let original = player.currentSong else { return }
        pairedOriginal = original
        switchTrack(to: companion)
    }

    /// Goes back to the sung original from its backing track.
    func switchToOriginal() {
        guard let original = pairedOriginal, player.currentSong?.id != original.id else { return }
        switchTrack(to: original)
    }

    /// Whether the switch button applies, and which way it points.
    var canToggleBackingTrack: Bool {
        !isSwitchingTrack && (embeddedAudio.backingOrdinals != nil || instrumentalCompanion != nil
            || (isInstrumentalFile && pairedOriginal != nil))
    }

    func toggleBackingTrack() {
        if embeddedAudio.isBacking, embeddedAudio.backingOrdinals != nil {
            selectEmbeddedAudio(embeddedAudio.originalOrdinals)
        } else if !isInstrumentalFile, let ordinals = embeddedAudio.backingOrdinals {
            selectEmbeddedAudio(ordinals)
        } else if isInstrumentalFile {
            switchToOriginal()
        } else {
            switchToInstrumental()
        }
    }

    private func loadEmbeddedTracks(for song: Song?) {
        guard !player.isAppleMusicMode, !player.isCastingMode, !player.isLiveRadio else {
            embeddedAudio.reset()
            return
        }
        embeddedAudio.load(for: song) { [weak self] song in
            await self?.player.sourceManager?.embeddedTrackInventory(for: song)
        }
    }

    func selectEmbeddedAudio(_ ordinals: [Int]?) {
        guard isActive, !player.isCastingMode, !player.isAppleMusicMode, let song = player.currentSong,
              let manager = player.sourceManager else { return }
        embeddedAudio.select(ordinals, for: song) {
            try await KaraokeSeparationService.sourceAudioFile(for: song, sourceManager: manager)
        } apply: { [weak self] file in
            guard let self, isActive, player.currentSong?.id == song.id else { return false }
            if isRecording { finishRecording() }
            guard player.switchEmbeddedKaraokeAudio(file, for: song) else { return false }
            removeStem()
            referenceTrack.removeAll()
            return true
        }
    }

    private func switchTrack(to song: Song) {
        // The graph can be rebuilt for the new file, which drops the tap.
        if isRecording { finishRecording() }
        let position = player.interpolatedTime()
        let wasPlaying = player.isPlaying
        let companionForReturn = instrumentalCompanion ?? player.currentSong
        carriedSongID = song.id
        isSwitchingFile = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.player.play(song: song)
            if self.player.currentSong?.id == song.id {
                self.player.seek(to: position, startPlaying: wasPlaying)
                // Keep the way back available after the switch.
                if song.id == self.pairedOriginal?.id {
                    self.instrumentalCompanion = companionForReturn
                }
            } else {
                self.carriedSongID = nil
            }
            self.isSwitchingFile = false
        }
    }

    private func loadLyrics(for song: Song?, expectedSongID: String? = nil) {
        lyricsTask?.cancel()
        guard let song, !player.isAppleMusicMode, let sourceManager = player.sourceManager else {
            isLoadingLyrics = false
            return
        }
        isLoadingLyrics = true
        let expectedID = expectedSongID ?? song.id
        lyricsTask = Task { @MainActor [weak self] in
            let loaded = await LyricsLoader.load(for: song, sourceManager: sourceManager)
            guard !Task.isCancelled, let self, self.songID == expectedID else { return }
            self.isLoadingLyrics = false
            // 整轨 CUE 分轨读到整个文件那份歌词时换到这一轨的时间轴;分离出的人声也只有这一轨(#426)。
            self.applyLyrics(CueTrackLyricsTimelinePolicy.presenting(loaded, for: song))
        }
    }

    private func applyLyrics(_ loaded: [LyricLine]) {
        lyrics = loaded
        appliedWordOverlay = nil
        buildStageLines(overlay: nil)
        rebuildScorer()
        updateWordTiming()
    }

    /// Word-timed rows stay as authored; line-level rows share the unified
    /// `WordLyricsAlignmentService` timing (CTC forced alignment -> upgraded DSP -> prosody).
    private func buildStageLines(overlay: WordLyricsTimingOverlay?) {
        stageLyrics = KaraokeLyricsSnapshot(lines: lyrics, overlay: overlay)
    }

    /// Keeps line-level karaoke stage rows synced with the unified alignment service
    /// (upgrades automatically as soon as local audio DSP, CTC model or HTDemucs stem finishes).
    private func updateWordTiming() {
        guard let song = player.currentSong,
              song.id == songID,
              KaraokeLyricsSnapshot.requiresWordTimingInference(lyrics) else { return }
        // A backing track borrows the original's lyrics and its audio/stem.
        let source = isInstrumentalFile ? pairedOriginal : song
        guard let source else { return }

        let service = WordLyricsAlignmentService.shared
        let currentOverlay = service.overlay(for: source, lines: lyrics)
        if currentOverlay != appliedWordOverlay {
            appliedWordOverlay = currentOverlay
            buildStageLines(overlay: currentOverlay)
        }
        observedAlignmentRevision = service.alignmentRevision

        let capturedSourceManager = player.sourceManager
        service.alignIfNeeded(
            song: source,
            lines: lyrics,
            playbackTime: player.interpolatedTime()
        ) {
            await WordLyricsAlignmentService.localAudioFile(for: source, sourceManager: capturedSourceManager)
        }
    }

    private func rebuildScorer() {
        scorer = KaraokeScorer(lines: lyrics, part: hasDuetParts ? part : .all)
        liveLineScore = nil
        runningScore = nil
    }

    // MARK: - Scoring

    private func analyzeIfIdle() {
        guard !isAnalyzing else { return }
        isAnalyzing = true
        let analyzer = self.analyzer
        let vocalRate = engine.outputFormat?.sampleRate ?? 0
        let microphoneRate = microphone.sampleRate
        let time = player.interpolatedTime()
        // Wall-clock latency covers less of the song while slowed down.
        let lag = (microphone.inputLatency + engine.outputPresentationLatency) * practiceRate
        let expectedSongID = songID
        Task { @MainActor [weak self] in
            let reading = await analyzer.analyze(
                vocalSampleRate: vocalRate,
                microphoneSampleRate: microphoneRate
            )
            guard let self else { return }
            self.isAnalyzing = false
            guard self.isActive, self.songID == expectedSongID, self.player.isPlaying else { return }
            self.record(reading, at: time, microphoneLag: lag)
        }
    }

    private func record(_ reading: KaraokePitchAnalyzer.Reading, at time: TimeInterval, microphoneLag: TimeInterval) {
        // The reference comes from before the key change; the singer follows
        // the shifted key — the global one next to the speed included.
        let shift = Double(playbackPassesThroughKaraokeGraph ? heardKeyShift : 0)
        referenceTrack.append(time: time, midiNote: reading.reference.map { $0 + shift })
        // The voice heard now answers audio rendered `lag` earlier.
        let sungTime = time - microphoneLag
        let reference = referenceTrack.note(at: sungTime)
        if !isPracticing {
            scorer.record(time: sungTime, reference: reference, sung: reading.sung)
        }
        if vocalAssistApplies {
            vocalAssist.observe(
                time: sungTime,
                inOwnLine: KaraokeVocalAssistPolicy.isOwnLine(windows: windows, part: part, at: sungTime),
                sung: reading.sung,
                reference: reference
            )
        }

        pitchHistory.append(PitchPoint(time: sungTime, reference: reference, sung: reading.sung))
        let cutoff = sungTime - Self.pitchHistoryDuration
        if let firstKept = pitchHistory.firstIndex(where: { $0.time >= cutoff }), firstKept > 0 {
            pitchHistory.removeFirst(firstKept)
        } else if pitchHistory.last.map({ $0.time < cutoff }) == true {
            pitchHistory.removeAll()
        }
        liveLineScore = scorer.lineScore(at: sungTime)
        let summary = scorer.summary()
        runningScore = summary.isEmpty ? nil : summary.totalScore
    }

    /// Publishes the finished song's score for the result card. When the
    /// song changes, only if the microphone is still on (or a take was
    /// recorded); the finish button shows whatever was sung.
    private func concludePerformance(requiresMicrophone: Bool = true) {
        guard !requiresMicrophone || microphoneState == .on || lastRecordingURL != nil else { return }
        let summary = scorer.summary()
        guard !summary.isEmpty else { return }
        let bestText = summary.bestLine.flatMap { best in
            lyrics.indices.contains(best.lineIndex) ? lyrics[best.lineIndex].text : nil
        }
        completedPerformance = KaraokePerformance(
            songTitle: songTitle,
            artistName: artistName,
            summary: summary,
            bestLineText: bestText,
            recordingURL: nil
        )
    }

    /// Nothing scored yet, and what it takes to get a score.
    var finishBlocker: TransportHint? {
        guard runningScore == nil else { return nil }
        if microphoneState != .on { return .finishNeedsMicrophone }
        return isPracticing ? .practicing : .finishNeedsSinging
    }

    /// Shows the result card for what has been sung so far, or says what is
    /// missing. The score outlives turning the microphone off.
    func finishPerformance() {
        if let blocker = finishBlocker {
            showTransportHint(blocker)
            return
        }
        if isRecording { finishRecording() }
        concludePerformance(requiresMicrophone: false)
        rebuildScorer()
    }

    private func showTransportHint(_ hint: TransportHint) {
        transportHint = hint
        transportHintTask?.cancel()
        transportHintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.transportHint = nil
        }
    }

    // MARK: - Microphone

    func toggleMicrophone() {
        switch microphoneState {
        case .on, .starting:
            stopMicrophone()
        case .off, .denied, .unavailable:
            startMicrophone()
        }
    }

    private func startMicrophone() {
        microphoneState = .starting
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.microphone.start()
                guard self.isActive else { self.microphone.stop(); return }
                self.microphone.onRecordingInterrupted = { [weak self] in self?.finishRecording() }
                self.microphoneState = .on
                self.transportHint = nil
                self.canMonitor = AudioSessionManager.shared.outputRouteSupportsMicrophoneMonitoring
                self.isMonitoring = self.isMonitoring && self.canMonitor
                self.rebuildScorer()
                self.applyRenderSettings()
            } catch KaraokeMicrophone.StartError.permissionDenied {
                self.microphoneState = .denied
            } catch {
                plog("⚠️ Karaoke: microphone failed to start: \(error.localizedDescription)")
                self.microphoneState = .unavailable
            }
        }
    }

    private func stopMicrophone() {
        if isRecording { finishRecording() }
        microphone.stop()
        microphoneState = .off
        isMonitoring = false
        pitchHistory = []
        liveLineScore = nil
        applyRenderSettings()
    }

    // MARK: - Recording

    var canRecord: Bool {
        microphoneState == .on && playbackPassesThroughKaraokeGraph && engine.karaokeRecordingTapNode != nil
            && !isPracticing
    }

    // MARK: - Practice

    /// Loops the line being sung (or the next one), or stops looping.
    func toggleLoop() {
        if loop != nil {
            loop = nil
            return
        }
        guard let created = KaraokePracticePolicy.loop(windows: windows, at: player.interpolatedTime()) else { return }
        if isRecording { finishRecording() }
        loop = created
        loopJumpIssuedAt = nil
    }

    /// Adds the following line to the loop.
    func extendLoop() {
        guard let loop, let extended = KaraokePracticePolicy.extended(loop, windows: windows) else { return }
        self.loop = extended
    }

    var canExtendLoop: Bool {
        guard let loop else { return false }
        return loop.lastWindow + 1 < windows.count
    }

    #if DEBUG
    /// `PRIMUSE_DEBUG_KARAOKE_PRACTICE=<rate>`: a few seconds in, slows down
    /// to `rate` and loops the line being sung.
    private func startDebugPractice() {
        guard let value = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_KARAOKE_PRACTICE"],
              let rate = Double(value) else { return }
        Task { @MainActor [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isActive else { return }
                guard self.player.isPlaying, self.player.interpolatedTime() > 3, !self.windows.isEmpty else { continue }
                self.practiceRate = rate
                self.toggleLoop()
                plog("🧪 Karaoke: practice rate=\(rate) loop=\(String(describing: self.loop))")
                return
            }
        }
    }
    #endif

    private func applyPracticeRate() {
        player.karaokePracticeRate = practiceRate < 1 ? Float(practiceRate) : nil
        player.applyPlaybackRate()
    }

    private func followLoop() {
        guard let loop, player.isPlaying else { return }
        let time = player.interpolatedTime()
        if let issued = loopJumpIssuedAt {
            guard time >= loop.end, Date().timeIntervalSince(issued) < 2 else {
                loopJumpIssuedAt = nil
                return
            }
            return
        }
        switch KaraokePracticePolicy.action(for: loop, at: time) {
        case .none:
            break
        case .jumpBack:
            loopJumpIssuedAt = Date()
            plog("🎤 Karaoke: loop back to \(String(format: "%.1f", loop.start))s from \(String(format: "%.1f", time))s")
            player.seek(to: loop.start, startPlaying: true)
        case .leave:
            self.loop = nil
        }
    }

    /// Why recording cannot start, when it is a step the singer can take.
    var recordBlocker: TransportHint? {
        guard !isRecording, !canRecord else { return nil }
        if microphoneState != .on { return .recordNeedsMicrophone }
        return isPracticing ? .practicing : nil
    }

    func toggleRecording() {
        if isRecording { finishRecording() }
        else if let blocker = recordBlocker { showTransportHint(blocker) }
        else { startRecording() }
    }

    private func startRecording() {
        guard canRecord, let node = engine.karaokeRecordingTapNode else { return }
        let directory = FileManager.default.temporaryDirectory
        let token = UUID().uuidString
        let accompanimentURL = directory.appendingPathComponent("karaoke-\(token)-accompaniment.caf")
        let voiceURL = directory.appendingPathComponent("karaoke-\(token)-voice.caf")
        do {
            let format = node.outputFormat(forBus: 0)
            let writer = try KaraokeTakeWriter(url: accompanimentURL, format: format)
            try microphone.startTake(url: voiceURL)
            try KaraokeTap.installWriter(on: node, format: format, writer: writer)
            accompanimentWriter = writer
            accompanimentTapNode = node
            isRecording = true
            pausedRecordingTicks = 0
            recordingFailed = false
            lastRecordingURL = nil
            if !player.isPlaying { player.togglePlayPause() }
        } catch {
            plog("⚠️ Karaoke: recording failed to start: \(error.localizedDescription)")
            _ = microphone.finishTake()
            Self.removeTemporaryRecordingFiles(accompanimentURL: accompanimentURL, voiceURL: voiceURL)
            recordingFailed = true
        }
    }

    private func finishRecording() {
        guard isRecording else { return }
        isRecording = false
        if let node = accompanimentTapNode { _ = PrimuseRemoveNodeTap(node, 0) }
        accompanimentTapNode = nil
        let accompanimentFirst = accompanimentWriter?.finish()
        let accompanimentURL = accompanimentWriter?.url
        accompanimentWriter = nil
        let voice = microphone.finishTake()
        guard let accompanimentURL, let accompanimentFirst, let voice else {
            Self.removeTemporaryRecordingFiles(accompanimentURL: accompanimentURL, voiceURL: voice?.url)
            plog("⚠️ Karaoke: recording missing take accompaniment=\(accompanimentFirst != nil) voice=\(voice != nil)")
            recordingFailed = true
            return
        }

        let title = songTitle.isEmpty ? "Karaoke" : songTitle
        let destination = KaraokeMixdown.recordingsDirectory
            .appendingPathComponent(Self.recordingFileName(title: title, date: Date()))
        let outputLatency = engine.outputPresentationLatency
        let inputLatency = microphone.inputLatency
        isMixingRecording = true
        Task { @MainActor [weak self] in
            let result = await Self.mixAndCleanUpRecording(
                accompanimentURL: accompanimentURL,
                voiceURL: voice.url
            ) {
                try await KaraokeMixdown.mix(
                    accompaniment: .init(url: accompanimentURL, firstHostSeconds: accompanimentFirst),
                    voice: .init(url: voice.url, firstHostSeconds: voice.firstHostSeconds),
                    outputLatency: outputLatency,
                    inputLatency: inputLatency,
                    voiceGain: 1,
                    destination: destination
                )
            }
            guard let self else { return }
            self.isMixingRecording = false
            self.lastRecordingURL = result
            self.recordingFailed = result == nil
            if var performance = self.completedPerformance, performance.recordingURL == nil {
                performance.recordingURL = result
                self.completedPerformance = performance
            }
        }
    }

    static func recordingFileName(title: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let safeTitle = title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return "\(safeTitle.prefix(80)) \(formatter.string(from: date)).m4a"
    }

    func deleteRecording(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        if lastRecordingURL == url { lastRecordingURL = nil }
        if completedPerformance?.recordingURL == url {
            completedPerformance?.recordingURL = nil
        }
    }
}

// MARK: - 对齐(卡拉OK舞台与伴唱共用)

/// 一次对齐的结果:人声轨在哪儿,以及播放信号里含了多少倍的它(`KaraokeStemAligner.gain`)。
struct KaraokeStemAlignmentResult: Sendable {
    let match: KaraokeStemAligner.Match
    let gain: Double?

    /// 在主线程外算:互相关要做几次长 FFT。
    static func compute(
        track: KaraokeStemTrack,
        live: [Float],
        windowLength: Int,
        predictedIndex: Int,
        radius: Int
    ) async -> KaraokeStemAlignmentResult? {
        await Task.detached(priority: .utility) { () -> KaraokeStemAlignmentResult? in
            guard let range = KaraokeStemAligner.searchRange(
                stemLength: track.frames,
                windowLength: windowLength,
                predictedIndex: predictedIndex - track.firstFrame,
                radius: radius
            ) else { return nil }
            let excerpt = track.monoExcerpt(range)
            guard var match = KaraokeStemAligner.match(
                live: live,
                excerpt: excerpt,
                excerptStart: range.lowerBound
            ) else { return nil }
            let gain = KaraokeStemAligner.gain(
                live: live,
                excerpt: excerpt,
                excerptStart: range.lowerBound,
                stemIndex: match.stemIndex
            )
            match.stemIndex += track.firstFrame
            return KaraokeStemAlignmentResult(match: match, gain: gain)
        }.value
    }
}

extension KaraokeStemGainEstimator {
    /// 舞台与伴唱共用,取法见 `scale(replayGainEnabled:exactGain:)`。
    @MainActor
    func scale(appliesTo player: AudioPlayerService) -> Double {
        scale(replayGainEnabled: player.playbackSettings.replayGainEnabled, exactGain: player.karaokeStemProgramGain)
    }
}
