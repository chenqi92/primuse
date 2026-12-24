#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 「设置 › 外观 › 首页」右上角的方案切换菜单:只列「默认首页」和用户起了名字的各套方案,点一下就换过去。
///
/// 新建、改名、复制、删除方案,以及每套方案自己的设置都在旁边的「自定义」面板里(`HomeLayoutSchemeSettingsSheet`),
/// 不和切换挤在一个菜单里。纯值与绑定输入,不读取必需的环境对象,满足 toolbar-environment 关卡。
struct HomeFreeformSchemeMenuButton: View {
    @Binding var workspaceRawValue: String
    @State private var menuChange = DeferredMenuChange()

    private var workspace: HomeFreeformWorkspace {
        HomeFreeformWorkspace.decode(workspaceRawValue)
    }

    var body: some View {
        let current = workspace
        let activeTitle = current.activeFreeformScheme?.name ?? HomeFreeformText.string("home_freeform_mode_classic")
        Menu {
            Picker(
                HomeFreeformText.string("home_freeform_schemes_header"),
                selection: Binding(
                    get: { current.activeMode },
                    set: { mode in select(mode) }
                )
            ) {
                Label(HomeFreeformText.string("home_freeform_mode_classic"), systemImage: "house")
                    .tag(HomeLayoutModeSelection.classic)
                    .accessibilityIdentifier("home.freeform.menu.classic")
                ForEach(current.schemes) { scheme in
                    Label(scheme.name, systemImage: "square.grid.2x2")
                        .tag(HomeLayoutModeSelection.freeform(schemeID: scheme.id))
                }
            }
            .pickerStyle(.inline)
        } label: {
            #if os(iOS)
            HStack(spacing: 4) {
                Image(systemName: current.isFreeformActive ? "square.grid.2x2.fill" : "house")
                    .font(.caption.weight(.semibold))
                Text(activeTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: 96)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.08), in: Capsule())
            #else
            Label(activeTitle, systemImage: current.isFreeformActive ? "square.grid.2x2.fill" : "house")
            #endif
        }
        .accessibilityIdentifier("interfaceEditor.home.layoutSwitcher")
    }

    /// 换方案会把整张首页（和它顶栏上这颗菜单所在的页面）换掉，iPhone、iPad 上等菜单收起来再换。
    /// Mac 的菜单先关好才送来选择，不用等。
    func select(_ mode: HomeLayoutModeSelection) {
        #if os(iOS)
        menuChange.run { store(mode) }
        #else
        store(mode)
        #endif
    }

    private func store(_ mode: HomeLayoutModeSelection) {
        var next = HomeFreeformWorkspace.decode(workspaceRawValue)
        next.select(mode)
        let encoded = next.encoded()
        guard encoded != workspaceRawValue else { return }
        workspaceRawValue = encoded
    }
}

extension HomeFreeformWorkspace {
    /// 切到默认首页或某套方案。
    mutating func select(_ mode: HomeLayoutModeSelection) {
        switch mode {
        case .classic: selectClassic()
        case .freeform(let id): selectScheme(id: id)
        }
    }

    /// 新方案的默认名字:第一套叫「自由排版」,之后「自由排版 2」「自由排版 3」…… 跳过已经用掉的名字。
    func nextSchemeName() -> String {
        let base = HomeFreeformText.string("home_freeform_default_scheme_name")
        let taken = Set(schemes.map(\.name))
        guard taken.contains(base) || !schemes.isEmpty else { return base }
        var number = max(schemes.count + 1, 2)
        while taken.contains("\(base) \(number)") {
            number += 1
        }
        return "\(base) \(number)"
    }
}
#endif
