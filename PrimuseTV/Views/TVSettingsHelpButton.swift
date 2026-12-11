#if os(tvOS)
import SwiftUI

/// 设置行旁的圈问号:电视上没有气泡,按一下弹出整段说明。沉浸风格选择器里屏幕常亮那一项也用它。
struct TVSettingsHelpButton: View {
    let title: LocalizedStringKey
    let message: String
    @State private var isPresented: Bool

    init(title: LocalizedStringKey, message: String) {
        self.title = title
        self.message = message
        _isPresented = State(initialValue: Self.debugOpens(message))
    }

    /// 截图用:TV_SCREEN=settings 配 TV_SETTINGS_HELP=<说明的键>,进设置就弹出那一段说明。
    private static func debugOpens(_ message: String) -> Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["TV_SETTINGS_HELP"] == message
        #else
        false
        #endif
    }

    var body: some View {
        TVFocusButton(radius: 14, scale: 1.0, lift: 0) {
            isPresented = true
        } label: { focused in
            Image(systemName: "questionmark.circle")
                .font(.system(size: 24))
                .foregroundStyle(focused ? TVColor.text : TVColor.textMuted)
                .frame(width: 64, height: 64)
                .background(focused ? TVColor.surfaceStrong : .clear)
        }
        .accessibilityLabel(Text("settings_info_button"))
        .alert(title, isPresented: $isPresented) {
            Button("done", role: .cancel) {}
        } message: {
            Text(LocalizedStringKey(message))
        }
    }
}
#endif
