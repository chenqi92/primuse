#if os(macOS)
import Foundation
import Observation
import PrimuseKit

@MainActor
@Observable
final class MCPServerController {
    private(set) var isEnabled = false
    private(set) var port: UInt16
    private(set) var allowedTiers: Set<MCPPermissionTier> = [.read]
    private(set) var authToken = ""
    private(set) var serverState: MCPLocalHTTPServer.State = .stopped
    private(set) var activeSessionCount = 0
    private(set) var recentInvocations: [MCPInvocationRecord] = []

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let tokenWriter: (String) -> Bool
    @ObservationIgnored private var bridge: (any MCPBridge)?
    @ObservationIgnored private var engine: MCPServerEngine?
    @ObservationIgnored private var server: MCPLocalHTTPServer?
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    init(
        defaults: UserDefaults = .standard,
        tokenReader: () -> String? = {
            KeychainService.localOnlyPasswordLookup(for: MCPServerController.keychainTokenAccount).password
        },
        tokenWriter: @escaping (String) -> Bool = { token in
            KeychainService.setLocalOnlyPassword(token, for: MCPServerController.keychainTokenAccount)
        }
    ) {
        self.defaults = defaults
        self.tokenWriter = tokenWriter
        let storedPort = defaults.object(forKey: Self.portDefaultsKey) as? Int
        port = storedPort.map(MCPServerConfiguration.sanitizedPort) ?? MCPServerConfiguration.defaultPort

        guard defaults.bool(forKey: Self.consentKey) else { return }
        guard let token = tokenReader(), !token.isEmpty else {
            defaults.removeObject(forKey: Self.consentKey)
            defaults.removeObject(forKey: Self.tiersDefaultsKey)
            serverState = .failed(String(localized: "mcp_keychain_error"))
            return
        }
        let tiers = defaults.stringArray(forKey: Self.tiersDefaultsKey) ?? []
        allowedTiers = Set(tiers.compactMap(MCPPermissionTier.init(rawValue:))).union([.read])
        authToken = token
        isEnabled = true
    }

    deinit {
        transition?.cancel()
        server?.stop()
    }
}

extension MCPServerController {
    static let shared = MCPServerController()
    // A prior on/off preference alone does not cover sharing data with third-party clients.
    static let consentKey = "primuse.mcp.server.localConsent.v1"
    static let portDefaultsKey = "primuse.mcp.server.port"
    static let tiersDefaultsKey = "primuse.mcp.server.allowedTiers"
    nonisolated static let keychainTokenAccount = "com.welape.primuse.mcp.auth-token"

    private var configuration: MCPServerConfiguration {
        MCPServerConfiguration(
            isEnabled: isEnabled, port: port, allowedTiers: allowedTiers,
            authToken: authToken, serverName: "primuse", serverVersion: Bundle.main.appVersion
        )
    }

    var endpointURL: String { configuration.endpointURL() }
    var clientConfigJSON: String { isEnabled ? configuration.clientConfigJSON() : "" }
    var curlTestCommand: String { isEnabled ? configuration.curlTestCommand() : "" }
    var activeToolCount: Int { MCPToolCatalog.tools(allowedTiers: allowedTiers).count }

    func startIfEnabled(services: AppServices) {
        guard isEnabled, server == nil else { return }
        attach(bridge: PrimuseMCPBridge(services: services))
    }

    func attach(bridge: any MCPBridge) {
        guard server == nil else { return }
        self.bridge = bridge
        if isEnabled { start() }
    }

    func enableWithConsent() {
        guard !isEnabled, writeFreshToken() else { return }
        allowedTiers = [.read]
        defaults.removeObject(forKey: Self.tiersDefaultsKey)
        defaults.set(true, forKey: Self.consentKey)
        isEnabled = true
        if bridge == nil { bridge = PrimuseMCPBridge(services: AppServices.shared) }
        start()
    }

    func disable() {
        defaults.removeObject(forKey: Self.consentKey)
        defaults.removeObject(forKey: Self.tiersDefaultsKey)
        isEnabled = false
        transition?.cancel()
        transition = nil
        generation &+= 1
        server?.stop()
        server = nil
        if let engine {
            let disabled = MCPServerConfiguration(isEnabled: false, authToken: "")
            Task { await engine.updateConfiguration(disabled) }
        }
        engine = nil
        activeSessionCount = 0
        recentInvocations.removeAll()
        serverState = .stopped
        authToken = ""
        allowedTiers = [.read]
    }

    func setPort(_ rawPort: Int) {
        let clamped = MCPServerConfiguration.sanitizedPort(rawPort)
        guard clamped != port else { return }
        port = clamped
        defaults.set(Int(clamped), forKey: Self.portDefaultsKey)
        reconfigure()
    }

    func setTier(_ tier: MCPPermissionTier, enabled: Bool) {
        guard isEnabled, tier != .read, allowedTiers.contains(tier) != enabled else { return }
        if enabled {
            allowedTiers.insert(tier)
        } else {
            allowedTiers.remove(tier)
        }
        defaults.set(allowedTiers.map(\.rawValue).sorted(), forKey: Self.tiersDefaultsKey)
        reconfigure()
    }

    func rotateToken() {
        guard isEnabled, writeFreshToken() else { return }
        reconfigure()
    }

    private func writeFreshToken() -> Bool {
        let token = MCPServerConfiguration.generateToken()
        guard tokenWriter(token) else {
            disable()
            serverState = .failed(String(localized: "mcp_keychain_error"))
            return false
        }
        authToken = token
        return true
    }

    private func start() {
        guard isEnabled, let bridge else { return }
        let generation = generation
        let engine = MCPServerEngine(bridge: bridge, configuration: configuration) { [weak self] record, count in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.activeSessionCount = count
                if let record {
                    self.recentInvocations.insert(record, at: 0)
                    if self.recentInvocations.count > 25 { self.recentInvocations.removeLast() }
                }
            }
        }
        self.engine = engine
        let server = MCPLocalHTTPServer(engine: engine, port: port, authToken: authToken) { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.serverState = state
            }
        }
        self.server = server
        serverState = .starting
        server.start()
    }

    // Close keep-alive connections before applying a different grant. Serialize actor
    // updates so a fast pair of toggles cannot restore a previous permission set.
    private func reconfigure() {
        guard let server, let engine else { return }
        serverState = .starting
        server.pauseForAccessChange()
        activeSessionCount = 0
        let snapshot = configuration
        let previous = transition
        previous?.cancel()
        transition = Task { @MainActor [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await engine.updateConfiguration(snapshot)
            await engine.clearAllSessions()
            guard !Task.isCancelled, let self, self.server === server else { return }
            server.start(port: snapshot.port, authToken: snapshot.authToken)
            self.transition = nil
        }
    }

    func clearRecentInvocations() {
        recentInvocations.removeAll()
        if let engine { Task { await engine.clearInvocations() } }
    }
}
#endif
