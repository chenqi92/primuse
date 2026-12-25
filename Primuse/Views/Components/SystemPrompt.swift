import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 从菜单里、弹出层里都弹得出来的系统提示框。SwiftUI 的 `.alert` 要挂在某个视图上:长按菜单、工具栏菜单里的动作没有
/// 自己的视图可挂,挂在根视图上的又盖不住弹出层。
@MainActor
enum SystemPrompt {
    struct Action {
        enum Role {
            case normal
            case destructive
            case cancel
        }

        let title: String
        var role: Role = .normal
        var perform: @MainActor () -> Void = {}
    }

    /// 按给的先后摆(取消放最后)。返回 false:此刻没有能弹的地方,哪个动作都不会执行。
    @discardableResult
    static func present(title: String, message: String, actions: [Action]) -> Bool {
        #if os(iOS)
        guard let presenter = topMostViewController() else { return false }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        for action in actions {
            let style: UIAlertAction.Style = switch action.role {
            case .normal: .default
            case .destructive: .destructive
            case .cancel: .cancel
            }
            alert.addAction(UIAlertAction(title: action.title, style: style) { _ in
                Task { @MainActor in action.perform() }
            })
        }
        presenter.present(alert, animated: true)
        return true
        #elseif os(macOS)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        for action in actions {
            let button = alert.addButton(withTitle: action.title)
            if action.role == .cancel { button.keyEquivalent = "\u{1b}" }
            button.hasDestructiveAction = action.role == .destructive
        }
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            if actions.indices.contains(index) { actions[index].perform() }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { handle(response) }
            }
        } else {
            handle(alert.runModal())
        }
        return true
        #else
        return false
        #endif
    }

    #if os(iOS)
    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ordered = scenes.sorted { lhs, rhs in
            (lhs.activationState == .foregroundActive ? 0 : 1) < (rhs.activationState == .foregroundActive ? 0 : 1)
        }
        var window: UIWindow?
        for scene in ordered {
            if let candidate = scene.keyWindow ?? scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first {
                window = candidate
                break
            }
        }
        guard var top = window?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top.viewIfLoaded?.window == nil ? nil : top
    }
    #endif
}
