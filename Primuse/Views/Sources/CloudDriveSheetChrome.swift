#if os(macOS)
import SwiftUI

/// 网盘连接页与网盘管理页共用的 Mac 弹框外壳：56pt 标题区（可带图标）、内容、56pt 底栏。
/// 不用 NavigationStack 的原生标题栏，那个跟整套自定义弹框对不上。
struct CloudDriveSheetChrome<Leading: View, Content: View, Actions: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                leading()
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(PMColor.textFaint)
                            .lineLimit(1)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 56)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            HStack(spacing: 8) {
                Spacer()
                actions()
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PMColor.bg)
    }
}

extension CloudDriveSheetChrome where Leading == EmptyView {
    init(
        title: String,
        subtitle: String,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.init(title: title, subtitle: subtitle, leading: { EmptyView() }, content: content, actions: actions)
    }
}

/// 外壳底栏上的按钮：取消是玻璃底，主操作是强调色底。
struct CloudDriveSheetButton: View {
    let title: LocalizedStringKey
    var prominentTint: Color?
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: prominentTint == nil ? .medium : .semibold))
            .foregroundStyle(prominentTint == nil ? PMColor.text : Color.white)
            .padding(.horizontal, 16)
            .frame(height: 30)
            .background(prominentTint ?? PMColor.glassBtn, in: .rect(cornerRadius: 7))
    }
}
#endif
