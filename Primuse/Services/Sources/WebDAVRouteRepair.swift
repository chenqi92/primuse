import Foundation
import PrimuseKit

/// 只为已保存的直连地址提供一次 /dav 候选。试连和写回之间允许用户继续编辑其他线路。
@MainActor
final class WebDAVRouteRepair {
    private weak var store: SourcesStore?
    private let sourceID: String
    private let username: String?
    private let authType: SourceAuthType
    private let revision: UInt64
    private let route: SourceConnectionCandidateKind
    private let original: SourceConnectionEndpoint
    private let corrected: SourceConnectionEndpoint
    nonisolated let pathPrefix: String

    /// 持久化同步通知各观察者。旧连接应从缓存中移除，但不能中断正在返回验证结果的请求。
    private(set) static var committingSourceID: String?

    init?(source: MusicSource, route: SourceConnectionCandidateKind?, store: SourcesStore?) {
        guard let store, source.type == .webdav,
              let route = route ?? (source.usesConnectionRoutes ? nil : source.connectionCandidates.first?.kind),
              let original = source.connectionCandidates.first(where: { $0.kind == route })?.endpoint,
              let trial = WebDAVPathPolicy.appendingDAV(to: source, route: route),
              let corrected = trial.connectionCandidates.first(where: { $0.kind == route })?.endpoint,
              let pathPrefix = corrected.pathPrefix,
              let revision = MusicSourceSecurityRevision.revision(for: source.id) else { return nil }
        self.store = store
        sourceID = source.id
        username = source.username
        authType = source.authType
        self.revision = revision
        self.route = route
        self.original = original
        self.corrected = corrected
        self.pathPrefix = pathPrefix
        guard currentSource() != nil else { return nil }
    }

    private func currentSource() -> MusicSource? {
        guard let source = store?.source(id: sourceID), !source.isDeleted, source.type == .webdav,
              source.username == username, source.authType == authType,
              MusicSourceSecurityRevision.revision(for: sourceID) == revision,
              !MusicSourceSecurityRevision.hasPendingChange(for: sourceID),
              let address = source.connectionCandidates.first(where: { $0.kind == route })?.endpoint,
              address == original || address == corrected else { return nil }
        return source
    }

    func trialURL(from root: URL) throws -> URL {
        try Task.checkCancellation()
        guard currentSource() != nil else { throw CancellationError() }
        return root.appendingPathComponent("dav", isDirectory: true)
    }

    func commit() throws {
        try Task.checkCancellation()
        guard let store, let current = currentSource() else { throw CancellationError() }
        if current.connectionCandidates.first(where: { $0.kind == route })?.endpoint == corrected { return }
        guard let updated = WebDAVPathPolicy.appendingDAV(to: current, route: route) else { throw CancellationError() }
        let previous = Self.committingSourceID
        Self.committingSourceID = sourceID
        defer { Self.committingSourceID = previous }
        guard try store.updateDurably(sourceID, mutate: { $0 = updated }) else { throw CancellationError() }
    }
}
