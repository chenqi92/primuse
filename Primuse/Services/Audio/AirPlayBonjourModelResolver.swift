#if os(iOS)
import Foundation
import Network
import PrimuseKit

/// 当前音频会话切到隔空播放时，按需短时读取局域网 `_airplay._tcp` 与 `_raop._tcp` 的 Bonjour TXT 记录，
/// 补全按房间起名的 HomePod、立体声组合、Apple TV 及第三方音箱或电视的真实设备图标，命中或超时后即刻停止浏览。
@MainActor
final class AirPlayBonjourModelResolver {
    static let shared = AirPlayBonjourModelResolver()

    private static let serviceTypes = ["_airplay._tcp", "_raop._tcp"]
    private static let browseTimeoutNanoseconds: UInt64 = 6_000_000_000
    private static let raopSettleNanoseconds: UInt64 = 400_000_000

    private var activeTarget: Target?
    private var browsers: [String: NWBrowser] = [:]
    private var endpointsByType: [String: [EQOutputDevice.AirPlayBonjourEndpoint]] = [:]
    private var timeoutTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?

    private struct Target: Equatable {
        let device: EQOutputDevice
        let portUID: String?
    }

    private init() {}

    func updateOutput(_ device: EQOutputDevice?, portUID: String?) {
        guard let device, device.kind == .airPlay else {
            stop()
            return
        }
        let target = Target(device: device, portUID: portUID)
        guard activeTarget != target else { return }
        stop()
        // 名字已明确是 Apple TV 时无需再查局域网；HomePod 仍允许静默核对一次以识别立体声组合图标。
        if device.playerSymbolName == "appletv" {
            return
        }
        let declared = Set(
            (Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? [])
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
        )
        let enabledTypes = Self.serviceTypes.filter { declared.contains($0) }
        guard !enabledTypes.isEmpty else { return }

        activeTarget = target
        for serviceType in enabledTypes {
            let parameters = NWParameters.tcp
            parameters.prohibitedInterfaceTypes = [.cellular]
            parameters.includePeerToPeer = false
            let browser = NWBrowser(
                for: .bonjourWithTXTRecord(type: serviceType, domain: nil),
                using: parameters
            )
            browsers[serviceType] = browser
            browser.stateUpdateHandler = { [weak self, weak browser] state in
                Task { @MainActor in
                    guard let self, let browser, self.browsers[serviceType] === browser else { return }
                    switch state {
                    // 网络短时不可用时保留浏览器，仍受本轮六秒超时约束。
                    case .failed:
                        self.removeBrowser(for: serviceType)
                    default:
                        break
                    }
                }
            }
            browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
                let parsed = Self.parseResults(results, serviceType: serviceType)
                Task { @MainActor in
                    guard let self, let browser, self.browsers[serviceType] === browser else { return }
                    self.endpointsByType[serviceType] = parsed
                    self.evaluateCurrentEndpoints(triggeredBy: serviceType)
                }
            }
            browser.start(queue: .main)
        }

        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.browseTimeoutNanoseconds)
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    func stop() {
        timeoutTask?.cancel()
        timeoutTask = nil
        settleTask?.cancel()
        settleTask = nil
        for browser in browsers.values {
            browser.cancel()
        }
        browsers.removeAll()
        endpointsByType.removeAll()
        activeTarget = nil
    }

    private func removeBrowser(for serviceType: String) {
        browsers[serviceType]?.cancel()
        browsers.removeValue(forKey: serviceType)
        if browsers.isEmpty {
            stop()
        }
    }

    private func evaluateCurrentEndpoints(triggeredBy serviceType: String) {
        guard let target = activeTarget else { return }
        let allEndpoints = endpointsByType.values.flatMap { $0 }
        guard let symbol = target.device.matchingAirPlayBonjourSymbol(
            in: allEndpoints,
            portUID: target.portUID
        ) else { return }

        BluetoothOutputGlyphs.shared.recordAirPlayBonjourSymbol(
            symbol,
            for: target.device,
            portUID: target.portUID
        )

        let hasAirPlay2Match: Bool = {
            guard let airPlay2Endpoints = endpointsByType["_airplay._tcp"], !airPlay2Endpoints.isEmpty else {
                return false
            }
            return target.device.matchingAirPlayBonjourSymbol(in: airPlay2Endpoints, portUID: target.portUID) != nil
        }()

        if serviceType == "_airplay._tcp" || hasAirPlay2Match || browsers["_airplay._tcp"] == nil {
            stop()
        } else if settleTask == nil {
            // `_raop._tcp` 先到达时先立即更新图标，再留极短窗口等 `_airplay._tcp` 的立体声组合 `gid`。
            settleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.raopSettleNanoseconds)
                guard !Task.isCancelled else { return }
                self?.stop()
            }
        }
    }

    nonisolated private static func parseResults(
        _ results: Set<NWBrowser.Result>,
        serviceType: String
    ) -> [EQOutputDevice.AirPlayBonjourEndpoint] {
        results.compactMap { result in
            guard case let .service(name: serviceName, type: type, domain: _, interface: _) = result.endpoint else { return nil }
            // 有些 RAOP 服务只有「硬件地址@设备名」，也能和当前音频端口精确对应。
            let txt: [String: String]
            if case let .bonjour(record) = result.metadata { txt = record.dictionary } else { txt = [:] }
            return EQOutputDevice.airPlayEndpoint(
                serviceType: type.isEmpty ? serviceType : type,
                serviceName: serviceName,
                txt: txt
            )
        }
    }
}
#endif
