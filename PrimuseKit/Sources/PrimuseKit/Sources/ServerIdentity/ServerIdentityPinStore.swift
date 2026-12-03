import Foundation

/// 本机记住的服务器身份与「不是之前那台」的记录。按源 id 存，只在本机：
/// 不进源的 JSON、不进 iCloud 键值同步，也不随扫码直传带走。
///
/// 体量与源的个数同阶（每个源一个钉、至多 `maximumNoticesPerSource` 条记录），
/// 整份放在 `UserDefaults` 的一个键里。读写都在锁里，任何线程都能调。
/// 内容变了就发 `didChangeNotification`，界面据此刷新。
public final class ServerIdentityPinStore: @unchecked Sendable {
    public static let shared = ServerIdentityPinStore()
    public static let didChangeNotification = Notification.Name("primuse.serverIdentity.didChange")
    /// `didChangeNotification` 的 userInfo 里放变动的源 id。
    public static let sourceIDUserInfoKey = "sourceID"

    static let defaultsKey = "primuse.server-identity.v1"

    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private var cached: ServerIdentityStoreSnapshot?

    public init(defaults: UserDefaults = .standard, notificationCenter: NotificationCenter = .default) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
    }

    public func pin(for sourceID: String) -> ServerIdentityPin? {
        withSnapshot { $0.pins[sourceID] }
    }

    /// 还要提示的记录（用户选过「保持不连接」的不算），最近的在前。
    public func visibleNotices(for sourceID: String) -> [ServerIdentityNotice] {
        withSnapshot { snapshot in
            snapshot.notices
                .filter { $0.sourceID == sourceID && ServerIdentityPinPolicy.shouldSurface($0) }
                .sorted { $0.lastDetectedAt > $1.lastDetectedAt }
        }
    }

    public func allVisibleNotices() -> [ServerIdentityNotice] {
        withSnapshot { snapshot in
            snapshot.notices
                .filter(ServerIdentityPinPolicy.shouldSurface)
                .sorted { $0.lastDetectedAt > $1.lastDetectedAt }
        }
    }

    /// 登录成功后学到一个身份。按 `ServerIdentityPinPolicy.pinAfterLearning` 决定换不换；
    /// 换了的话，读到的正是新身份的那些记录随之作废。返回钉有没有变。
    @discardableResult
    public func learn(_ learned: ServerIdentityPin, for sourceID: String) -> Bool {
        let changed = mutate { snapshot in
            guard let replacement = ServerIdentityPinPolicy.pinAfterLearning(
                existing: snapshot.pins[sourceID],
                learned: learned
            ) else { return false }
            snapshot.pins[sourceID] = replacement
            snapshot.notices.removeAll {
                $0.sourceID == sourceID && $0.observedIdentity == replacement.identity
            }
            return true
        }
        if changed { post(sourceID) }
        return changed
    }

    /// 记一次对不上。同一个地址又碰到同一个身份时只更新时间，保留用户的选择。
    public func recordMismatch(
        sourceID: String,
        address: String,
        family: String,
        observed: String?,
        pinned: String,
        at date: Date = Date()
    ) {
        let changed = mutate { snapshot in
            if let index = snapshot.notices.firstIndex(where: {
                $0.sourceID == sourceID && ServerIdentityPinPolicy.isSameEncounter($0, address: address, observed: observed)
            }) {
                let wasVisible = ServerIdentityPinPolicy.shouldSurface(snapshot.notices[index])
                snapshot.notices[index].lastDetectedAt = date
                snapshot.notices[index].pinnedIdentity = pinned
                return wasVisible
            }
            snapshot.notices.append(ServerIdentityNotice(
                sourceID: sourceID,
                address: address,
                family: family,
                observedIdentity: observed,
                pinnedIdentity: pinned,
                firstDetectedAt: date,
                lastDetectedAt: date
            ))
            let mine = snapshot.notices.enumerated()
                .filter { $0.element.sourceID == sourceID }
                .sorted { $0.element.lastDetectedAt > $1.element.lastDetectedAt }
            if mine.count > ServerIdentityPinPolicy.maximumNoticesPerSource {
                let dropped = Set(mine.dropFirst(ServerIdentityPinPolicy.maximumNoticesPerSource).map(\.offset))
                snapshot.notices = snapshot.notices.enumerated()
                    .filter { !dropped.contains($0.offset) }
                    .map(\.element)
            }
            return true
        }
        if changed { post(sourceID) }
    }

    /// 这个地址上又是之前那台了：它的记录不再需要。
    public func clearNotices(sourceID: String, address: String) {
        let changed = mutate { snapshot in
            let before = snapshot.notices.count
            snapshot.notices.removeAll { $0.sourceID == sourceID && $0.address == address }
            return snapshot.notices.count != before
        }
        if changed { post(sourceID) }
    }

    /// 「信任这台服务器」：改钉成这次读到的身份。读不到身份时去掉钉，下次登录成功再学。
    public func trust(_ notice: ServerIdentityNotice, at date: Date = Date()) {
        mutate { snapshot in
            if let observed = notice.observedIdentity {
                snapshot.pins[notice.sourceID] = ServerIdentityPin(
                    family: notice.family,
                    identity: observed,
                    strength: .userConfirmed,
                    learnedAt: date,
                    learnedAddress: notice.address
                )
            } else {
                snapshot.pins[notice.sourceID] = nil
            }
            snapshot.notices.removeAll { $0.sourceID == notice.sourceID && $0.address == notice.address }
            snapshot.notices.removeAll {
                $0.sourceID == notice.sourceID && notice.observedIdentity != nil
                    && $0.observedIdentity == notice.observedIdentity
            }
            return true
        }
        post(notice.sourceID)
    }

    /// 「保持不连接」：不再提示这一条，照旧不连。
    public func keepNotConnecting(_ notice: ServerIdentityNotice) {
        let changed = mutate { snapshot in
            guard let index = snapshot.notices.firstIndex(where: { $0.id == notice.id }) else { return false }
            snapshot.notices[index].keepsNotConnecting = true
            return true
        }
        if changed { post(notice.sourceID) }
    }

    /// 源删掉了：它的钉和记录一起删。
    public func removeAll(for sourceID: String) {
        let changed = mutate { snapshot in
            let hadPin = snapshot.pins.removeValue(forKey: sourceID) != nil
            let before = snapshot.notices.count
            snapshot.notices.removeAll { $0.sourceID == sourceID }
            return hadPin || snapshot.notices.count != before
        }
        if changed { post(sourceID) }
    }

    // MARK: - 存取

    private func withSnapshot<T>(_ body: (ServerIdentityStoreSnapshot) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(loadLocked())
    }

    @discardableResult
    private func mutate(_ body: (inout ServerIdentityStoreSnapshot) -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = loadLocked()
        guard body(&snapshot) else { return false }
        cached = snapshot
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        return true
    }

    private func loadLocked() -> ServerIdentityStoreSnapshot {
        if let cached { return cached }
        let snapshot = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(ServerIdentityStoreSnapshot.self, from: $0) }
            ?? ServerIdentityStoreSnapshot()
        cached = snapshot
        return snapshot
    }

    private func post(_ sourceID: String) {
        notificationCenter.post(
            name: Self.didChangeNotification,
            object: self,
            userInfo: [Self.sourceIDUserInfoKey: sourceID]
        )
    }
}
