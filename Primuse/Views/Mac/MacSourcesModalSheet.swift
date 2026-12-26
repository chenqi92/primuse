#if os(macOS)
import SwiftUI

/// macOS 音乐源弹框统一外壳：顶部标题与关闭键、内部导航栈与底部完成按钮。
struct MacSourcesModalSheet<Content: View>: View {
    let title: Text
    var subtitle: Text? = nil
    var systemImage: String? = nil
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title, subtitle: subtitle, systemImage: systemImage, onClose: onClose)
            NavigationStack { content() }
            MacSheetFooter { Button("done", action: onClose).buttonStyle(.macSheetPrimary) }
        }
        .background(PMColor.bg)
    }
}
#endif
