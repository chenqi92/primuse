import PrimuseKit
import SwiftUI

/// 播放页最底下那一行:不止一个音乐源时写这首歌来自哪个源;声音没从手机扬声器出(耳机、蓝牙、
/// 隔空播放、车载、投放到 DLNA 设备)时写设备名,开着睡眠定时时写还剩多久。
/// 几项排成一组整体居中,中间用「·」隔开,不往两端分。
/// 什么都没有就空着。落在 Home 指示条那一带,只是文字、不可点。自己读播放器状态,
/// 倒计时每秒只重画这一行。
struct NowPlayingStatusLine: View {
    /// 有声内容的定时写在下面的「定时」块里,这里不重复;「播放页按钮」里也能关掉。
    let showsSleepTimer: Bool
    let showsOutput: Bool
    let source: NowPlayingSourceLabel?
    let tint: Color
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.playerSurfaceIsAwake) private var surfaceIsAwake
    @Environment(\.isRenderingSceneActive) private var isRenderingSceneActive

    #if DEBUG
    /// 取证用:`PRIMUSE_DEBUG_SLEEP_MINUTES=<分钟>` 一出现就开一个睡眠定时。冒充输出设备见 `NowPlayingOutputDevice`。
    private static let debugSleepMinutes = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_SLEEP_MINUTES"]
        .flatMap(Int.init)
    #endif

    private struct Output: Equatable {
        let symbol: String
        let name: String
    }

    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var storage = ""
    @AppStorage(WordLyricsDiscoveryPreferences.showsActivityKey)
    private var showsActivity = WordLyricsDiscoveryPreferences.showsActivityByDefault
    @AppStorage(PlayerAppearancePreferences.airPlayShowsOutputDeviceKey)
    private var airPlayShowsOutputDevice = PlayerAppearancePreferences.airPlayShowsOutputDeviceByDefault
    @AppStorage(PlayerAppearancePreferences.airPlayBluetoothGlyphKey)
    private var bluetoothGlyphRawValue = EQOutputDevice.BluetoothGlyphPreference.automatic.rawValue

    var body: some View {
        let layout = NowPlayingControlLayout.decode(storage)
        let output = showsOutput ? self.output : nil
        // 上方底栏的 AirPlay 键已换成当前设备图标时，状态行只保留设备名，避免上下叠两个重复图标。
        let hidesDuplicateOutputSymbol = airPlayShowsOutputDevice
            && layout.bar.contains(.airPlay)
            && player.castingRenderer == nil
            && output.map { $0.symbol != "airplayaudio" } == true
        let showsSleep = showsSleepTimer && player.isSleepTimerActive
        let activity = showsActivity ? PlayerActivityStore.shared.status(for: player.currentSong?.id) : nil
        let items = layout.statusItems.filter { item in
            guard SongRowPreferences.shared.showsPlayerStatusItem(item, in: layout) else { return false }
            switch item {
            case .source: return source != nil
            case .output: return output != nil
            case .sleepTimer: return showsSleep
            case .activity: return activity != nil
            }
        }
        PlayerStatusItemsRow(items: items) { item in
            switch item {
            case .source:
                if let source {
                    Label(source.name, systemImage: source.iconName)
                        .labelStyle(.titleAndIcon)
                }
            case .output:
                if let output {
                    if hidesDuplicateOutputSymbol {
                        Text(verbatim: output.name)
                    } else {
                        Label(output.name, systemImage: output.symbol)
                            .labelStyle(.titleAndIcon)
                    }
                }
            case .sleepTimer:
                sleepLabel.fixedSize().layoutPriority(1)
            case .activity:
                if let activity {
                    PlayerActivityStatusView(status: activity)
                }
            }
        }
        .foregroundStyle(tint)
        .accessibilityElement(children: .combine)
        .pmAnimation(.control, value: output)
        .pmAnimation(.control, value: showsSleep)
        .pmAnimation(.trackChange, value: source)
        #if DEBUG
        .task {
            guard let minutes = Self.debugSleepMinutes, !player.isSleepTimerActive else { return }
            player.scheduleSleep(minutes: minutes)
        }
        #endif
    }

    private var sleepLabel: some View {
        HStack(spacing: 3) {
            Image(systemName: "moon.zzz.fill")
                .imageScale(.small)
                .accessibilityLabel(Text("sleep_timer_active"))
            if let end = player.sleepTimerEndDate {
                TimelineView(.animation(minimumInterval: 1, paused: !(surfaceIsAwake && isRenderingSceneActive))) { context in
                    Text(verbatim: max(0, end.timeIntervalSince(context.date)).formattedDuration)
                }
            } else {
                Text(verbatim: sleepModeText)
            }
        }
    }

    private var sleepModeText: String {
        if player.sleepStopAfterChapter != nil {
            return String(localized: "sleep_at_chapter_end")
        }
        if player.sleepStopAfterBook != nil {
            return String(localized: "sleep_at_book_end")
        }
        return String(localized: "Stop After Current Song")
    }

    /// 投放时写投放的那台;否则是音频会话现在的出口,手机自己的扬声器不写。
    private var output: Output? {
        if let renderer = player.castingRenderer {
            return Output(symbol: "hifispeaker", name: renderer.friendlyName)
        }
        guard let device = NowPlayingOutputDevice.current(player),
              let symbol = device.playerSymbolName(
                bluetoothPreference: PlayerAppearancePreferences.airPlayBluetoothGlyph(rawValue: bluetoothGlyphRawValue)
              ) else { return nil }
        let name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return Output(symbol: symbol, name: name)
    }
}

/// 播放页上用的「声音此刻从哪台设备出来」:隔空播放键的图标与底部状态行都读这里。
enum NowPlayingOutputDevice {
    #if DEBUG
    /// 取证用:模拟器没有耳机,`PRIMUSE_DEBUG_STATUS_OUTPUT=<设备名>` 冒充连着这台蓝牙设备,
    /// 写成 `airplay:<设备名>` 冒充隔空播放到这台。
    private static let debugDevice: EQOutputDevice? = {
        guard let raw = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_STATUS_OUTPUT"], !raw.isEmpty else { return nil }
        if raw.hasPrefix("airplay:") {
            let name = String(raw.dropFirst("airplay:".count))
            return EQOutputDevice(id: raw, name: name, kind: .airPlay)
        }
        return EQOutputDevice(id: raw, name: raw, kind: .bluetooth)
    }()
    #endif

    @MainActor
    static func current(_ player: AudioPlayerService) -> EQOutputDevice? {
        #if DEBUG
        if let debugDevice { return debugDevice }
        #endif
        return player.equalizerService.currentOutputDevice
    }
}
