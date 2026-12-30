import Foundation
import PrimuseKit

struct PlaybackSettings: Codable, Sendable, Equatable {
    static let defaultsKey = "primuse_playback_settings_v1"
    static let lockScreenLyricsRolloutKey = "primuse_lock_screen_lyrics_default_enabled_v1"
    static let crossfadeDurationRolloutKey = "primuse_crossfade_default_duration_v2"

    /// Three seconds mostly overlapped the recorded fade-out at the end of a
    /// file, so an enabled crossfade was hard to hear at all. Five seconds is
    /// long enough to be audible without stepping on the next song's intro.
    static let defaultCrossfadeDuration: Double = 5.0
    static let legacyDefaultCrossfadeDuration: Double = 3.0

    /// New installs start on the full processing graph. High-fidelity direct
    /// bypasses EQ, playback speed, crossfade, spatial audio and ReplayGain —
    /// out of the box that reads as "those features are broken" rather than as
    /// a deliberate choice, so it is opt-in (with an explanation) instead of
    /// the default. Existing persisted settings keep whatever they have.
    var outputMode: AudioOutputMode = .effects
    var dsdPlaybackMode: DSDPlaybackMode = .automatic
    var gaplessEnabled: Bool = false
    var crossfadeEnabled: Bool = false
    /// New installs use energy-aware boundaries. Persisted payloads from
    /// earlier builds decode as `.fixed` below to preserve their exact sound.
    var crossfadeMode: CrossfadeMode = .smart
    var crossfadeDuration: Double = PlaybackSettings.defaultCrossfadeDuration
    /// Smart mode joins an album's consecutive tracks gapless instead of blending them.
    var keepAlbumsAsMastered: Bool = true
    var replayGainEnabled: Bool = false
    var replayGainMode: ReplayGainMode = .automatic
    var replayGainPreampDB: Double = 0
    var spatialAudioEnabled: Bool = false
    var spatialHeadTrackingEnabled: Bool = false
    var audioCacheEnabled: Bool = true
    var audioCacheLimitBytes: Int64 = AudioCacheManager.defaultMaxCacheSize
    /// 支持转码的服务端(Subsonic / Navidrome 等)上按网络类型选用的传输音质。
    /// 默认两项都是 `.original` —— 那时整条取流链路与未引入本功能时一致。
    var wifiStreamQuality: StreamQualityPreference = .original
    var cellularStreamQuality: StreamQualityPreference = .original
    var streamTranscodeFormat: StreamTranscodeFormat = .mp3
    /// 离线下载在本机转成的码率。默认 `.original` 保存原文件。
    var offlineDownloadQuality: StreamQualityPreference = .original
    var offlineDownloadFormat: StreamTranscodeFormat = .aac
    var skipLeadingSilenceEnabled: Bool = true
    var skipTrailingSilenceEnabled: Bool = false
    var prewarmQueueCount: Int = 3
    /// 播放速度倍率, 0.5x ~ 2.0x。1.0 = 正常。走 AVAudioUnitTimePitch
    /// 节点，自动保持音调不变。
    var playbackRate: Float = 1.0
    /// 升降调(半音, #332), 取值见 `PlaybackPitchPolicy.range`。只作用在音乐上, 有声内容与电台保持原声。
    var pitchSemitones: Int = 0
    /// 速度与音高控制模式(#494): 独立控制或 Varispeed 联动。
    var speedPitchMode: PlaybackSpeedPitchMode = .independent
    /// Varispeed 联动倍率 (0.5x ~ 2.0x), 与音高严格按 `2^(semitones/12)` 对应。
    var varispeedRate: Float = VarispeedPolicy.defaultRate
    /// Varispeed 联动时 `playbackRate` 跟着联动倍率走, 独立控制的速度存在这里, 切回独立模式时恢复。
    var independentPlaybackRate: Float = 1.0
    /// 音乐触感引擎(iOS, #469): 开关、强度(0...1)与触感风格预设。
    var musicHapticsEnabled: Bool = false
    var musicHapticsIntensity: Double = MusicHapticsConfiguration.defaultIntensity
    var musicHapticsStyle: MusicHapticsStyle = .balanced
    var musicHapticsCustomProfile: MusicHapticsCustomProfile? = nil
    /// 有声内容单独一档速度: 听书常用 1.25×–1.5×, 不能带到下一首歌上。
    var spokenWordPlaybackRate: Float = 1.0
    /// 有声内容的后退 / 前进秒数, 取值见 `SpokenWordSkipPolicy.allowedIntervals`。
    var spokenWordSkipBackwardSeconds: Int = 15
    var spokenWordSkipForwardSeconds: Int = 30
    var spokenWordLockScreenUsesChapters: Bool = true
    /// 智能回退(#363): 有声内容停得越久, 继续时往回退得越多, 最多退 `spokenWordSmartRewindLimitSeconds` 秒。
    /// 关掉时续播照旧固定回退 5 秒。
    var spokenWordSmartRewindEnabled: Bool = SpokenWordSmartRewindPolicy.enabledByDefault
    var spokenWordSmartRewindLimitSeconds: Int = SpokenWordSmartRewindPolicy.defaultLimit
    /// 智能速度(REQ-174): 有声内容里过长的停顿缩短, 语速和音调不变。默认关。
    var spokenWordSmartSpeedEnabled: Bool = false
    var spokenWordSmartSpeedLevel: SmartSpeedLevel = .standard
    /// 语音增强(REQ-174): 有声内容时均衡与压缩换成说话用的设定, 小声的节目拉起来、各期响度差不多。默认关。
    var spokenWordVoiceBoostEnabled: Bool = false
    /// 有声内容音量增益(dB, `SpokenWordGainPolicy.levels`): 播客与有声书再放大几 dB, 经压缩器防削波。默认 0(关)。
    var spokenWordGainDB: Int = SpokenWordGainPolicy.defaultGainDB
    /// 串烧每首截取的秒数（`medleyAutomaticLength` 关着时才用）。
    var medleySegmentSeconds: Int = MedleySegmentPolicy.defaultSegmentLength
    /// 串烧每首按它的高潮段本身的长短播，而不是固定秒数。
    var medleyAutomaticLength: Bool = true
    /// 歌曲设过并开着「播放时间段」时，串烧直接播这一段，不再自动找高潮。
    var medleyPrefersPlaybackRange: Bool = false
    /// 音乐队列自然播完后按最后几首续上相似歌曲(#166)。默认开:Siri、CarPlay、
    /// 搜索点播的单曲队列最需要它;关掉就是播完即停。
    var autoContinueSimilarEnabled: Bool = true
    /// 「上一首」先回到这首开头(放过 3 秒时, 按钮、耳机线控、锁屏的老习惯)。关掉后一律直接切到上一首(#348)。
    var previousRestartsCurrentSong: Bool = true
    /// 「播放列表保持」: 队列按原来的顺序(随机时按这一轮随机后的顺序)一整列显示, 正在播放的那首原地高亮,
    /// 歌不随播放挪位置; 关着时是已播放 → 正在播放 → 接下来分段(见 `QueueListOrder`)。默认关。
    var queueKeepsOrder: Bool = false
    /// 随机播放怎么抽歌(#332): 完全随机, 或按播放次数让常听 / 少听的歌、歌手更常排在前面。
    var shufflePreference: ShufflePreference = .defaultValue
    /// 随机播放时按存下的过渡往下接(#519):放到存过过渡的歌,就把它接的那首排在后面。哪一档抽歌偏好都接;
    /// 存的过渡只在淡入淡出开着(音效输出)时用得上,别的时候不接。默认开。
    var shuffleFollowsSavedTransitions: Bool = true
    /// Uses the current synchronized lyric as the system Now Playing title.
    /// Users can still opt out because the remapped metadata is also visible
    /// to Control Center, Bluetooth receivers and in-car Now Playing surfaces.
    var lockScreenLyricsEnabled: Bool = true
    /// 音乐在锁屏、控制中心上用快退 / 快进代替上一首 / 下一首，秒数与有声书的快退快进相同。只在 iPhone / iPad 上生效。
    var musicLockScreenUsesSkip: Bool = false
    /// 锁屏、控制中心上显示收藏按钮。播放出口(AirPlay)按钮由系统画，管不到。
    var lockScreenShowsLike: Bool = true
    /// 是否让 AVAudioSession 把硬件输出 SR 切到当前歌曲采样率, 避免
    /// CoreAudio 自动重采样。仅 iOS 真机有效, 部分老款硬件无视该 hint。
    var matchOutputSampleRate: Bool = false
    /// 无缝播放 + 音效模式下匹配采样率时，同一张专辑里采样率不同的相邻曲目也切换
    /// 硬件采样率。默认关：同专辑内先重采样保持连续，换专辑时再切。
    var matchSampleRateWithinAlbum: Bool = false
    /// Mac 高保真直通时独占输出设备(Core Audio hog mode), 设备物理位深跟随歌曲。
    var exclusiveOutputEnabled: Bool = false
    /// Mac 高保真直通下显式启用原生 Core Audio Direct HAL 输出后端(默认关)，
    /// 用于非混音整数模式、768 kHz PCM 与 DSD256/512 DoP，绕过 EQ 与回放增益。
    var coreAudioDirectHALEnabled: Bool = false
    /// Existing High-Fidelity Direct installs stay bit-perfect until the user opts into 64-bit EQ/ReplayGain.
    var highFidelityDirectDSPOptIn: Bool = true
    /// Existing macOS installs that enabled Exclusive Output keep it scoped to High-Fidelity Direct until opted in.
    var exclusiveOutputInEffectsOptIn: Bool = true
    /// iPhone / iPad 播放时不打断别的 App 的声音(#311)。代价是系统不再把这里当作
    /// 「正在播放」的 App, 锁屏与耳机按键控制不到; CarPlay 连着时不混音。
    var mixesWithOtherAudio: Bool = false
    /// 「应用内音量」(#463): iPhone / iPad 播放页的音量条改调 Primuse 自己的音量, 在系统音量的
    /// 基础上再调小, 系统音量与别的 App 不受影响。默认关, 关着时音量条就是系统音量。
    var applicationVolumeEnabled: Bool = false

    // Compressor / Limiter
    var effectChainEnabled: Bool = true
    var compressorEnabled: Bool = false
    var compressorThreshold: Float = -20
    var compressorHeadRoom: Float = 5
    var compressorAttackTime: Float = 0.005
    var compressorReleaseTime: Float = 0.1
    var compressorMasterGain: Float = 5

    var compressorPresetId: String?

    // Reverb
    var reverbEnabled: Bool = false
    var reverbPresetIndex: Int = 3  // mediumHall
    var reverbWetDryMix: Float = 20
    var reverbRoomSize: Float = 55

    private enum LegacyTranscodeKeys: String, CodingKey {
        case navidromeTranscodeFormat
    }

    // Custom decoding: use decodeIfPresent for new fields so that older
    // persisted JSON (without compressor/reverb keys) does not fail to
    // decode — existing user settings are preserved on update.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outputMode = try c.decodeIfPresent(AudioOutputMode.self, forKey: .outputMode) ?? .effects
        dsdPlaybackMode = try c.decodeIfPresent(DSDPlaybackMode.self, forKey: .dsdPlaybackMode) ?? .automatic
        gaplessEnabled = try c.decodeIfPresent(Bool.self, forKey: .gaplessEnabled) ?? false
        crossfadeEnabled = try c.decodeIfPresent(Bool.self, forKey: .crossfadeEnabled) ?? false
        crossfadeMode = try c.decodeIfPresent(CrossfadeMode.self, forKey: .crossfadeMode) ?? .fixed
        crossfadeDuration = try c.decodeIfPresent(Double.self, forKey: .crossfadeDuration)
            ?? Self.defaultCrossfadeDuration
        keepAlbumsAsMastered = try c.decodeIfPresent(Bool.self, forKey: .keepAlbumsAsMastered) ?? true
        replayGainEnabled = try c.decodeIfPresent(Bool.self, forKey: .replayGainEnabled) ?? false
        replayGainMode = try c.decodeIfPresent(ReplayGainMode.self, forKey: .replayGainMode) ?? .track
        replayGainPreampDB = ReplayGainPolicy.sanitizedPreamp(try c.decodeIfPresent(Double.self, forKey: .replayGainPreampDB) ?? 0)
        spatialAudioEnabled = try c.decodeIfPresent(Bool.self, forKey: .spatialAudioEnabled) ?? false
        spatialHeadTrackingEnabled = try c.decodeIfPresent(Bool.self, forKey: .spatialHeadTrackingEnabled) ?? false
        audioCacheEnabled = try c.decodeIfPresent(Bool.self, forKey: .audioCacheEnabled) ?? true
        audioCacheLimitBytes = try c.decodeIfPresent(Int64.self, forKey: .audioCacheLimitBytes) ?? AudioCacheManager.defaultMaxCacheSize
        // 旧的持久化 JSON 里没有这两个键，必须解出 .original —— 升级上来的
        // 用户不能因为装了新版本就被改成转码。
        wifiStreamQuality = try c.decodeIfPresent(StreamQualityPreference.self, forKey: .wifiStreamQuality) ?? .original
        cellularStreamQuality = try c.decodeIfPresent(StreamQualityPreference.self, forKey: .cellularStreamQuality) ?? .original
        let legacy = try decoder.container(keyedBy: LegacyTranscodeKeys.self)
        streamTranscodeFormat = (try? c.decodeIfPresent(StreamTranscodeFormat.self, forKey: .streamTranscodeFormat))
            ?? (try? legacy.decodeIfPresent(StreamTranscodeFormat.self, forKey: .navidromeTranscodeFormat))
            ?? .mp3
        offlineDownloadQuality = try c.decodeIfPresent(StreamQualityPreference.self, forKey: .offlineDownloadQuality) ?? .original
        offlineDownloadFormat = (try? c.decodeIfPresent(StreamTranscodeFormat.self, forKey: .offlineDownloadFormat)) ?? .aac
        skipLeadingSilenceEnabled = try c.decodeIfPresent(Bool.self, forKey: .skipLeadingSilenceEnabled) ?? true
        skipTrailingSilenceEnabled = try c.decodeIfPresent(Bool.self, forKey: .skipTrailingSilenceEnabled) ?? false
        prewarmQueueCount = try c.decodeIfPresent(Int.self, forKey: .prewarmQueueCount) ?? 3
        playbackRate = try c.decodeIfPresent(Float.self, forKey: .playbackRate) ?? 1.0
        pitchSemitones = try c.decodeIfPresent(Int.self, forKey: .pitchSemitones) ?? 0
        speedPitchMode = (try? c.decodeIfPresent(PlaybackSpeedPitchMode.self, forKey: .speedPitchMode)) ?? .independent
        varispeedRate = VarispeedPolicy.clampedRate(try c.decodeIfPresent(Float.self, forKey: .varispeedRate) ?? VarispeedPolicy.defaultRate)
        independentPlaybackRate = VarispeedPolicy.clampedRate(try c.decodeIfPresent(Float.self, forKey: .independentPlaybackRate)
            ?? (speedPitchMode == .independent ? playbackRate : 1.0))
        musicHapticsEnabled = try c.decodeIfPresent(Bool.self, forKey: .musicHapticsEnabled) ?? false
        musicHapticsIntensity = MusicHapticsConfiguration.clampedIntensity(try c.decodeIfPresent(Double.self, forKey: .musicHapticsIntensity) ?? MusicHapticsConfiguration.defaultIntensity)
        musicHapticsStyle = (try? c.decodeIfPresent(MusicHapticsStyle.self, forKey: .musicHapticsStyle)) ?? .balanced
        musicHapticsCustomProfile = (try? c.decodeIfPresent(MusicHapticsCustomProfile.self, forKey: .musicHapticsCustomProfile))?.sanitized
        spokenWordPlaybackRate = try c.decodeIfPresent(Float.self, forKey: .spokenWordPlaybackRate) ?? 1.0
        spokenWordSkipBackwardSeconds = try c.decodeIfPresent(Int.self, forKey: .spokenWordSkipBackwardSeconds) ?? 15
        spokenWordSkipForwardSeconds = try c.decodeIfPresent(Int.self, forKey: .spokenWordSkipForwardSeconds) ?? 30
        spokenWordLockScreenUsesChapters = try c.decodeIfPresent(Bool.self, forKey: .spokenWordLockScreenUsesChapters) ?? true
        spokenWordSmartRewindEnabled = try c.decodeIfPresent(Bool.self, forKey: .spokenWordSmartRewindEnabled)
            ?? SpokenWordSmartRewindPolicy.enabledByDefault
        spokenWordSmartRewindLimitSeconds = try c.decodeIfPresent(Int.self, forKey: .spokenWordSmartRewindLimitSeconds)
            ?? SpokenWordSmartRewindPolicy.defaultLimit
        spokenWordSmartSpeedEnabled = try c.decodeIfPresent(Bool.self, forKey: .spokenWordSmartSpeedEnabled) ?? false
        let decodedLevel = (try? c.decodeIfPresent(SmartSpeedLevel.self, forKey: .spokenWordSmartSpeedLevel)) ?? .standard
        spokenWordSmartSpeedLevel = decodedLevel == .off ? .standard : decodedLevel
        spokenWordVoiceBoostEnabled = try c.decodeIfPresent(Bool.self, forKey: .spokenWordVoiceBoostEnabled) ?? false
        spokenWordGainDB = SpokenWordGainPolicy.sanitized((try? c.decodeIfPresent(Int.self, forKey: .spokenWordGainDB))
            ?? SpokenWordGainPolicy.defaultGainDB)
        medleySegmentSeconds = try c.decodeIfPresent(Int.self, forKey: .medleySegmentSeconds)
            ?? MedleySegmentPolicy.defaultSegmentLength
        medleyAutomaticLength = try c.decodeIfPresent(Bool.self, forKey: .medleyAutomaticLength) ?? true
        medleyPrefersPlaybackRange = try c.decodeIfPresent(Bool.self, forKey: .medleyPrefersPlaybackRange) ?? false
        autoContinueSimilarEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoContinueSimilarEnabled) ?? true
        previousRestartsCurrentSong = try c.decodeIfPresent(Bool.self, forKey: .previousRestartsCurrentSong) ?? true
        queueKeepsOrder = try c.decodeIfPresent(Bool.self, forKey: .queueKeepsOrder) ?? false
        // 新版本加的档位旧版本解不出来: 不认识的值按完全随机, 不让整包设置解码失败。
        shufflePreference = (try? c.decodeIfPresent(ShufflePreference.self, forKey: .shufflePreference)) ?? .defaultValue
        shuffleFollowsSavedTransitions = try c.decodeIfPresent(Bool.self, forKey: .shuffleFollowsSavedTransitions) ?? true
        lockScreenLyricsEnabled = try c.decodeIfPresent(Bool.self, forKey: .lockScreenLyricsEnabled) ?? true
        musicLockScreenUsesSkip = try c.decodeIfPresent(Bool.self, forKey: .musicLockScreenUsesSkip) ?? false
        lockScreenShowsLike = try c.decodeIfPresent(Bool.self, forKey: .lockScreenShowsLike) ?? true
        matchOutputSampleRate = try c.decodeIfPresent(Bool.self, forKey: .matchOutputSampleRate) ?? false
        matchSampleRateWithinAlbum = try c.decodeIfPresent(Bool.self, forKey: .matchSampleRateWithinAlbum) ?? false
        exclusiveOutputEnabled = try c.decodeIfPresent(Bool.self, forKey: .exclusiveOutputEnabled) ?? false
        coreAudioDirectHALEnabled = try c.decodeIfPresent(Bool.self, forKey: .coreAudioDirectHALEnabled) ?? false
        highFidelityDirectDSPOptIn = try c.decodeIfPresent(Bool.self, forKey: .highFidelityDirectDSPOptIn) ?? true
        exclusiveOutputInEffectsOptIn = try c.decodeIfPresent(Bool.self, forKey: .exclusiveOutputInEffectsOptIn) ?? true
        mixesWithOtherAudio = try c.decodeIfPresent(Bool.self, forKey: .mixesWithOtherAudio) ?? false
        applicationVolumeEnabled = try c.decodeIfPresent(Bool.self, forKey: .applicationVolumeEnabled) ?? false
        effectChainEnabled = try c.decodeIfPresent(Bool.self, forKey: .effectChainEnabled) ?? true
        compressorEnabled = try c.decodeIfPresent(Bool.self, forKey: .compressorEnabled) ?? false
        compressorThreshold = try c.decodeIfPresent(Float.self, forKey: .compressorThreshold) ?? -20
        compressorHeadRoom = try c.decodeIfPresent(Float.self, forKey: .compressorHeadRoom) ?? 5
        compressorAttackTime = try c.decodeIfPresent(Float.self, forKey: .compressorAttackTime) ?? 0.005
        compressorReleaseTime = try c.decodeIfPresent(Float.self, forKey: .compressorReleaseTime) ?? 0.1
        compressorMasterGain = try c.decodeIfPresent(Float.self, forKey: .compressorMasterGain) ?? 5
        compressorPresetId = try c.decodeIfPresent(String.self, forKey: .compressorPresetId)
        reverbEnabled = try c.decodeIfPresent(Bool.self, forKey: .reverbEnabled) ?? false
        reverbPresetIndex = try c.decodeIfPresent(Int.self, forKey: .reverbPresetIndex) ?? 3
        reverbWetDryMix = try c.decodeIfPresent(Float.self, forKey: .reverbWetDryMix) ?? 20
        reverbRoomSize = try c.decodeIfPresent(Float.self, forKey: .reverbRoomSize) ?? 55
    }

    init(
        outputMode: AudioOutputMode = .effects,
        dsdPlaybackMode: DSDPlaybackMode = .automatic,
        gaplessEnabled: Bool = false,
        crossfadeEnabled: Bool = false,
        crossfadeMode: CrossfadeMode = .smart,
        crossfadeDuration: Double = PlaybackSettings.defaultCrossfadeDuration,
        keepAlbumsAsMastered: Bool = true,
        replayGainEnabled: Bool = false,
        replayGainMode: ReplayGainMode = .automatic,
        replayGainPreampDB: Double = 0,
        spatialAudioEnabled: Bool = false,
        spatialHeadTrackingEnabled: Bool = false,
        audioCacheEnabled: Bool = true,
        audioCacheLimitBytes: Int64 = AudioCacheManager.defaultMaxCacheSize,
        wifiStreamQuality: StreamQualityPreference = .original,
        cellularStreamQuality: StreamQualityPreference = .original,
        streamTranscodeFormat: StreamTranscodeFormat = .mp3,
        offlineDownloadQuality: StreamQualityPreference = .original,
        offlineDownloadFormat: StreamTranscodeFormat = .aac,
        skipLeadingSilenceEnabled: Bool = true,
        skipTrailingSilenceEnabled: Bool = false,
        prewarmQueueCount: Int = 3,
        playbackRate: Float = 1.0,
        pitchSemitones: Int = 0,
        speedPitchMode: PlaybackSpeedPitchMode = .independent,
        varispeedRate: Float = VarispeedPolicy.defaultRate,
        independentPlaybackRate: Float = 1.0,
        musicHapticsEnabled: Bool = false,
        musicHapticsIntensity: Double = MusicHapticsConfiguration.defaultIntensity,
        musicHapticsStyle: MusicHapticsStyle = .balanced,
        musicHapticsCustomProfile: MusicHapticsCustomProfile? = nil,
        spokenWordPlaybackRate: Float = 1.0,
        spokenWordSkipBackwardSeconds: Int = 15,
        spokenWordSkipForwardSeconds: Int = 30,
        spokenWordLockScreenUsesChapters: Bool = true,
        spokenWordSmartRewindEnabled: Bool = SpokenWordSmartRewindPolicy.enabledByDefault,
        spokenWordSmartRewindLimitSeconds: Int = SpokenWordSmartRewindPolicy.defaultLimit,
        spokenWordSmartSpeedEnabled: Bool = false,
        spokenWordSmartSpeedLevel: SmartSpeedLevel = .standard,
        spokenWordVoiceBoostEnabled: Bool = false,
        spokenWordGainDB: Int = SpokenWordGainPolicy.defaultGainDB,
        medleySegmentSeconds: Int = MedleySegmentPolicy.defaultSegmentLength,
        medleyAutomaticLength: Bool = true,
        medleyPrefersPlaybackRange: Bool = false,
        autoContinueSimilarEnabled: Bool = true,
        previousRestartsCurrentSong: Bool = true,
        queueKeepsOrder: Bool = false,
        shufflePreference: ShufflePreference = .defaultValue,
        shuffleFollowsSavedTransitions: Bool = true,
        lockScreenLyricsEnabled: Bool = true,
        musicLockScreenUsesSkip: Bool = false,
        lockScreenShowsLike: Bool = true,
        matchOutputSampleRate: Bool = false,
        matchSampleRateWithinAlbum: Bool = false,
        exclusiveOutputEnabled: Bool = false,
        coreAudioDirectHALEnabled: Bool = false,
        highFidelityDirectDSPOptIn: Bool = true,
        exclusiveOutputInEffectsOptIn: Bool = true,
        mixesWithOtherAudio: Bool = false,
        applicationVolumeEnabled: Bool = false,
        effectChainEnabled: Bool = true,
        compressorEnabled: Bool = false,
        compressorThreshold: Float = -20,
        compressorHeadRoom: Float = 5,
        compressorAttackTime: Float = 0.005,
        compressorReleaseTime: Float = 0.1,
        compressorMasterGain: Float = 5,
        compressorPresetId: String? = nil,
        reverbEnabled: Bool = false,
        reverbPresetIndex: Int = 3,
        reverbWetDryMix: Float = 20,
        reverbRoomSize: Float = 55
    ) {
        self.outputMode = outputMode
        self.dsdPlaybackMode = dsdPlaybackMode
        self.gaplessEnabled = gaplessEnabled
        self.crossfadeEnabled = crossfadeEnabled
        self.crossfadeMode = crossfadeMode
        self.crossfadeDuration = crossfadeDuration
        self.keepAlbumsAsMastered = keepAlbumsAsMastered
        self.replayGainEnabled = replayGainEnabled
        self.replayGainMode = replayGainMode
        self.replayGainPreampDB = ReplayGainPolicy.sanitizedPreamp(replayGainPreampDB)
        self.spatialAudioEnabled = spatialAudioEnabled
        self.spatialHeadTrackingEnabled = spatialHeadTrackingEnabled
        self.audioCacheEnabled = audioCacheEnabled
        self.audioCacheLimitBytes = audioCacheLimitBytes
        self.wifiStreamQuality = wifiStreamQuality
        self.cellularStreamQuality = cellularStreamQuality
        self.streamTranscodeFormat = streamTranscodeFormat
        self.offlineDownloadQuality = offlineDownloadQuality
        self.offlineDownloadFormat = offlineDownloadFormat
        self.skipLeadingSilenceEnabled = skipLeadingSilenceEnabled
        self.skipTrailingSilenceEnabled = skipTrailingSilenceEnabled
        self.prewarmQueueCount = prewarmQueueCount
        self.playbackRate = playbackRate
        self.pitchSemitones = pitchSemitones
        self.speedPitchMode = speedPitchMode
        self.varispeedRate = VarispeedPolicy.clampedRate(varispeedRate)
        self.independentPlaybackRate = VarispeedPolicy.clampedRate(independentPlaybackRate)
        self.musicHapticsEnabled = musicHapticsEnabled
        self.musicHapticsIntensity = MusicHapticsConfiguration.clampedIntensity(musicHapticsIntensity)
        self.musicHapticsStyle = musicHapticsStyle
        self.musicHapticsCustomProfile = musicHapticsCustomProfile?.sanitized
        self.spokenWordPlaybackRate = spokenWordPlaybackRate
        self.spokenWordSkipBackwardSeconds = spokenWordSkipBackwardSeconds
        self.spokenWordSkipForwardSeconds = spokenWordSkipForwardSeconds
        self.spokenWordLockScreenUsesChapters = spokenWordLockScreenUsesChapters
        self.spokenWordSmartRewindEnabled = spokenWordSmartRewindEnabled
        self.spokenWordSmartRewindLimitSeconds = spokenWordSmartRewindLimitSeconds
        self.spokenWordSmartSpeedEnabled = spokenWordSmartSpeedEnabled
        self.spokenWordSmartSpeedLevel = spokenWordSmartSpeedLevel == .off ? .standard : spokenWordSmartSpeedLevel
        self.spokenWordVoiceBoostEnabled = spokenWordVoiceBoostEnabled
        self.spokenWordGainDB = SpokenWordGainPolicy.sanitized(spokenWordGainDB)
        self.medleySegmentSeconds = medleySegmentSeconds
        self.medleyAutomaticLength = medleyAutomaticLength
        self.medleyPrefersPlaybackRange = medleyPrefersPlaybackRange
        self.autoContinueSimilarEnabled = autoContinueSimilarEnabled
        self.previousRestartsCurrentSong = previousRestartsCurrentSong
        self.queueKeepsOrder = queueKeepsOrder
        self.shufflePreference = shufflePreference
        self.shuffleFollowsSavedTransitions = shuffleFollowsSavedTransitions
        self.lockScreenLyricsEnabled = lockScreenLyricsEnabled
        self.musicLockScreenUsesSkip = musicLockScreenUsesSkip
        self.lockScreenShowsLike = lockScreenShowsLike
        self.matchOutputSampleRate = matchOutputSampleRate
        self.matchSampleRateWithinAlbum = matchSampleRateWithinAlbum
        self.exclusiveOutputEnabled = exclusiveOutputEnabled
        self.coreAudioDirectHALEnabled = coreAudioDirectHALEnabled
        self.highFidelityDirectDSPOptIn = highFidelityDirectDSPOptIn
        self.exclusiveOutputInEffectsOptIn = exclusiveOutputInEffectsOptIn
        self.mixesWithOtherAudio = mixesWithOtherAudio
        self.applicationVolumeEnabled = applicationVolumeEnabled
        self.effectChainEnabled = effectChainEnabled
        self.compressorEnabled = compressorEnabled
        self.compressorThreshold = compressorThreshold
        self.compressorHeadRoom = compressorHeadRoom
        self.compressorAttackTime = compressorAttackTime
        self.compressorReleaseTime = compressorReleaseTime
        self.compressorMasterGain = compressorMasterGain
        self.compressorPresetId = compressorPresetId
        self.reverbEnabled = reverbEnabled
        self.reverbPresetIndex = reverbPresetIndex
        self.reverbWetDryMix = reverbWetDryMix
        self.reverbRoomSize = reverbRoomSize
    }

    /// 整包经 iCloud 键值存储同步到用户的每台设备, 但下面这些字段是按这台设备的
    /// 硬件与存储做的决定, 别的设备推来的整包不能替本机做主: Mac 上给缓存划 50 GB、
    /// 为外置 DAC 开高保真直通, 同步到 iPhone 上就是一台存储被占满、耳机里没了
    /// 均衡器的手机。远端整包到达时(`PlaybackSettingsStore.reloadFromDefaults`)这些
    /// 字段保留本机原值。整包格式不变, 旧版本照样解得开; 推上云端的整包里带的仍是
    /// 本机值, 收到的一方拿这张表把它们忽略掉。
    ///
    /// 新增字段时先问一句: 换一台设备, 用户还会想要同一个值吗? 不会的才放进来。
    static let deviceLocalFields = CloudKVSDeviceLocalFields<PlaybackSettings>([
        // 缓存开关与容量是本机存储的决定: 手机的 64 GB 和 Mac 的 2 TB 没法共用一个数。
        .init("audioCacheEnabled", \.audioCacheEnabled),
        .init("audioCacheLimitBytes", \.audioCacheLimitBytes),
        // 输出模式与 DSD 走哪条路取决于接在这台设备上的 DAC / 输出链路。
        .init("outputMode", \.outputMode),
        .init("dsdPlaybackMode", \.dsdPlaybackMode),
        // 让硬件输出采样率跟随歌曲只对 iOS 真机有意义, 而且部分硬件无视。
        .init("matchOutputSampleRate", \.matchOutputSampleRate),
        // 同专辑内切不切跟着这台设备接的 DAC 切换时停顿多长走。
        .init("matchSampleRateWithinAlbum", \.matchSampleRateWithinAlbum),
        // 独占的是接在这台 Mac 上的 DAC。
        .init("exclusiveOutputEnabled", \.exclusiveOutputEnabled),
        // Core Audio Direct HAL 后端取决于接在这台 Mac 上的 DAC 驱动兼容性。
        .init("coreAudioDirectHALEnabled", \.coreAudioDirectHALEnabled),
        .init("highFidelityDirectDSPOptIn", \.highFidelityDirectDSPOptIn),
        .init("exclusiveOutputInEffectsOptIn", \.exclusiveOutputInEffectsOptIn),
        // 提前准备几首是本机内存与网络预算的取舍。
        .init("prewarmQueueCount", \.prewarmQueueCount),
        // 头部追踪要这台设备连着带传感器的耳机; 空间音频本身是听感偏好, 照常同步。
        .init("spatialHeadTrackingEnabled", \.spatialHeadTrackingEnabled),
        // 和别的 App 一起出声是这台设备上的用法: 手机边玩游戏边听, 不等于 iPad 也要。
        .init("mixesWithOtherAudio", \.mixesWithOtherAudio),
        // 应用内音量是这台设备上的听法: 夜里嫌手机太响, 不等于 iPad 也要。
        .init("applicationVolumeEnabled", \.applicationVolumeEnabled),
        // 传输音质按这台设备的网络来: Mac 没有蜂窝, 手机的流量套餐也不是 Mac 的。
        .init("wifiStreamQuality", \.wifiStreamQuality),
        .init("cellularStreamQuality", \.cellularStreamQuality),
        .init("streamTranscodeFormat", \.streamTranscodeFormat),
        // 离线缓存存成什么码率是这台设备的存储取舍: Mac 上存原文件, 手机上省空间。
        .init("offlineDownloadQuality", \.offlineDownloadQuality),
        .init("offlineDownloadFormat", \.offlineDownloadFormat),
        // 音乐触感依赖本机 Taptic Engine 硬件, 按设备各自开关。
        .init("musicHapticsEnabled", \.musicHapticsEnabled),
    ])

    static func load(defaults: UserDefaults = .standard) -> PlaybackSettings {
        guard let data = defaults.data(forKey: defaultsKey),
              let settings = try? JSONDecoder().decode(PlaybackSettings.self, from: data) else {
            return PlaybackSettings()
        }
        return settings
    }

    func save(defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

}

@MainActor
@Observable
final class PlaybackSettingsStore {
    var outputMode: AudioOutputMode {
        didSet {
            persist()
            if outputMode != oldValue { applicationVolumeSettingDidChange?() }
        }
    }
    var dsdPlaybackMode: DSDPlaybackMode { didSet { persist() } }
    var gaplessEnabled: Bool {
        didSet {
            if gaplessEnabled, crossfadeEnabled {
                crossfadeEnabled = false
            }
            persist()
        }
    }
    var crossfadeEnabled: Bool {
        didSet {
            if crossfadeEnabled, gaplessEnabled {
                gaplessEnabled = false
            }
            persist()
        }
    }
    var crossfadeMode: CrossfadeMode { didSet { persist() } }
    var crossfadeDuration: Double { didSet { persist() } }
    var keepAlbumsAsMastered: Bool { didSet { persist() } }
    var replayGainEnabled: Bool { didSet { persist() } }
    var replayGainMode: ReplayGainMode { didSet { persist() } }
    var replayGainPreampDB: Double { didSet { persist() } }
    var spatialAudioEnabled: Bool {
        didSet {
            if !spatialAudioEnabled, spatialHeadTrackingEnabled {
                spatialHeadTrackingEnabled = false
            }
            persist()
        }
    }
    var spatialHeadTrackingEnabled: Bool {
        didSet {
            if spatialHeadTrackingEnabled, !spatialAudioEnabled {
                spatialAudioEnabled = true
            }
            persist()
        }
    }
    var audioCacheEnabled: Bool {
        didSet {
            persist()
            guard audioCacheEnabled != oldValue else { return }
            audioCacheEnabledDidChange?(audioCacheEnabled)
        }
    }
    var audioCacheLimitBytes: Int64 { didSet { persist() } }
    var wifiStreamQuality: StreamQualityPreference { didSet { persist() } }
    var cellularStreamQuality: StreamQualityPreference { didSet { persist() } }
    var streamTranscodeFormat: StreamTranscodeFormat { didSet { persist() } }
    var offlineDownloadQuality: StreamQualityPreference { didSet { persist() } }
    var offlineDownloadFormat: StreamTranscodeFormat { didSet { persist() } }
    var skipLeadingSilenceEnabled: Bool { didSet { persist() } }
    var skipTrailingSilenceEnabled: Bool { didSet { persist() } }
    var prewarmQueueCount: Int {
        didSet {
            let clamped = max(0, min(8, prewarmQueueCount))
            if clamped != prewarmQueueCount {
                prewarmQueueCount = clamped
                return
            }
            persist()
        }
    }
    var playbackRate: Float { didSet { handlePlaybackRateChanged() } }
    var pitchSemitones: Int {
        didSet {
            let clamped = PlaybackPitchPolicy.clamped(pitchSemitones)
            if clamped != pitchSemitones {
                pitchSemitones = clamped
                return
            }
            persist()
        }
    }
    var speedPitchMode: PlaybackSpeedPitchMode { didSet { handleSpeedPitchModeChanged(from: oldValue) } }
    var varispeedRate: Float { didSet { handleVarispeedRateChanged() } }
    var musicHapticsEnabled: Bool { didSet { persist() } }
    var musicHapticsIntensity: Double { didSet { handleMusicHapticsIntensityChanged() } }
    var musicHapticsStyle: MusicHapticsStyle { didSet { persist() } }
    var musicHapticsCustomProfile: MusicHapticsCustomProfile { didSet { persist() } }
    var spokenWordPlaybackRate: Float {
        didSet {
            let clamped = SpokenWordPlaybackRatePolicy.clamped(spokenWordPlaybackRate)
            if clamped != spokenWordPlaybackRate {
                spokenWordPlaybackRate = clamped
                return
            }
            persist()
        }
    }
    var spokenWordSkipBackwardSeconds: Int {
        didSet {
            let clamped = SpokenWordSkipPolicy.clampedInterval(spokenWordSkipBackwardSeconds)
            if clamped != spokenWordSkipBackwardSeconds {
                spokenWordSkipBackwardSeconds = clamped
                return
            }
            persist()
        }
    }
    var spokenWordSkipForwardSeconds: Int {
        didSet {
            let clamped = SpokenWordSkipPolicy.clampedInterval(spokenWordSkipForwardSeconds)
            if clamped != spokenWordSkipForwardSeconds {
                spokenWordSkipForwardSeconds = clamped
                return
            }
            persist()
        }
    }
    var spokenWordLockScreenUsesChapters: Bool { didSet { persist() } }
    var spokenWordSmartRewindEnabled: Bool { didSet { persist() } }
    var spokenWordSmartSpeedEnabled: Bool { didSet { persist() } }
    var spokenWordSmartSpeedLevel: SmartSpeedLevel { didSet { persist() } }
    var spokenWordVoiceBoostEnabled: Bool { didSet { persist() } }
    var spokenWordGainDB: Int {
        didSet {
            let sanitized = SpokenWordGainPolicy.sanitized(spokenWordGainDB)
            if sanitized != spokenWordGainDB {
                spokenWordGainDB = sanitized
                return
            }
            persist()
        }
    }
    var spokenWordSmartRewindLimitSeconds: Int {
        didSet {
            let clamped = SpokenWordSmartRewindPolicy.clampedLimit(spokenWordSmartRewindLimitSeconds)
            if clamped != spokenWordSmartRewindLimitSeconds {
                spokenWordSmartRewindLimitSeconds = clamped
                return
            }
            persist()
        }
    }
    var medleySegmentSeconds: Int {
        didSet {
            let clamped = MedleySegmentPolicy.clampedSegmentLength(medleySegmentSeconds)
            if clamped != medleySegmentSeconds {
                medleySegmentSeconds = clamped
                return
            }
            persist()
        }
    }
    var medleyAutomaticLength: Bool { didSet { persist() } }
    var medleyPrefersPlaybackRange: Bool { didSet { persist() } }
    var autoContinueSimilarEnabled: Bool { didSet { persist() } }
    var previousRestartsCurrentSong: Bool { didSet { persist() } }
    var queueKeepsOrder: Bool { didSet { persist() } }
    var shufflePreference: ShufflePreference { didSet { persist() } }
    var shuffleFollowsSavedTransitions: Bool { didSet { persist() } }
    var lockScreenLyricsEnabled: Bool { didSet { persist() } }
    var musicLockScreenUsesSkip: Bool { didSet { persist() } }
    var lockScreenShowsLike: Bool { didSet { persist() } }
    var matchOutputSampleRate: Bool { didSet { persist() } }
    var matchSampleRateWithinAlbum: Bool { didSet { persist() } }
    var exclusiveOutputEnabled: Bool { didSet { persist() } }
    var coreAudioDirectHALEnabled: Bool { didSet { persist() } }
    var highFidelityDirectDSPOptIn: Bool { didSet { persist() } }
    var exclusiveOutputInEffectsOptIn: Bool { didSet { persist() } }
    var mixesWithOtherAudio: Bool {
        didSet {
            persist()
            if mixesWithOtherAudio != oldValue { audioSessionMixingDidChange?() }
        }
    }
    var applicationVolumeEnabled: Bool {
        didSet {
            persist()
            if applicationVolumeEnabled != oldValue { applicationVolumeSettingDidChange?() }
        }
    }

    // Compressor / Limiter
    var effectChainEnabled: Bool { didSet { persist() } }
    var compressorEnabled: Bool { didSet { persist() } }
    var compressorThreshold: Float { didSet { persist() } }
    var compressorHeadRoom: Float { didSet { persist() } }
    var compressorAttackTime: Float { didSet { persist() } }
    var compressorReleaseTime: Float { didSet { persist() } }
    var compressorMasterGain: Float { didSet { persist() } }
    var compressorPresetId: String? { didSet { persist() } }

    // Reverb
    var reverbEnabled: Bool { didSet { persist() } }
    var reverbPresetIndex: Int { didSet { persist() } }
    var reverbWetDryMix: Float { didSet { persist() } }
    var reverbRoomSize: Float { didSet { persist() } }

    private let defaults: UserDefaults
    @ObservationIgnored private let cloudSync: CloudKVSSync
    @ObservationIgnored private var lastPersistedSettings: PlaybackSettings?
    var suppressPersist = false
    @ObservationIgnored var savedIndependentPlaybackRate: Float = 1.0
    @ObservationIgnored var audioCacheEnabledDidChange: ((Bool) -> Void)?
    @ObservationIgnored var audioSessionMixingDidChange: (() -> Void)?
    @ObservationIgnored var applicationVolumeSettingDidChange: (() -> Void)?

    init(defaults: UserDefaults = .standard, cloudSync: CloudKVSSync = .shared) {
        self.defaults = defaults
        self.cloudSync = cloudSync
        _ = PlaybackSettings.applyHighFidelityDecouplingRolloutIfNeeded(defaults: defaults)
        let s = PlaybackSettings.load(defaults: defaults)
        self.outputMode = s.outputMode
        self.dsdPlaybackMode = s.dsdPlaybackMode
        self.gaplessEnabled = s.gaplessEnabled
        self.crossfadeEnabled = s.crossfadeEnabled
        self.crossfadeMode = s.crossfadeMode
        self.crossfadeDuration = s.crossfadeDuration
        self.keepAlbumsAsMastered = s.keepAlbumsAsMastered
        self.replayGainEnabled = s.replayGainEnabled
        self.replayGainMode = s.replayGainMode
        self.replayGainPreampDB = s.replayGainPreampDB
        self.spatialAudioEnabled = s.spatialAudioEnabled
        self.spatialHeadTrackingEnabled = s.spatialAudioEnabled && s.spatialHeadTrackingEnabled
        self.audioCacheEnabled = s.audioCacheEnabled
        self.audioCacheLimitBytes = s.audioCacheLimitBytes
        self.wifiStreamQuality = s.wifiStreamQuality
        self.cellularStreamQuality = s.cellularStreamQuality
        self.streamTranscodeFormat = s.streamTranscodeFormat
        self.offlineDownloadQuality = s.offlineDownloadQuality
        self.offlineDownloadFormat = s.offlineDownloadFormat
        self.skipLeadingSilenceEnabled = s.skipLeadingSilenceEnabled
        self.skipTrailingSilenceEnabled = s.skipTrailingSilenceEnabled
        self.prewarmQueueCount = max(0, min(8, s.prewarmQueueCount))
        let clampedPlaybackRate = VarispeedPolicy.clampedRate(s.playbackRate)
        self.playbackRate = clampedPlaybackRate
        self.pitchSemitones = PlaybackPitchPolicy.clamped(s.pitchSemitones)
        self.speedPitchMode = s.speedPitchMode
        self.varispeedRate = VarispeedPolicy.clampedRate(s.varispeedRate)
        self.savedIndependentPlaybackRate = s.speedPitchMode == .independent
            ? clampedPlaybackRate : VarispeedPolicy.clampedRate(s.independentPlaybackRate)
        self.musicHapticsEnabled = s.musicHapticsEnabled
        self.musicHapticsIntensity = MusicHapticsConfiguration.clampedIntensity(s.musicHapticsIntensity)
        self.musicHapticsStyle = s.musicHapticsStyle
        self.musicHapticsCustomProfile = s.musicHapticsCustomProfile ?? .default
        self.spokenWordPlaybackRate = SpokenWordPlaybackRatePolicy.clamped(s.spokenWordPlaybackRate)
        self.spokenWordSkipBackwardSeconds = SpokenWordSkipPolicy.clampedInterval(s.spokenWordSkipBackwardSeconds)
        self.spokenWordSkipForwardSeconds = SpokenWordSkipPolicy.clampedInterval(s.spokenWordSkipForwardSeconds)
        self.spokenWordLockScreenUsesChapters = s.spokenWordLockScreenUsesChapters
        self.spokenWordSmartRewindEnabled = s.spokenWordSmartRewindEnabled
        self.spokenWordSmartRewindLimitSeconds = SpokenWordSmartRewindPolicy.clampedLimit(s.spokenWordSmartRewindLimitSeconds)
        self.spokenWordSmartSpeedEnabled = s.spokenWordSmartSpeedEnabled
        self.spokenWordSmartSpeedLevel = s.spokenWordSmartSpeedLevel == .off ? .standard : s.spokenWordSmartSpeedLevel
        self.spokenWordVoiceBoostEnabled = s.spokenWordVoiceBoostEnabled
        self.spokenWordGainDB = SpokenWordGainPolicy.sanitized(s.spokenWordGainDB)
        self.medleySegmentSeconds = MedleySegmentPolicy.clampedSegmentLength(s.medleySegmentSeconds)
        self.medleyAutomaticLength = s.medleyAutomaticLength
        self.medleyPrefersPlaybackRange = s.medleyPrefersPlaybackRange
        self.autoContinueSimilarEnabled = s.autoContinueSimilarEnabled
        self.previousRestartsCurrentSong = s.previousRestartsCurrentSong
        self.queueKeepsOrder = s.queueKeepsOrder
        self.shufflePreference = s.shufflePreference
        self.shuffleFollowsSavedTransitions = s.shuffleFollowsSavedTransitions
        self.lockScreenLyricsEnabled = s.lockScreenLyricsEnabled
        self.musicLockScreenUsesSkip = s.musicLockScreenUsesSkip
        self.lockScreenShowsLike = s.lockScreenShowsLike
        self.matchOutputSampleRate = s.matchOutputSampleRate
        self.matchSampleRateWithinAlbum = s.matchSampleRateWithinAlbum
        self.exclusiveOutputEnabled = s.exclusiveOutputEnabled
        self.coreAudioDirectHALEnabled = s.coreAudioDirectHALEnabled
        self.highFidelityDirectDSPOptIn = s.highFidelityDirectDSPOptIn
        self.exclusiveOutputInEffectsOptIn = s.exclusiveOutputInEffectsOptIn
        self.mixesWithOtherAudio = s.mixesWithOtherAudio
        self.applicationVolumeEnabled = s.applicationVolumeEnabled
        self.effectChainEnabled = s.effectChainEnabled
        self.compressorEnabled = s.compressorEnabled
        self.compressorThreshold = s.compressorThreshold
        self.compressorHeadRoom = s.compressorHeadRoom
        self.compressorAttackTime = s.compressorAttackTime
        self.compressorReleaseTime = s.compressorReleaseTime
        self.compressorMasterGain = s.compressorMasterGain
        self.compressorPresetId = s.compressorPresetId
        self.reverbEnabled = s.reverbEnabled
        self.reverbPresetIndex = s.reverbPresetIndex
        self.reverbWetDryMix = s.reverbWetDryMix
        self.reverbRoomSize = s.reverbRoomSize
        self.lastPersistedSettings = snapshot()

        // 新装的设备还没有自己的设置: 灰度迁移只写本机默认值, 不能当成用户编辑
        // 推上 iCloud —— 那会把别的设备上的播放设置整份换成默认值。
        let hadPersistedSettings = defaults.data(forKey: PlaybackSettings.defaultsKey) != nil
        cloudSync.register(key: PlaybackSettings.defaultsKey) { [weak self] in
            guard let self else { return }
            self.reloadFromDefaults(preservingDeviceLocal: !self.cloudSync.isApplyingOfflineSnapshot)
        }
        let lyricsRolledOut = PlaybackSettings.applyLockScreenLyricsRolloutIfNeeded(defaults: defaults)
        let crossfadeRolledOut = PlaybackSettings.applyCrossfadeDurationRolloutIfNeeded(defaults: defaults)
        if lyricsRolledOut || crossfadeRolledOut {
            reloadFromDefaults()
            if hadPersistedSettings {
                cloudSync.markChanged(key: PlaybackSettings.defaultsKey)
            }
        }
    }
}

extension PlaybackSettingsStore {
    /// The one-line "play as medley" menu title, naming the length per song.
    var medleyPlayQueueTitle: String {
        medleyAutomaticLength
            ? String(localized: "medley_play_queue_automatic")
            : String(format: String(localized: "medley_play_queue_format"), medleySegmentSeconds)
    }
    /// The badge shown while a medley plays.
    var medleyBadgeTitle: String {
        medleyAutomaticLength
            ? String(localized: "medley_badge_automatic")
            : String(format: String(localized: "medley_badge_format"), medleySegmentSeconds)
    }
    /// What the length picker shows: `MedleySegmentPolicy.automaticSegmentChoice`
    /// for the highlight's own length, otherwise the fixed seconds.
    var medleySegmentChoice: Int {
        get { medleyAutomaticLength ? MedleySegmentPolicy.automaticSegmentChoice : medleySegmentSeconds }
        set {
            if newValue == MedleySegmentPolicy.automaticSegmentChoice {
                medleyAutomaticLength = true
            } else {
                medleySegmentSeconds = newValue
                medleyAutomaticLength = false
            }
        }
    }

    /// Re-apply values from UserDefaults (used after KVS pushes a remote update,
    /// and after a one-time rollout rewrote the local payload).
    ///
    /// 到这里时 UserDefaults 里已经是远端整包(`CloudKVSSync` 先写 defaults 再回调)。
    /// 套用到内存前, 把只属于本机的字段(`PlaybackSettings.deviceLocalFields`)换回
    /// 内存里的当前值: 那就是本机套用远端之前的值 —— 新装设备上则是默认值, 两种都
    /// 不能被远端顶掉。合并结果还要写回 UserDefaults, `AudioCacheManager` 这类直接
    /// 读 defaults 的地方才看得到本机值, 下次启动也才装得回来。但这不是一次编辑,
    /// 绝不能经 `persist()` 走 `markChanged`: 推回去会让两台设备拿各自的本机值来回
    /// 互推。灰度迁移那条路上 defaults 里的本机字段与内存一致, 合并是恒等, 不写回。
    private func reloadFromDefaults(preservingDeviceLocal: Bool = true) {
        let loaded = PlaybackSettings.load(defaults: defaults)
        let merge = PlaybackSettings.deviceLocalFields.merge(
            remote: loaded,
            local: preservingDeviceLocal ? snapshot() : loaded
        )
        let s = merge.settings
        suppressPersist = true
        defer { suppressPersist = false }

        outputMode = s.outputMode
        dsdPlaybackMode = s.dsdPlaybackMode
        gaplessEnabled = s.gaplessEnabled
        crossfadeEnabled = s.crossfadeEnabled
        crossfadeMode = s.crossfadeMode
        crossfadeDuration = s.crossfadeDuration
        keepAlbumsAsMastered = s.keepAlbumsAsMastered
        replayGainEnabled = s.replayGainEnabled
        replayGainMode = s.replayGainMode
        replayGainPreampDB = s.replayGainPreampDB
        spatialAudioEnabled = s.spatialAudioEnabled
        spatialHeadTrackingEnabled = s.spatialAudioEnabled && s.spatialHeadTrackingEnabled
        audioCacheEnabled = s.audioCacheEnabled
        audioCacheLimitBytes = s.audioCacheLimitBytes
        wifiStreamQuality = s.wifiStreamQuality
        cellularStreamQuality = s.cellularStreamQuality
        streamTranscodeFormat = s.streamTranscodeFormat
        offlineDownloadQuality = s.offlineDownloadQuality
        offlineDownloadFormat = s.offlineDownloadFormat
        skipLeadingSilenceEnabled = s.skipLeadingSilenceEnabled
        skipTrailingSilenceEnabled = s.skipTrailingSilenceEnabled
        prewarmQueueCount = max(0, min(8, s.prewarmQueueCount))
        playbackRate = VarispeedPolicy.clampedRate(s.playbackRate)
        pitchSemitones = PlaybackPitchPolicy.clamped(s.pitchSemitones)
        speedPitchMode = s.speedPitchMode
        varispeedRate = VarispeedPolicy.clampedRate(s.varispeedRate)
        savedIndependentPlaybackRate = s.speedPitchMode == .independent
            ? playbackRate : VarispeedPolicy.clampedRate(s.independentPlaybackRate)
        musicHapticsEnabled = s.musicHapticsEnabled
        musicHapticsIntensity = MusicHapticsConfiguration.clampedIntensity(s.musicHapticsIntensity)
        musicHapticsStyle = s.musicHapticsStyle
        if let profile = s.musicHapticsCustomProfile { musicHapticsCustomProfile = profile.sanitized }
        spokenWordPlaybackRate = SpokenWordPlaybackRatePolicy.clamped(s.spokenWordPlaybackRate)
        spokenWordSkipBackwardSeconds = SpokenWordSkipPolicy.clampedInterval(s.spokenWordSkipBackwardSeconds)
        spokenWordSkipForwardSeconds = SpokenWordSkipPolicy.clampedInterval(s.spokenWordSkipForwardSeconds)
        spokenWordLockScreenUsesChapters = s.spokenWordLockScreenUsesChapters
        spokenWordSmartRewindEnabled = s.spokenWordSmartRewindEnabled
        spokenWordSmartRewindLimitSeconds = SpokenWordSmartRewindPolicy.clampedLimit(s.spokenWordSmartRewindLimitSeconds)
        spokenWordSmartSpeedEnabled = s.spokenWordSmartSpeedEnabled
        spokenWordSmartSpeedLevel = s.spokenWordSmartSpeedLevel == .off ? .standard : s.spokenWordSmartSpeedLevel
        spokenWordVoiceBoostEnabled = s.spokenWordVoiceBoostEnabled
        spokenWordGainDB = SpokenWordGainPolicy.sanitized(s.spokenWordGainDB)
        medleySegmentSeconds = MedleySegmentPolicy.clampedSegmentLength(s.medleySegmentSeconds)
        medleyAutomaticLength = s.medleyAutomaticLength
        medleyPrefersPlaybackRange = s.medleyPrefersPlaybackRange
        autoContinueSimilarEnabled = s.autoContinueSimilarEnabled
        previousRestartsCurrentSong = s.previousRestartsCurrentSong
        queueKeepsOrder = s.queueKeepsOrder
        shufflePreference = s.shufflePreference
        shuffleFollowsSavedTransitions = s.shuffleFollowsSavedTransitions
        lockScreenLyricsEnabled = s.lockScreenLyricsEnabled
        musicLockScreenUsesSkip = s.musicLockScreenUsesSkip
        lockScreenShowsLike = s.lockScreenShowsLike
        matchOutputSampleRate = s.matchOutputSampleRate
        matchSampleRateWithinAlbum = s.matchSampleRateWithinAlbum
        exclusiveOutputEnabled = s.exclusiveOutputEnabled
        coreAudioDirectHALEnabled = s.coreAudioDirectHALEnabled
        highFidelityDirectDSPOptIn = s.highFidelityDirectDSPOptIn
        exclusiveOutputInEffectsOptIn = s.exclusiveOutputInEffectsOptIn
        mixesWithOtherAudio = s.mixesWithOtherAudio
        applicationVolumeEnabled = s.applicationVolumeEnabled
        effectChainEnabled = s.effectChainEnabled
        compressorEnabled = s.compressorEnabled
        compressorThreshold = s.compressorThreshold
        compressorHeadRoom = s.compressorHeadRoom
        compressorAttackTime = s.compressorAttackTime
        compressorReleaseTime = s.compressorReleaseTime
        compressorMasterGain = s.compressorMasterGain
        compressorPresetId = s.compressorPresetId
        reverbEnabled = s.reverbEnabled
        reverbPresetIndex = s.reverbPresetIndex
        reverbWetDryMix = s.reverbWetDryMix
        reverbRoomSize = s.reverbRoomSize

        let appliedSettings = snapshot()
        lastPersistedSettings = appliedSettings
        guard !merge.keptFields.isEmpty else { return }
        // 写回的是套用后的内存快照(已做范围与联动归一), 与 `persist()` 落盘的
        // 内容一致, 只是不推云端。
        appliedSettings.save(defaults: defaults)
        plog("☁️ PlaybackSettings remote payload applied, kept device-local: \(merge.keptFields.joined(separator: ", "))")
    }

    func snapshot() -> PlaybackSettings {
        PlaybackSettings(
            outputMode: outputMode,
            dsdPlaybackMode: dsdPlaybackMode,
            gaplessEnabled: gaplessEnabled,
            crossfadeEnabled: crossfadeEnabled,
            crossfadeMode: crossfadeMode,
            crossfadeDuration: crossfadeDuration,
            keepAlbumsAsMastered: keepAlbumsAsMastered,
            replayGainEnabled: replayGainEnabled,
            replayGainMode: replayGainMode,
            replayGainPreampDB: replayGainPreampDB,
            spatialAudioEnabled: spatialAudioEnabled,
            spatialHeadTrackingEnabled: spatialHeadTrackingEnabled,
            audioCacheEnabled: audioCacheEnabled,
            audioCacheLimitBytes: audioCacheLimitBytes,
            wifiStreamQuality: wifiStreamQuality,
            cellularStreamQuality: cellularStreamQuality,
            streamTranscodeFormat: streamTranscodeFormat,
            offlineDownloadQuality: offlineDownloadQuality,
            offlineDownloadFormat: offlineDownloadFormat,
            skipLeadingSilenceEnabled: skipLeadingSilenceEnabled,
            skipTrailingSilenceEnabled: skipTrailingSilenceEnabled,
            prewarmQueueCount: prewarmQueueCount,
            playbackRate: playbackRate,
            pitchSemitones: pitchSemitones,
            speedPitchMode: speedPitchMode,
            varispeedRate: varispeedRate,
            independentPlaybackRate: savedIndependentPlaybackRate,
            musicHapticsEnabled: musicHapticsEnabled,
            musicHapticsIntensity: musicHapticsIntensity,
            musicHapticsStyle: musicHapticsStyle,
            musicHapticsCustomProfile: musicHapticsCustomProfile,
            spokenWordPlaybackRate: spokenWordPlaybackRate,
            spokenWordSkipBackwardSeconds: spokenWordSkipBackwardSeconds,
            spokenWordSkipForwardSeconds: spokenWordSkipForwardSeconds,
            spokenWordLockScreenUsesChapters: spokenWordLockScreenUsesChapters,
            spokenWordSmartRewindEnabled: spokenWordSmartRewindEnabled,
            spokenWordSmartRewindLimitSeconds: spokenWordSmartRewindLimitSeconds,
            spokenWordSmartSpeedEnabled: spokenWordSmartSpeedEnabled,
            spokenWordSmartSpeedLevel: spokenWordSmartSpeedLevel,
            spokenWordVoiceBoostEnabled: spokenWordVoiceBoostEnabled,
            spokenWordGainDB: spokenWordGainDB,
            medleySegmentSeconds: medleySegmentSeconds,
            medleyAutomaticLength: medleyAutomaticLength,
            medleyPrefersPlaybackRange: medleyPrefersPlaybackRange,
            autoContinueSimilarEnabled: autoContinueSimilarEnabled,
            previousRestartsCurrentSong: previousRestartsCurrentSong,
            queueKeepsOrder: queueKeepsOrder,
            shufflePreference: shufflePreference,
            shuffleFollowsSavedTransitions: shuffleFollowsSavedTransitions,
            lockScreenLyricsEnabled: lockScreenLyricsEnabled,
            musicLockScreenUsesSkip: musicLockScreenUsesSkip,
            lockScreenShowsLike: lockScreenShowsLike,
            matchOutputSampleRate: matchOutputSampleRate,
            matchSampleRateWithinAlbum: matchSampleRateWithinAlbum,
            exclusiveOutputEnabled: exclusiveOutputEnabled,
            coreAudioDirectHALEnabled: coreAudioDirectHALEnabled,
            highFidelityDirectDSPOptIn: highFidelityDirectDSPOptIn,
            exclusiveOutputInEffectsOptIn: exclusiveOutputInEffectsOptIn,
            mixesWithOtherAudio: mixesWithOtherAudio,
            applicationVolumeEnabled: applicationVolumeEnabled,
            effectChainEnabled: effectChainEnabled,
            compressorEnabled: compressorEnabled,
            compressorThreshold: compressorThreshold,
            compressorHeadRoom: compressorHeadRoom,
            compressorAttackTime: compressorAttackTime,
            compressorReleaseTime: compressorReleaseTime,
            compressorMasterGain: compressorMasterGain,
            compressorPresetId: compressorPresetId,
            reverbEnabled: reverbEnabled,
            reverbPresetIndex: reverbPresetIndex,
            reverbWetDryMix: reverbWetDryMix,
            reverbRoomSize: reverbRoomSize
        )
    }

    func persist() {
        guard !suppressPersist else { return }
        let settings = snapshot()
        // 联动字段的 didSet 和界面的 onChange 都可能回写同一份最终值。
        // 不重复编码、写偏好或抬高云端修订号。
        guard settings != lastPersistedSettings else { return }
        settings.save(defaults: defaults)
        lastPersistedSettings = settings
        cloudSync.markChanged(key: PlaybackSettings.defaultsKey)
    }
}
