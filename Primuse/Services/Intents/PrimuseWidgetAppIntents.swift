import AppIntents
import Foundation
import PrimuseKit

/// 桌面与锁屏小组件专用的播控 App Intents。
///
/// 与 `PrimuseAppIntents.swift` 里共享给控制中心、快捷指令和 Siri 的 intent 分离：
/// - 这里全部标记 `isDiscoverable = false`，不污染「快捷指令」App 动作列表。
/// - `perform()` 受「小组件可点击交互」开关门控，避免旧快照上的按钮在关掉开关后仍触发播放操作。
/// - 控制中心 (`PrimuseControlWidgets.swift`) 与快捷指令继续使用不带小组件门控的共享 intent。

/// 带着要变成的状态, 不是「切换」: 小组件画的是上一次的快照, 旧快照上的「播放」不能变成暂停。
struct PrimuseWidgetSetPlayingIntent: AudioPlaybackIntent, SetValueIntent {
    static let title: LocalizedStringResource = "Set Playing"
    static let description = IntentDescription("Start or pause Primuse playback.")
    static let isDiscoverable = false

    @Parameter(title: "Playing")
    var value: Bool

    init() {}
    init(value: Bool) { self.value = value }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        await performSetPlayingFromIntent(value)
        return .result()
    }
}

struct PrimuseWidgetNextIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next Track"
    static let description = IntentDescription("Skip to the next track in Primuse.")
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        await performRestoringPlaybackSession { await PrimuseIntentBridge.shared.next("PrimuseWidgetNextIntent") }
        return .result()
    }
}

struct PrimuseWidgetPreviousIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Previous Track"
    static let description = IntentDescription("Go back to the previous track in Primuse.")
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        await performRestoringPlaybackSession { await PrimuseIntentBridge.shared.previous("PrimuseWidgetPreviousIntent") }
        return .result()
    }
}

struct PrimuseWidgetSkipBackwardIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Skip Back"
    static let description = IntentDescription("Go back a few seconds in the book playing in Primuse.")
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        await performRestoringPlaybackSession { PrimuseIntentBridge.shared.skipBackward() }
        return .result()
    }
}

struct PrimuseWidgetSkipForwardIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Skip Forward"
    static let description = IntentDescription("Go forward a few seconds in the book playing in Primuse.")
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        await performRestoringPlaybackSession { PrimuseIntentBridge.shared.skipForward() }
        return .result()
    }
}

struct PrimuseWidgetSetLikedIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "intent_set_liked_title"
    static let description = IntentDescription("intent_set_liked_description")
    static let isDiscoverable = false

    @Parameter(title: "intent_set_liked_parameter")
    var value: Bool

    init() {}
    init(value: Bool) { self.value = value }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        await PrimuseIntentBridge.shared.setLiked(value)
        return .result()
    }
}

struct PrimuseWidgetShuffleAllIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Shuffle Library"
    static let description = IntentDescription("Shuffle the entire library and start playing.")
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        await PrimuseIntentBridge.shared.shuffleLibrary()
        return .result()
    }
}

struct PrimuseWidgetSetRepeatModeIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Set Repeat Mode"
    static let description = IntentDescription("Change the Primuse repeat mode.")
    static let isDiscoverable = false

    @Parameter(title: "Mode")
    var mode: PrimuseIntentRepeatMode

    init() {}
    init(mode: PrimuseIntentRepeatMode) { self.mode = mode }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard WidgetSettings.clickableInteractionEnabled() else { return .result() }
        PrimuseIntentBridge.shared.setRepeatMode(mode.playerValue)
        return .result()
    }
}
