import PrimuseKit
import SwiftUI

/// 音乐源卡片上要用户点头的两件事。
enum SourceCardPrompt: Equatable {
    /// 停下正在进行的整源缓存(#313)。
    case stopCaching(sourceID: String)
    /// 删除会同步到其他设备的源。那边很可能正用着它:另一台设备加的源,在这台没扫描过的设备上看着是空的,
    /// 顺手删掉,那台设备的歌也跟着没了。
    case removeEverywhere(sourceID: String)

    var sourceID: String {
        switch self {
        case .stopCaching(let id), .removeEverywhere(let id): id
        }
    }
}

extension View {
    func sourceCardPrompt(
        _ prompt: Binding<SourceCardPrompt?>, source: MusicSource,
        stopCaching: @escaping () -> Void, remove: @escaping () -> Void, disable: @escaping () -> Void
    ) -> some View {
        let shown = prompt.wrappedValue?.sourceID == source.id ? prompt.wrappedValue : nil
        // 停止缓存只在缓存进行中才弹;其余时候(包括收起的动画里)都用删除那句。
        let title = shown == .stopCaching(sourceID: source.id)
            ? String(format: String(localized: "source_cache_stop_title_format"), source.name)
            : String(localized: "source_remove_confirm_title")
        return confirmationDialog(
            title,
            isPresented: Binding(
                get: { prompt.wrappedValue?.sourceID == source.id },
                set: { if !$0 { prompt.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: shown
        ) { shown in
            switch shown {
            case .stopCaching:
                Button("source_cache_stop_action", role: .destructive, action: stopCaching)
            case .removeEverywhere:
                Button("source_remove_everywhere_action", role: .destructive, action: remove)
                if source.isEnabled {
                    Button("source_disable_on_this_device", action: disable)
                }
            }
            Button("cancel", role: .cancel) {}
        } message: { shown in
            switch shown {
            case .stopCaching: Text("source_cache_stop_message")
            case .removeEverywhere: Text("source_remove_synced_confirm_message")
            }
        }
    }
}
