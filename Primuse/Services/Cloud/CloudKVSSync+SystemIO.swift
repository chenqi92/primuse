import Foundation
import PrimuseKit

final class CloudKeyValueMemoryStore: CloudKeyValueStore {
    var dictionaryRepresentation: [String: Any] = [:]
    func object(forKey key: String) -> Any? { dictionaryRepresentation[key] }
    func set(_ value: Any?, forKey key: String) { dictionaryRepresentation[key] = value }
    func removeObject(forKey key: String) { dictionaryRepresentation.removeValue(forKey: key) }
    func double(forKey key: String) -> Double { (dictionaryRepresentation[key] as? NSNumber)?.doubleValue ?? 0 }
    func string(forKey key: String) -> String? { dictionaryRepresentation[key] as? String }
    @discardableResult func synchronize() -> Bool { true }
}

/// 通知可能早于 actor 处理到达，先使旧账号／初次下载前排队的写入失效。
final class CloudKVSAccountEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func current() -> Int { lock.withLock { value } }
    func advance() -> Int { lock.withLock { value += 1; return value } }
    func performIfCurrent(_ expected: Int, _ body: () -> Void) -> Bool {
        lock.withLock {
            guard value == expected else { return false }
            body()
            return true
        }
    }
}

/// 启动时复制初始镜像后，系统 KVS 的后续访问集中在这个 actor。
/// 不跨隔离域传递 non-Sendable 系统对象，只传属性列表 Data。
actor CloudKeyValueStoreIO {
    typealias Policy = CloudKVSReconciliationPolicy
    struct Snapshot: Sendable {
        let data: Data
        let epoch: Int
    }

    enum WriteOutcome: Sendable {
        case written(epoch: Int)
        case rejectedByNewerRemote(Snapshot)
        case staleEpoch
    }

    private let makeStore: @Sendable () -> any CloudKeyValueStore
    private let notify: @Sendable (Snapshot, [String], Policy.ExternalChangeReason) async -> Void
    private var store: (any CloudKeyValueStore)?
    private let epoch = CloudKVSAccountEpoch()
    private nonisolated(unsafe) var observerToken: NSObjectProtocol?

    init(
        makeStore: @escaping @Sendable () -> any CloudKeyValueStore,
        notify: @escaping @Sendable (Snapshot, [String], Policy.ExternalChangeReason) async -> Void
    ) {
        self.makeStore = makeStore
        self.notify = notify
    }

    deinit {
        if let observerToken { NotificationCenter.default.removeObserver(observerToken) }
    }

    private func storage() -> any CloudKeyValueStore {
        if let store { return store }
        let store = makeStore()
        self.store = store
        return store
    }

    func start() throws -> Snapshot {
        let store = storage()
        observerToken = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store, queue: nil
        ) { [weak self, epoch] note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            let reason = Policy.ExternalChangeReason(
                rawChangeReason: note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
            )
            if Policy.appliesRemoteUnconditionally(reason) { _ = epoch.advance() }
            Task { await self?.didChange(keys: keys, reason: reason) }
        }
        store.synchronize()
        return try snapshot()
    }

    func snapshot() throws -> Snapshot {
        let snapshotEpoch = epoch.current()
        return Snapshot(
            data: try PropertyListSerialization.data(
                fromPropertyList: storage().dictionaryRepresentation, format: .binary, options: 0
            ),
            epoch: snapshotEpoch
        )
    }

    private func didChange(keys: [String], reason: Policy.ExternalChangeReason) async {
        guard let snapshot = try? snapshot() else { return }
        await notify(snapshot, keys, reason)
    }

    func write(key: String, data: Data?, version: Policy.Version, expectedEpoch: Int) throws -> WriteOutcome {
        guard expectedEpoch == epoch.current() else { return .staleEpoch }
        let store = storage()
        let remote = Policy.Version(
            revision: store.double(forKey: key + "__updatedAt"),
            writer: store.string(forKey: key + "__writerID") ?? ""
        )
        // 排队期间另一个设备可能已经写了更新值，不能用旧快照把它覆盖。
        guard !Policy.isNewer(remote, than: version) else {
            return .rejectedByNewerRemote(try snapshot())
        }
        let value: Any?
        if let data {
            let values = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any]
            value = values?.first
        } else {
            value = nil
        }
        if remote == version {
            let existing = store.object(forKey: key)
            if existing == nil && value == nil { return .written(epoch: expectedEpoch) }
            if let existing = existing as? NSObject, let value, existing.isEqual(value) {
                return .written(epoch: expectedEpoch)
            }
        }
        // Keep the epoch guard atomic across all 3 sibling keys so an account
        // switch notification can never interleave mid-write.
        let committed = epoch.performIfCurrent(expectedEpoch) {
            if let value {
                store.set(value, forKey: key)
            } else {
                store.removeObject(forKey: key)
            }
            store.set(version.revision, forKey: key + "__updatedAt")
            store.set(version.writer, forKey: key + "__writerID")
        }
        return committed ? .written(epoch: expectedEpoch) : .staleEpoch
    }

    func removeKeys(_ keys: [String], expectedEpoch: Int) {
        let store = storage()
        _ = epoch.performIfCurrent(expectedEpoch) {
            for key in keys { store.removeObject(forKey: key) }
        }
    }
}
