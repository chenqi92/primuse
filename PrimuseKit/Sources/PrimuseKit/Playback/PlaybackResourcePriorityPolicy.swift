import Foundation

/// 播放资源倾斜与单曲整轨内存缓冲（RAM Buffer）的有界策略。
///
/// 设计约束：
/// 1. 两个开关均按本机硬件独立保存在 `UserDefaults`，默认关闭，不影响既有播放与测试链路；
/// 2. 整轨内存缓冲仅作用于当前解码单曲（上限 256 MiB），遇到系统内存压力告警时立即回退磁盘流；
/// 3. 播放优先调度仅调低后台非实时分析占空比并暂缓后台推荐重算，不取消任何用户主动发起的任务。
public enum PlaybackResourcePriorityPolicy {
    public static let playbackPriorityEnabledKey = "primuse.playback.priorityModeEnabled"
    public static let memoryPlaybackEnabledKey = "primuse.playback.memoryBufferEnabled"

    /// 单曲整轨载入内存的最大字节数（256 MiB），覆盖常规 Hi-Res FLAC 与 DSD64/128 单曲。
    public static let maxMemoryPlaybackTrackBytes: Int64 = 256 * 1_024 * 1_024
    /// 收到系统内存压力告警后的冷却秒数，期间暂停新的整轨内存载入。
    public static let memoryPressureCooldownSeconds: TimeInterval = 60
    /// 播放优先开启且正在出声时，后台响度/曲目结构分析的最小低干扰占空比（3%）。
    public static let throttledBackgroundAnalysisDutyCycle: Double = 0.03
    /// 整轨内存缓冲开启时，非受限高速源的在线 Range 流块预读窗口上限。
    public static let boostedStreamPrefetchChunks: Int = 16
    /// 整轨内存缓冲开启时，受限并发源（basePrefetchAhead == 1，如 115/OpenList/WebDAV/FTP/群晖）的安全预读上限。
    public static let constrainedBoostedStreamPrefetchChunks: Int = 2

    public static func shouldLoadFileIntoMemory(
        memoryPlaybackEnabled: Bool,
        isUnderMemoryPressure: Bool,
        fileSizeBytes: Int64
    ) -> Bool {
        guard memoryPlaybackEnabled,
              !isUnderMemoryPressure,
              fileSizeBytes > 0,
              fileSizeBytes <= maxMemoryPlaybackTrackBytes else {
            return false
        }
        return true
    }

    public static func effectiveStreamPrefetchAhead(
        basePrefetchAhead: Int,
        memoryPlaybackEnabled: Bool,
        isUnderMemoryPressure: Bool,
        totalLengthBytes: Int64
    ) -> Int {
        let clampedBase = max(0, basePrefetchAhead)
        guard memoryPlaybackEnabled,
              !isUnderMemoryPressure,
              totalLengthBytes > 0,
              totalLengthBytes <= maxMemoryPlaybackTrackBytes else {
            return clampedBase
        }
        // 零预取源（如 OneDrive 顺序流式传输）必须保持 0，避免并发 Range 与顺序拉流重复下载。
        guard clampedBase > 0 else { return 0 }
        // 受限源（115/OpenList/WebDAV/InfiniCloud/FTP/群晖等）保持保守上限，防止触发限速或连接排队。
        if clampedBase == 1 {
            return constrainedBoostedStreamPrefetchChunks
        }
        if clampedBase < 4 {
            return min(boostedStreamPrefetchChunks, clampedBase * 2)
        }
        return max(clampedBase, boostedStreamPrefetchChunks)
    }

    public static func effectiveBackgroundDutyCycle(
        baseDutyCycle: Double,
        priorityModeEnabled: Bool,
        isActivelyPlayingAudio: Bool
    ) -> Double {
        let clampedBase = min(max(baseDutyCycle, 0.01), 1.0)
        guard priorityModeEnabled, isActivelyPlayingAudio else {
            return clampedBase
        }
        return min(clampedBase, throttledBackgroundAnalysisDutyCycle)
    }

    public static func shouldHoldLatencyCriticalActivity(
        priorityModeEnabled: Bool,
        isActivelyPlayingAudio: Bool
    ) -> Bool {
        priorityModeEnabled && isActivelyPlayingAudio
    }
}
