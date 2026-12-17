import Foundation
import Observation

/// One foreground subscription per eligible source. Reconnect always asks the HTTP catalogue
/// to cover the gap. Keep at most one in-flight refresh and one trailing batch per source.
@MainActor
public final class AudiobookshelfLiveUpdates {
    public typealias Receive = @Sendable (AudiobookshelfLibraryEvent) async -> Void
    public typealias Listen = @MainActor @Sendable (@escaping Receive) async throws -> Void
    public typealias Refresh = @MainActor @Sendable (AudiobookshelfLibraryEvent) async -> Bool

    @MainActor private final class Channel {
        let identity: String
        var connection: Task<Void, Never>?
        var delivery: Task<Void, Never>?
        var pending: AudiobookshelfLibraryEvent?
        var retry = 0

        init(identity: String) { self.identity = identity }
        deinit { connection?.cancel(); delivery?.cancel() }

        func stop() {
            connection?.cancel()
            delivery?.cancel()
        }

        func enqueue(_ event: AudiobookshelfLibraryEvent) {
            if case .connected = event { retry = 0 }
            switch (pending, event) {
            case (.changed(let earlier), .changed(let next)):
                pending = .changed(Set(earlier.union(next).prefix(256)))
            case (.changed, .connected): break
            default: pending = event
            }
        }
    }

    private var channels: [String: Channel] = [:]
    private let delay: Duration
    private let retryDelay: Duration

    public init(delay: Duration = .seconds(1), retryDelay: Duration = .seconds(5)) {
        self.delay = delay
        self.retryDelay = retryDelay
    }

    public func retainSources(_ ids: Set<String>) {
        for id in channels.keys where !ids.contains(id) {
            channels.removeValue(forKey: id)?.stop()
        }
    }

    /// Reconcile subscriptions when the foreground state, refresh preference, routes or source list change.
    public func observe(
        sources: @escaping @MainActor @Sendable () -> [MusicSource],
        connection: @escaping @MainActor @Sendable (MusicSource) async throws -> (AudiobookshelfServiceClient, URLSession?),
        refresh: @escaping @MainActor @Sendable (MusicSource, AudiobookshelfLibraryEvent) async -> Bool
    ) {
        let eligible = withObservationTracking {
            sources().filter { $0.type == .audiobookshelf && $0.isEnabled && !$0.isDeleted }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe(sources: sources, connection: connection, refresh: refresh) }
        }
        retainSources(Set(eligible.map(\.id)))
        for source in eligible {
            start(sourceID: source.id, identity: MusicSourceScopeFingerprint.make(for: source)) { receive in
                let (client, session) = try await connection(source)
                try await client.listenForLibraryEvents(using: session, receive: receive)
            } refresh: { event in
                await refresh(source, event)
            }
        }
    }

    public func start(sourceID: String, identity: String, listen: @escaping Listen, refresh: @escaping Refresh) {
        guard channels[sourceID]?.identity != identity else { return }
        channels.removeValue(forKey: sourceID)?.stop()
        let channel = Channel(identity: identity)
        channels[sourceID] = channel
        channel.connection = Task { [weak channel, delay, retryDelay] in
            while !Task.isCancelled {
                do {
                    try await listen { [weak channel] event in
                        await Self.enqueue(event, on: channel, delay: delay, retryDelay: retryDelay, refresh: refresh)
                    }
                } catch {
                    if Task.isCancelled { return }
                }
                guard !Task.isCancelled, let channel else { return }
                let wait = retryDelay * min(60, 1 << min(channel.retry, 6))
                channel.retry = min(6, channel.retry + 1)
                do { try await Task.sleep(for: wait) } catch { return }
            }
        }
    }

    private static func enqueue(
        _ event: AudiobookshelfLibraryEvent, on channel: Channel?, delay: Duration,
        retryDelay: Duration, refresh: @escaping Refresh
    ) {
        guard let channel, channel.connection?.isCancelled == false else { return }
        channel.enqueue(event)
        guard channel.delivery == nil else { return }
        channel.delivery = Task { [weak channel] in
            defer { channel?.delivery = nil }
            var retry = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: retry == 0 ? delay : retryDelay * (1 << (retry - 1))) }
                catch { return }
                guard let channel, let batch = channel.pending, !Task.isCancelled else { return }
                channel.pending = nil
                if await refresh(batch) {
                    retry = 0
                } else {
                    channel.enqueue(batch)
                    retry = min(6, retry + 1)
                }
                if channel.pending == nil { return }
            }
        }
    }
}
