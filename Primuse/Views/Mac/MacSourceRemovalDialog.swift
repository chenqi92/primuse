#if os(macOS)
import PrimuseKit
import SwiftUI

extension View {
    /// 删除音乐源前的确认。会同步的源说明其他设备也会一起删,并给出「只在这台设备上禁用」。
    func macSourceRemovalDialog(
        _ source: Binding<MusicSource?>, store: SourcesStore,
        remove: @escaping (MusicSource) -> Void, disable: @escaping (MusicSource) -> Void
    ) -> some View {
        confirmationDialog(
            Text(source.wrappedValue.map(LocalImportService.isManagedSource) == true
                 ? LocalizedStringKey("source_remove_managed_confirm_title") : "source_remove_confirm_title"),
            isPresented: Binding(
                snapshot: source.wrappedValue != nil,
                set: { if !$0 { source.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: source.wrappedValue
        ) { shown in
            let everywhere = shown.type != .appleMusic && store.removalReachesOtherDevices(shown)
            Button(role: .destructive) {
                remove(shown)
                source.wrappedValue = nil
            } label: {
                if LocalImportService.isManagedSource(shown) {
                    Text("source_remove_managed_confirm_action")
                } else if everywhere {
                    Text("source_remove_everywhere_action")
                } else {
                    Text(verbatim: String(format: String(localized: "source_remove_named_format"), shown.name))
                }
            }
            if everywhere, shown.isEnabled {
                Button("source_disable_on_this_device") {
                    disable(shown)
                    source.wrappedValue = nil
                }
            }
            Button("cancel", role: .cancel) { source.wrappedValue = nil }
        } message: { shown in
            if LocalImportService.isManagedSource(shown) {
                Text("source_remove_managed_confirm_message")
            } else if shown.type == .appleMusic {
                Text("source_remove_apple_music_confirm_message")
            } else if store.removalReachesOtherDevices(shown) {
                Text("source_remove_synced_confirm_message")
            } else {
                Text("source_remove_confirm_message")
            }
        }
    }
}
#endif
