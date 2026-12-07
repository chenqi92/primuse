import AppKit
import XCTest

/// SwiftUI 在 macOS 上只有系统里有辅助功能客户端(旁白、辅助功能检查器、窗口管理这类工具)在工作时,
/// 才给宿主视图生成可访问性元素。没有客户端的测试会话(例如经 SSH 跑测试的编译机)里一个也没有:
/// 页面照样画出来,但按可访问性元素找标识、文字、按钮的检查无从判断,那里跳过而不是报失败。
extension XCTestCase {
    @MainActor
    func skipUnlessSwiftUIAccessibilityIsAvailable(in host: NSView, timeout: Duration = .seconds(2)) async throws {
        let deadline = ContinuousClock.now + timeout
        repeat {
            host.layoutSubtreeIfNeeded()
            if Self.hasSwiftUIAccessibilityElements(in: host) { return }
            await Task.yield()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        } while ContinuousClock.now < deadline
        throw XCTSkip("SwiftUI accessibility elements are not generated in this session (no assistive client is running), so this accessibility-based check cannot run here.")
    }

    /// 宿主视图之下有没有 SwiftUI 生成的可访问性元素(它们不是 NSView,只从可访问性子节点里走得到)。
    @MainActor
    private static func hasSwiftUIAccessibilityElements(in root: NSView) -> Bool {
        var pending: [NSObject] = [root]
        var visited = Set<ObjectIdentifier>()
        while let object = pending.popLast() {
            guard visited.insert(ObjectIdentifier(object)).inserted else { continue }
            if !(object is NSView), String(reflecting: type(of: object)).contains("SwiftUI") { return true }
            if let children = (object as? NSAccessibilityProtocol)?.accessibilityChildren() as? [NSObject] {
                pending += children
            }
            if let view = object as? NSView { pending += view.subviews }
        }
        return false
    }
}
