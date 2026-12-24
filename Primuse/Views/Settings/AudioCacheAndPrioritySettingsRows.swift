import SwiftUI
import PrimuseKit

/// 「存储与缓存」页中的队列预热首数、播放优先调度与整轨内存缓冲控制行。
struct IOSAudioCacheAndPriorityRows: View {
    @Bindable var settings: PlaybackSettingsStore
    @State private var resourcePriority = PlaybackResourcePriorityController.shared

    private var priorityBinding: Binding<Bool> {
        Binding(
            snapshot: resourcePriority.playbackPriorityEnabled,
            set: { resourcePriority.setPlaybackPriorityEnabled($0) }
        )
    }

    private var memoryBinding: Binding<Bool> {
        Binding(
            snapshot: resourcePriority.memoryPlaybackEnabled,
            set: { resourcePriority.setMemoryPlaybackEnabled($0) }
        )
    }

    var body: some View {
        if settings.audioCacheEnabled {
            Picker(selection: $settings.prewarmQueueCount) {
                ForEach(0...8, id: \.self) { count in
                    Text(verbatim: "\(count)").tag(count)
                }
            } label: {
                SettingsInfoLabel("Prewarm queue head") {
                    Text("prewarm_queue_head_info")
                }
            }
            .settingsAnchor("playback.prewarmQueue")
        }

        Toggle(isOn: priorityBinding) {
            SettingsInfoLabel("playback_priority_mode_title") {
                Text("playback_priority_mode_info")
            }
        }
        .settingsAnchor("playback.priorityMode")

        Toggle(isOn: memoryBinding) {
            SettingsInfoLabel("memory_playback_buffer_title") {
                Text("memory_playback_buffer_info")
            }
        }
        .settingsAnchor("playback.memoryBuffer")
    }
}

#if os(macOS)
/// macOS 设置 › 播放「缓存」分组中的播放优先调度与整轨内存缓冲控制行。
struct MacAudioPrioritySettingsRows: View {
    @State private var resourcePriority = PlaybackResourcePriorityController.shared

    private var priorityBinding: Binding<Bool> {
        Binding(
            snapshot: resourcePriority.playbackPriorityEnabled,
            set: { resourcePriority.setPlaybackPriorityEnabled($0) }
        )
    }

    private var memoryBinding: Binding<Bool> {
        Binding(
            snapshot: resourcePriority.memoryPlaybackEnabled,
            set: { resourcePriority.setMemoryPlaybackEnabled($0) }
        )
    }

    var body: some View {
        MacSTRow(
            String(localized: "playback_priority_mode_title"),
            help: String(localized: "playback_priority_mode_info")
        ) {
            MacSTToggle(isOn: priorityBinding)
        }
        .settingsAnchor("playback.priorityMode")

        MacSTRow(
            String(localized: "memory_playback_buffer_title"),
            help: String(localized: "memory_playback_buffer_info")
        ) {
            MacSTToggle(isOn: memoryBinding)
        }
        .settingsAnchor("playback.memoryBuffer")
    }
}
#endif
