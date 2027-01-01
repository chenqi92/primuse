import Foundation
import Observation
import PrimuseKit

/// Coordinates Primuse's local Streamable HTTP MCP server lifecycle, persisted
/// settings, and device-local Bearer token storage.
@MainActor
@Observable
final class MCPServerController {
    private(set) var isEnabled: Bool
    private(set) var port: UInt16
    private(set) var allowedTiers: Set<MCPPermissionTier>
    private(set) var authToken: String
    private(set) var serverState: MCPLocalHTTPServer.State = .stopped
    private(set) var activeSessionCount: Int = 0
    private(set) var recentInvocations: [MCPInvocationRecord] = []

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let tokenReader: () -> String?
    @ObservationIgnored private let tokenWriter: (String) -> Void
    @ObservationIgnored private var engine: MCPServerEngine?
    @ObservationIgnored private var server: MCPLocalHTTPServer?
    @ObservationIgnored private var attachedBridge: (any MCPBridge)?

    init(
        defaults: UserDefaults = .standard,
        tokenReader: @escaping () -> String? = {
            KeychainService.getPassword(for: MCPServerController.keychainTokenAccount)
        },
        tokenWriter: @escaping (String) -> Void = { token in
            _ = KeychainService.setLocalOnlyPassword(token, for: MCPServerController.keychainTokenAccount)
        }
    ) {
        self.defaults = defaults
        self.tokenReader = tokenReader
        self.tokenWriter = tokenWriter

        let storedEnabled = defaults.bool(forKey: Self.enabledDefaultsKey)
        let storedPort = defaults.object(forKey: Self.portDefaultsKey) as? Int
        let resolvedPort = storedPort.map(MCPServerConfiguration.sanitizedPort) ?? MCPServerConfiguration.defaultPort

        let storedTierRaws = defaults.stringArray(forKey: Self.tiersDefaultsKey) ?? []
        let parsedTiers = Set(storedTierRaws.compactMap(MCPPermissionTier.init(rawValue:))).union([.read])

        let token: String
        if let existing = tokenReader(), !existing.isEmpty {
            token = existing
        } else {
            let created = MCPServerConfiguration.generateToken()
            tokenWriter(created)
            token = created
        }

        self.isEnabled = storedEnabled
        self.port = resolvedPort
        self.allowedTiers = parsedTiers
        self.authToken = token
    }

    deinit {
        server?.stop()
    }
}

extension MCPServerController {
    static let shared = MCPServerController()

    static let enabledDefaultsKey = "primuse.mcp.server.enabled"
    static let portDefaultsKey = "primuse.mcp.server.port"
    static let tiersDefaultsKey = "primuse.mcp.server.allowedTiers"
    static let keychainTokenAccount = "com.welape.primuse.mcp.auth-token"

    var configuration: MCPServerConfiguration {
        MCPServerConfiguration(
            isEnabled: isEnabled,
            port: port,
            allowedTiers: allowedTiers,
            authToken: authToken,
            serverName: "primuse",
            serverVersion: Bundle.main.appVersion
        )
    }

    var actualPort: UInt16 {
        if case .running(let boundPort) = serverState {
            return boundPort
        }
        return port
    }

    var endpointURL: String {
        configuration.endpointURL(actualPort: actualPort)
    }

    var clientConfigJSON: String {
        configuration.clientConfigJSON(actualPort: actualPort)
    }

    var curlTestCommand: String {
        configuration.curlTestCommand(actualPort: actualPort)
    }

    var isRunning: Bool {
        if case .running = serverState { return true }
        return false
    }

    var activeToolCount: Int {
        MCPToolCatalog.tools(allowedTiers: allowedTiers).count
    }

    func attach(bridge: any MCPBridge) {
        attachedBridge = bridge
        let engine = MCPServerEngine(bridge: bridge, configuration: configuration) { [weak self] record, sessionCount in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeSessionCount = sessionCount
                if let record {
                    self.recentInvocations.insert(record, at: 0)
                    if self.recentInvocations.count > 25 {
                        self.recentInvocations.removeSubrange(25..<self.recentInvocations.count)
                    }
                }
            }
        }
        self.engine = engine
        let httpServer = MCPLocalHTTPServer(
            engine: engine,
            port: port,
            authToken: authToken
        ) { [weak self] newState in
            Task { @MainActor [weak self] in
                self?.serverState = newState
            }
        }
        self.server?.stop()
        self.server = httpServer
        if isEnabled {
            httpServer.start(port: port, authToken: authToken)
        }
    }

    func startIfEnabled(services: AppServices) {
        if attachedBridge == nil {
            attach(bridge: PrimuseMCPBridge(services: services))
        } else if isEnabled {
            server?.start(port: port, authToken: authToken)
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledDefaultsKey)
        syncEngineConfiguration()
        if enabled {
            ensureAttachedToSharedServices()
            server?.start(port: port, authToken: authToken)
        } else {
            server?.stop()
        }
    }

    func setPort(_ rawPort: Int) {
        let clamped = MCPServerConfiguration.sanitizedPort(rawPort)
        guard clamped != port else { return }
        port = clamped
        defaults.set(Int(clamped), forKey: Self.portDefaultsKey)
        syncEngineConfiguration()
        if isEnabled {
            ensureAttachedToSharedServices()
            server?.start(port: clamped, authToken: authToken)
        }
    }

    func isTierEnabled(_ tier: MCPPermissionTier) -> Bool {
        tier == .read || allowedTiers.contains(tier)
    }

    func setTier(_ tier: MCPPermissionTier, enabled: Bool) {
        guard tier != .read else { return }
        var next = allowedTiers
        if enabled {
            next.insert(tier)
        } else {
            next.remove(tier)
        }
        next.insert(.read)
        guard next != allowedTiers else { return }
        allowedTiers = next
        defaults.set(next.map(\.rawValue).sorted(), forKey: Self.tiersDefaultsKey)
        syncEngineConfiguration()
    }

    func rotateToken() {
        let fresh = MCPServerConfiguration.generateToken()
        authToken = fresh
        tokenWriter(fresh)
        activeSessionCount = 0
        syncEngineConfiguration()
        server?.updateAuthToken(fresh)
        if let engine {
            Task {
                await engine.clearAllSessions()
            }
        }
    }

    func clearRecentInvocations() {
        recentInvocations.removeAll()
        if let engine {
            Task {
                await engine.clearInvocations()
            }
        }
    }

    func stop() {
        server?.stop()
    }

    private func ensureAttachedToSharedServices() {
        guard attachedBridge == nil else { return }
        attach(bridge: PrimuseMCPBridge(services: AppServices.shared))
    }

    private func syncEngineConfiguration() {
        guard let engine else { return }
        let snapshot = configuration
        Task {
            await engine.updateConfiguration(snapshot)
        }
    }
}
