#if os(tvOS)
import Foundation
import Network
import Observation
import PrimuseKit

@MainActor @Observable
final class TVTuningServer {
    private(set) var link: TVTuningLink?
    private(set) var connected = false
    private(set) var failed = false
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var phone: TVTuningChannel?
    @ObservationIgnored private var timeout: Task<Void, Never>?
}

extension TVTuningServer {
    func start(session: TVTuningSession, host: String? = TVConfigServer.localIPv4(), parameters: NWParameters = .tcp) {
        stop()
        guard let host, let listener = try? NWListener(using: parameters) else {
            failed = true
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue,
                          let link = TVTuningLink(host: host, port: port) else { self.fail(); return }
                    self.link = link
                case .failed, .waiting: self.fail()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener, weak session] connection in
            Task { @MainActor in
                guard let self, let listener, self.listener === listener, let session,
                      !session.ended, self.phone == nil, let link = self.link else { connection.cancel(); return }
                self.accept(connection, link: link, session: session)
            }
        }
        listener.start(queue: .global(qos: .userInitiated))
        scheduleTimeout(seconds: 120)
    }

    private func accept(_ connection: NWConnection, link: TVTuningLink, session: TVTuningSession) {
        let channel = TVTuningChannel(link: link, incoming: connection)
        phone = channel
        channel.start { [weak self, weak channel, weak session] message in
            guard let self, let channel, self.phone === channel, let session, session.scope == session.sound.scope,
                  !session.ended else { channel?.stop(); return }
            switch message {
            case .join where !self.connected:
                self.listener?.cancel()
                self.listener = nil
                self.connected = true
                self.link = nil
                channel.send(.ready(session.draft, rate: session.sound.displayRate))
            case .edit(let next) where self.connected:
                guard next.isValid, next.enabled,
                      next.graphic == session.draft.graphic, next.custom == session.draft.custom,
                      next.limiter == session.draft.limiter, next.compressor == session.draft.compressor,
                      next.threshold == session.draft.threshold, next.trimDB == session.draft.trimDB,
                      next.coefficients(sampleRate: session.sound.displayRate) != nil else { self.fail(); return }
                session.load(next)
                channel.send(.applied)
            default: self.fail(); return
            }
            self.scheduleTimeout(seconds: 600)
        } ended: { [weak self, weak channel] in
            guard let self, let channel, self.phone === channel else { return }
            if self.connected { self.fail() }
            else { self.phone = nil }
        }
        Task { @MainActor [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(5))
            if self?.connected != true { channel?.stop() }
        }
    }

    private func scheduleTimeout(seconds: Int) {
        timeout?.cancel()
        timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.fail() }
        }
    }

    private func fail() {
        stop()
        failed = true
    }

    func stop() {
        timeout?.cancel()
        timeout = nil
        listener?.cancel()
        listener = nil
        let old = phone
        phone = nil
        old?.stop()
        link = nil
        connected = false
        failed = false
    }
}
#endif
