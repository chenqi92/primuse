import Foundation
import PrimuseKit

/// 一个源的新凭据落盘、`SourceManager.credentialsDidChange` 收尾时要做的事:飞牛网关的会话作废,
/// 并把这个源在 iCloud 凭据包里的那一项推上去(见 `SourceCredentialBundlePusher`)。
/// 新密码、令牌、client 凭据、粘贴 refresh token、扫码登录和重新授权都走这一个收口点;
/// 令牌刷新(`CloudTokenManager.refreshDeduped`)不经过这里,由它自己窄更新凭据包。
enum SourceCredentialCommitEffects {
    static func didCommit(sourceID: String) {
        FnConnectGatewayCredentialStore.invalidateSession(forSourceID: sourceID)
        SourceLoginSessionStore.removePersistedSessions(forSourceID: sourceID)
        Task { await SourceLoginSessionStore.shared.forgetSource(sourceID) }
        SourceCredentialBundlePusher.shared.schedule(sourceID: sourceID)
        NotificationCenter.default.post(name: .primuseSourceCredentialsDidCommit, object: nil, userInfo: ["sourceID": sourceID])
    }
}

extension Notification.Name {
    /// 一个源的新凭据已经落盘。userInfo: ["sourceID": String]
    static let primuseSourceCredentialsDidCommit = Notification.Name("primuse.sourceCredentialsDidCommit")
}
