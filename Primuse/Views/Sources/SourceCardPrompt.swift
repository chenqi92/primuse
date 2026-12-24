import PrimuseKit
import SwiftUI

/// 音乐源卡片上要用户点头的事。停止下载的确认在 `SourceOfflineDownloadFlow` 里。
enum SourceCardPrompt: Equatable {
    /// 删除会同步到其他设备的源。那边很可能正用着它:另一台设备加的源,在这台没扫描过的设备上看着是空的,
    /// 顺手删掉,那台设备的歌也跟着没了。
    case removeEverywhere(sourceID: String)

    var sourceID: String {
        switch self {
        case .removeEverywhere(let id): id
        }
    }
}

extension View {
    func sourceCardPrompt(
        _ prompt: Binding<SourceCardPrompt?>, source: MusicSource,
        remove: @escaping () -> Void, disable: @escaping () -> Void
    ) -> some View {
        let shown = prompt.wrappedValue?.sourceID == source.id ? prompt.wrappedValue : nil
        return confirmationDialog(
            "source_remove_confirm_title",
            isPresented: Binding(
                get: { prompt.wrappedValue?.sourceID == source.id },
                set: { if !$0 { prompt.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: shown
        ) { shown in
            switch shown {
            case .removeEverywhere:
                Button("source_remove_everywhere_action", role: .destructive, action: remove)
                if source.isEnabled {
                    Button("source_disable_on_this_device", action: disable)
                }
            }
            Button("cancel", role: .cancel) {}
        } message: { shown in
            switch shown {
            case .removeEverywhere: Text("source_remove_synced_confirm_message")
            }
        }
    }
}
