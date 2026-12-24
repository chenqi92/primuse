import Foundation
#if os(iOS) || os(tvOS)
import UIKit
#endif

/// 向系统要的一段后台时间(macOS 不挂起进程,不用要,这里什么都不做)。
///
/// 系统要求到期回调返回之前就交还,晚了直接结束进程(0x2182BAD2)。回调里再排一个主线程任务去交还不行:
/// 主线程正忙的时候轮不到它。这里在回调里当场交还;到期赶在拿到编号之前来的,拿到的那一刻交还。
@MainActor
final class BackgroundTimeAssertion {
    /// 向谁要、还给谁。测试换成记账的。
    struct System {
        var begin: @MainActor (_ name: String, _ expired: @escaping @MainActor @Sendable () -> Void) -> Int?
        var end: @MainActor (_ identifier: Int) -> Void

        @MainActor static var app: System {
            #if os(iOS) || os(tvOS)
            System { name, expired in
                let identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
                    MainActor.assumeIsolated { expired() }
                }
                return identifier == .invalid ? nil : identifier.rawValue
            } end: { identifier in
                UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: identifier))
            }
            #else
            System { _, _ in nil } end: { _ in }
            #endif
        }
    }

    private(set) var isExpired = false
    private var hasEnded = false
    private var identifier: Int?
    private let system: System
    private let onExpiration: @MainActor () -> Void

    /// - Parameter onExpiration: 到期时当场做的收尾(停下手上的活),做完就交还;要短,不等别的东西。
    init(_ name: String, system: System? = nil, onExpiration: @escaping @MainActor () -> Void = {}) {
        self.system = system ?? .app
        self.onExpiration = onExpiration
        // 回调一直拿着这个对象:申请的一方忘了它,到期也有人交还。
        let started = self.system.begin(name) { [self] in expire() }
        if hasEnded {
            if let started { self.system.end(started) }
        } else {
            identifier = started
        }
    }

    /// 用完了。多叫几次没关系。
    func end() {
        guard !hasEnded else { return }
        hasEnded = true
        if let identifier { system.end(identifier) }
        identifier = nil
    }

    private func expire() {
        guard !hasEnded else { return }
        isExpired = true
        onExpiration()
        end()
    }
}
