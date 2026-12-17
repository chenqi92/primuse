import UIKit

/// SwiftUI 只在辅助功能(或自动化)开着时才建无障碍树;单元测试宿主里它默认关着,树里一个元素也没有,
/// 按标识找控件的测试就找不到(控件其实在,用户的辅助功能开着时能点到)。
/// 测试用 `makeWindow` 取窗口(同时打开无障碍树),结束时用 `tearDown` 收窗口并还原。
@MainActor
enum AccessibilityTreeForTests {
    private typealias Setter = @convention(c) (Bool) -> Void
    private static var setters: [Setter] = []

    static func makeWindow(in scene: UIWindowScene) -> UIWindow {
        if setters.isEmpty, let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) {
            let names: [String] = ["_AXSSetAutomationEnabled", "_AXSApplicationAccessibilitySetEnabled"]
            for name in names {
                if let symbol = dlsym(library, name) { setters.append(unsafeBitCast(symbol, to: Setter.self)) }
            }
            setters.forEach { $0(true) }
        }
        return UIWindow(windowScene: scene)
    }

    static func first(in root: NSObject, matching match: (NSObject) -> Bool) -> NSObject? {
        var visited = Set<ObjectIdentifier>()
        func visit(_ node: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            if match(node) { return node }
            let count = node.accessibilityElementCount()
            if (1..<2_000).contains(count) {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject,
                       let result = visit(child) { return result }
                }
            }
            if let view = node as? UIView {
                for child in view.subviews where !child.isHidden {
                    if let result = visit(child) { return result }
                }
            }
            return nil
        }
        return visit(root)
    }

    static func tearDown(_ window: UIWindow) {
        window.isHidden = true
        setters.forEach { $0(false) }
        setters = []
    }
}
