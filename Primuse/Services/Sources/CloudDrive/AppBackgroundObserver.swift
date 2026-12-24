import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// App 退到后台时叫一声,随持有者一起收掉。Mac 不会被系统挂起,不需要。
final class AppBackgroundObserver: @unchecked Sendable {
    private var token: NSObjectProtocol?

    init(_ action: @escaping @Sendable () -> Void) {
        #if canImport(UIKit)
        token = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { _ in action() }
        #endif
    }

    deinit {
        if let token { NotificationCenter.default.removeObserver(token) }
    }
}
