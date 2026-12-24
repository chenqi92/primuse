import Observation
import PrimuseKit
import SwiftUI

@MainActor
@Observable
final class AISettingsEditorModel {

    var draftProviderSet: AIRemoteProviderSet
    var selectedProviderID: UUID
    var providerPresets: [UUID: AIProviderPreset] = [:]
    var servicePreferences = AIServicePreferences()
    var primuseRelayEnabled = AISettingsStore.defaultPrimuseRelayEnabled
    var semanticSearchEnabled = false
    var recommendationsEnabled = false
    var consent = false
    var listeningContextConsent = false
    var apiKeyDrafts: [UUID: String] = [:]
    var storedAPIKeyScopes: [UUID: String] = [:]
    var availableModelsByProvider: [UUID: [AIProviderModel]] = [:]
    var didLoad = false
    var isLoading = false
    var isWorking = false
    var isFetchingModels = false
    var isTestingPrimuseRelay = false
    var status: Status = .idle
    var primuseRelayConnectionReport: PrimuseAIRelayConnectionReport?
    /// 选了内置 AI 但同意页还没点过同意:页面弹出同意页,同意后再把这一下选择做完。
    var pendingBuiltInConsent: BuiltInAIConsentRequest?

    private var draftGeneration: UInt64 = 0
    private var savedProviderSet: AIRemoteProviderSet
    private var savedServicePreferences = AIServicePreferences()
    private var savedPrimuseRelayEnabled = AISettingsStore.defaultPrimuseRelayEnabled
    private var savedSemanticSearchEnabled = false
    private var savedRecommendationsEnabled = false
    private var savedConsent = false
    private var savedListeningContextConsent = false
    private var pendingRemovedProviders: [UUID: AIRemoteProviderConfiguration] = [:]
    @ObservationIgnored private weak var intelligence: MusicIntelligenceService?
    @ObservationIgnored private var autoSaveTask: Task<Void, Never>?
    @ObservationIgnored private var saveRequestedWhileWorking = false

    init() {
        let providerSet = AIRemoteProviderSet()
        draftProviderSet = providerSet
        savedProviderSet = providerSet
        selectedProviderID = providerSet.primaryProviderID
        providerPresets[selectedProviderID] = .custom
    }
}

extension AISettingsEditorModel {
    enum Operation: Equatable {
        case models
        case settings
    }

    enum Status: Equatable {
        case idle
        case saving
        case saved
        case connectionSucceeded
        case modelsLoaded(Int)
        case modelsEmpty
        case failed(String, Operation)
    }

    enum PrimuseRelayConnectionPresentation: Equatable {
        case notTested
        case testing
        case success
        case degraded
        case failure
    }

    var draftConfiguration: AIRemoteProviderConfiguration {
        get {
            draftProviderSet.providers.first { $0.id == selectedProviderID }
                ?? draftProviderSet.primaryProvider
        }
        set {
            guard let index = draftProviderSet.providers.firstIndex(where: {
                $0.id == selectedProviderID
            }) else { return }
            draftProviderSet.providers[index] = newValue
        }
    }

    var selectedProviderPreset: AIProviderPreset {
        get {
            let preset = providerPresets[selectedProviderID]
                ?? AIProviderPreset.matching(configuration: draftConfiguration)
            guard let intelligence else { return preset }
            return AIProviderPreset.visibleSelection(
                preset,
                for: intelligence.regionAvailability.context.region
            )
        }
        set { providerPresets[selectedProviderID] = newValue }
    }

    var apiKeyDraft: String {
        get { apiKeyDrafts[selectedProviderID] ?? "" }
        set { apiKeyDrafts[selectedProviderID] = newValue }
    }

    var availableModels: [AIProviderModel] {
        get { availableModelsByProvider[selectedProviderID] ?? [] }
        set { availableModelsByProvider[selectedProviderID] = newValue }
    }

    var hasStoredAPIKeyForDraft: Bool {
        draftConfiguration.backend.requiresAPIKey && storedAPIKeyScopes[selectedProviderID] != nil
            && storedAPIKeyScopes[selectedProviderID] == draftCredentialScope
    }

    var hasUsableAPIKey: Bool {
        !draftConfiguration.backend.requiresAPIKey || hasStoredAPIKeyForDraft
            || !apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var usesOpenAIPlatformAPI: Bool {
        AIRemoteEndpointPolicy.isOpenAIPlatformEndpoint(
            configuration: draftConfiguration
        )
    }

    var apiKeyTitle: String {
        String(localized: usesOpenAIPlatformAPI
               ? "ai_openai_platform_api_key"
               : "ai_api_key")
    }

    var providerFooterText: String {
        let general = String(localized: "ai_provider_footer")
        guard usesOpenAIPlatformAPI else { return general }
        return "\(general)\n\n\(String(localized: "ai_openai_platform_billing_footer"))"
    }

    var providerListFooterText: String {
        let fallback = String(localized: "ai_fallback_footer")
        guard !AIOpenAIAccountAccessPolicy
            .supportsChatGPTSubscriptionForGeneralResponses else {
            return fallback
        }
        return "\(fallback)\n\n\(String(localized: "ai_openai_platform_billing_footer"))"
    }

    /// 一项服务配到了哪一步。加载完之前钥匙串还没查过,不下结论。
    func setupState(for provider: AIRemoteProviderConfiguration) -> AIProviderSetupState? {
        guard didLoad else { return nil }
        return AIProviderSetupState(
            isEnabled: provider.isEnabled,
            hasAPIKey: hasAPIKey(for: provider),
            generationModel: provider.generationModel
        )
    }

    private func hasAPIKey(for provider: AIRemoteProviderConfiguration) -> Bool {
        if !provider.backend.requiresAPIKey { return true }
        if let draft = apiKeyDrafts[provider.id],
           !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        guard let scope = Self.credentialScope(for: provider) else { return false }
        return storedAPIKeyScopes[provider.id] == scope
    }

    var hasUnsavedChanges: Bool {
        draftProviderSet != savedProviderSet
            || servicePreferences != savedServicePreferences
            || primuseRelayEnabled != savedPrimuseRelayEnabled
            || semanticSearchEnabled != savedSemanticSearchEnabled
            || recommendationsEnabled != savedRecommendationsEnabled
            || consent != savedConsent
            || listeningContextConsent != savedListeningContextConsent
            || !pendingRemovedProviders.isEmpty
            || apiKeyDrafts.values.contains {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
    }

    var canFetchModels: Bool {
        didLoad && !isWorking && !isFetchingModels && hasUsableAPIKey
            && !draftConfiguration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canTestConnection: Bool {
        didLoad && !isWorking && !isFetchingModels && hasUsableAPIKey
            && !draftConfiguration.generationModel
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canTestPrimuseRelayConnection: Bool {
        didLoad && servicePreferences.primuseAI == .enabled && !isWorking && !isFetchingModels && !isTestingPrimuseRelay
    }

    var primuseRelayConnectionPresentation: PrimuseRelayConnectionPresentation {
        if isTestingPrimuseRelay { return .testing }
        guard let report = primuseRelayConnectionReport else { return .notTested }
        if report.isDirectlyAvailable {
            return report.isDegraded ? .degraded : .success
        }
        if case .remoteProvider = report.fallback { return .degraded }
        return .failure
    }

    var primuseRelayConnectionTitle: String {
        if isTestingPrimuseRelay {
            return String(localized: "ai_primuse_relay_test_running")
        }
        guard let report = primuseRelayConnectionReport else {
            return String(localized: "ai_primuse_relay_test_not_run")
        }
        switch report.outcome {
        case .available(.appAttest):
            return String(localized: "ai_primuse_relay_test_success_app_attest")
        case .available(.storeKitFallback):
            return String(localized: "ai_primuse_relay_test_success_storekit")
        case .unavailable(let diagnostic):
            switch diagnostic.category {
            case .regionRestriction:
                return String(localized: "ai_primuse_relay_failure_region_title")
            case .deviceRegistration:
                return String(localized: "ai_primuse_relay_failure_registration_title")
            case .serviceAuthentication:
                return String(localized: "ai_primuse_relay_failure_auth_title")
            case .upstream:
                return String(localized: "ai_primuse_relay_failure_upstream_title")
            }
        }
    }

    var primuseRelayConnectionDetail: String? {
        guard !isTestingPrimuseRelay, let report = primuseRelayConnectionReport else {
            return nil
        }
        switch report.outcome {
        case .available(.appAttest):
            return String(localized: "ai_primuse_relay_test_success_app_attest_detail")
        case .available(.storeKitFallback):
            return String(localized: "ai_primuse_relay_test_success_storekit_detail")
        case .unavailable(let diagnostic):
            var lines = [primuseRelayDiagnosticDetail(for: diagnostic)]
            // App Attest 被拒后 StoreKit 兜底也没成时,两段诊断码都给出来。
            let codes = [diagnostic.code] + (diagnostic.fallbackCode.map { ["StoreKit \($0)"] } ?? [])
            lines.append(String(
                format: String(localized: "ai_primuse_relay_diagnostic_code_format"),
                codes.joined(separator: " · ")
            ))
            switch report.fallback {
            case .none:
                break
            case .remoteProvider(let name):
                lines.append(String(
                    format: String(localized: "ai_primuse_relay_fallback_provider_format"),
                    name
                ))
            case .localOnly:
                lines.append(String(localized: "ai_primuse_relay_fallback_local"))
            }
            return lines.joined(separator: "\n")
        }
    }

    private func primuseRelayDiagnosticDetail(
        for diagnostic: PrimuseAIRelayDiagnostic
    ) -> String {
        switch diagnostic.code {
        case "storekit_transaction_unavailable":
            return String(localized: "ai_primuse_relay_diagnostic_storekit_unavailable_detail")
        case "storekit_transaction_unverified":
            return String(localized: "ai_primuse_relay_diagnostic_storekit_unverified_detail")
        case "storekit_authentication_cancelled":
            return String(localized: "ai_primuse_relay_diagnostic_storekit_cancelled_detail")
        case let code where code.hasPrefix("app_attest_")
            || code == "invalid_attestation"
            || code == "invalid_app_attest_policy":
            return String(localized: "ai_primuse_relay_diagnostic_app_attest_detail")
        case "credential_corrupted", "credential_persistence_failed", "credential_unavailable":
            return String(localized: "ai_primuse_relay_diagnostic_credential_detail")
        default:
            switch diagnostic.category {
            case .regionRestriction:
                return String(localized: "ai_primuse_relay_diagnostic_region_detail")
            case .deviceRegistration:
                return String(localized: "ai_primuse_relay_diagnostic_registration_detail")
            case .serviceAuthentication:
                return String(localized: "ai_primuse_relay_diagnostic_auth_detail")
            case .upstream:
                if diagnostic.code.hasPrefix("network_") {
                    return String(localized: "ai_primuse_relay_diagnostic_network_detail")
                }
                return String(localized: "ai_primuse_relay_diagnostic_upstream_detail")
            }
        }
    }

    func load(using intelligence: MusicIntelligenceService) async {
        guard !didLoad, !isLoading else { return }
        self.intelligence = intelligence
        isLoading = true
        defer { isLoading = false }
        if intelligence.regionAvailability.context.region == .unknown {
            await intelligence.regionAvailability.refresh()
        }
        await intelligence.prepareLyricsTranscriptionCredentialMigration()
        await intelligence.settingsStore.refreshAppleAvailability()
        loadProviderSet(from: intelligence.settingsStore)
        selectedProviderID = draftProviderSet.primaryProviderID
        primuseRelayEnabled = intelligence.settingsStore.primuseRelayEnabled
        semanticSearchEnabled = intelligence.settingsStore.semanticSearchEnabled
        recommendationsEnabled = intelligence.settingsStore.recommendationsEnabled
        providerPresets = Dictionary(draftProviderSet.providers.map {
            ($0.id, AIProviderPreset.matching(configuration: $0))
        }, uniquingKeysWith: { first, _ in first })
        consent = intelligence.settingsStore.hasExplicitRemoteConsent
        listeningContextConsent = intelligence.settingsStore
            .hasExplicitListeningContextConsent
        savedProviderSet = draftProviderSet
        savedPrimuseRelayEnabled = primuseRelayEnabled
        savedSemanticSearchEnabled = semanticSearchEnabled
        savedRecommendationsEnabled = recommendationsEnabled
        savedConsent = consent
        savedListeningContextConsent = listeningContextConsent
        pendingRemovedProviders = [:]
        for provider in draftProviderSet.providers {
            if await intelligence.hasStoredAPIKey(configuration: provider),
               let scope = Self.credentialScope(for: provider) {
                storedAPIKeyScopes[provider.id] = scope
            }
        }
        didLoad = true
    }

    private func loadProviderSet(from store: AISettingsStore) {
        servicePreferences = store.servicePreferences
        savedServicePreferences = servicePreferences
        draftProviderSet = store.providerSet
        if !draftProviderSet.providers.contains(where: { $0.backend == .appleOnDevice }),
           AppleIntelligenceRuntime.supportsOnCurrentPlatform(.appleOnDevice) {
            draftProviderSet.providers.insert(AIServicePreferences.appleProfile(enabled: false), at: 0)
        }
        savedProviderSet = draftProviderSet
    }

    /// 只接收没有本地编辑的项目，避免覆盖同意页或其他设备刚保存的选择。
    func adoptStoredConsent(from intelligence: MusicIntelligenceService) {
        guard didLoad else { return }
        let store = intelligence.settingsStore
        if !hasUnsavedChanges, !isWorking, servicePreferences != store.servicePreferences || draftProviderSet != store.providerSet {
            loadProviderSet(from: store)
            if provider(selectedProviderID) == nil { selectedProviderID = draftProviderSet.primaryProviderID }
            providerPresets = [:]
        }
        if servicePreferences.primuseListeningConsent == savedServicePreferences.primuseListeningConsent {
            servicePreferences.primuseListeningConsent = store.servicePreferences.primuseListeningConsent
            savedServicePreferences.primuseListeningConsent = servicePreferences.primuseListeningConsent
        }
        if consent == savedConsent {
            consent = store.hasExplicitRemoteConsent
            savedConsent = consent
        }
        if listeningContextConsent == savedListeningContextConsent {
            listeningContextConsent = store.hasExplicitListeningContextConsent
            savedListeningContextConsent = listeningContextConsent
        }
        if primuseRelayEnabled == savedPrimuseRelayEnabled {
            primuseRelayEnabled = store.primuseRelayEnabled
            savedPrimuseRelayEnabled = primuseRelayEnabled
        }
        if semanticSearchEnabled == savedSemanticSearchEnabled {
            semanticSearchEnabled = store.semanticSearchEnabled
            savedSemanticSearchEnabled = semanticSearchEnabled
        }
        if recommendationsEnabled == savedRecommendationsEnabled {
            recommendationsEnabled = store.recommendationsEnabled
            savedRecommendationsEnabled = recommendationsEnabled
        }
    }

    /// 智能功能此刻由谁来做,设置页第一段的状态行。加载完之前不下结论。
    func activeEngine(hasOfflinePacks: Bool) -> AIActiveEngine? {
        guard didLoad else { return nil }
        return AIActiveEngine.resolve(
            relayEnabled: prefersPrimuseAI,
            relaySupportedOnDevice: PrimuseAIRelayClient.isSupportedOnCurrentDevice,
            primaryProviderID: draftProviderSet.primaryProviderID,
            providers: draftProviderSet.providers.map {
                AIProviderSetupSummary(id: $0.id, state: setupState(for: $0) ?? .disabled)
            },
            hasOfflinePacks: hasOfflinePacks
        )
    }

    func activeEngineTitle(_ engine: AIActiveEngine) -> String {
        switch engine {
        case .builtIn:
            return String(localized: "ai_settings_engine_builtin")
        case .ownService(let providerID):
            return provider(providerID).map(providerTitle) ?? String(localized: "ai_provider_default_name")
        case .offlinePacks:
            return String(localized: "ai_settings_engine_offline")
        case .none:
            return String(localized: "ai_settings_engine_none")
        }
    }

    enum DefaultEngine: Hashable {
        case builtIn
        case provider(UUID)
    }

    var prefersPrimuseAI: Bool {
        servicePreferences.prefersPrimuseAI(manual: primuseRelayEnabled, apple: intelligence?.settingsStore.appleAvailability)
    }

    var defaultEngine: DefaultEngine {
        prefersPrimuseAI ? .builtIn : .provider(draftProviderSet.primaryProviderID)
    }

    var needsBuiltInConsentBeforeChoosing: Bool {
        intelligence?.settingsStore.hasBuiltInAIConsent == false
    }

    var draftUsesBuiltIn: Bool {
        servicePreferences.primuseAI == .enabled && (prefersPrimuseAI || draftProviderSet.featureRoutes.values.contains(.builtIn))
    }

    var appleProvider: AIRemoteProviderConfiguration? {
        draftProviderSet.providers.first { $0.backend == .appleOnDevice }
    }

    var appleStatus: String? {
        switch intelligence?.settingsStore.appleAvailability {
        case .unavailable(.modelNotReady): AppleIntelligenceError.modelNotReady.localizedDescription
        case .unavailable: AppleIntelligenceError.unavailable.localizedDescription
        default: nil
        }
    }

    func chooseAutomatic() {
        guard let index = draftProviderSet.providers.firstIndex(where: { $0.backend == .appleOnDevice }) else { return }
        draftProviderSet.providers[index].isEnabled = true
        draftProviderSet.primaryProviderID = draftProviderSet.providers[index].id
        primuseRelayEnabled = false
        servicePreferences.automatic = true
        draftDidChange()
    }

    func addPrimuseAI(then showService: @escaping @MainActor () -> Void) {
        guard servicePreferences.primuseAI == .removed else { return }
        pendingBuiltInConsent = BuiltInAIConsentRequest { [weak self] in
            guard let self else { return }
            if let intelligence = self.intelligence { self.adoptStoredConsent(from: intelligence) }
            self.servicePreferences.primuseAI = .enabled
            self.draftDidChange()
            showService()
        }
    }

    func setPrimuseAI(_ membership: AIServicePreferences.Membership) {
        guard servicePreferences.primuseAI != .removed else { return }
        if membership == .enabled, needsBuiltInConsentBeforeChoosing {
            afterBuiltInConsent { [weak self] in self?.setPrimuseAI(.enabled) }
            return
        }
        if let intelligence { adoptStoredConsent(from: intelligence) }
        servicePreferences.primuseAI = membership
        if membership != .enabled {
            primuseRelayEnabled = false
            if membership == .removed {
                servicePreferences.primuseListeningConsent = false
                draftProviderSet.featureRoutes = draftProviderSet.featureRoutes.filter { $0.value != .builtIn }
                intelligence?.withdrawBuiltInAIConsent()
            }
        }
        draftDidChange()
    }

    func afterBuiltInConsent(_ action: @escaping @MainActor () -> Void) {
        guard needsBuiltInConsentBeforeChoosing else {
            action()
            return
        }
        pendingBuiltInConsent = BuiltInAIConsentRequest { [weak self] in
            if let self, let intelligence = self.intelligence { self.adoptStoredConsent(from: intelligence) }
            action()
        }
    }

    func chooseDefaultEngine(_ engine: DefaultEngine) {
        switch engine {
        case .builtIn:
            guard servicePreferences.primuseAI == .enabled else { return }
            guard !needsBuiltInConsentBeforeChoosing else {
                afterBuiltInConsent { [weak self] in self?.chooseDefaultEngine(.builtIn) }
                return
            }
            primuseRelayEnabled = true
        case .provider(let id):
            guard let index = draftProviderSet.providers.firstIndex(where: { $0.id == id }) else {
                return
            }
            primuseRelayEnabled = false
            draftProviderSet.primaryProviderID = id
            draftProviderSet.providers[index].isEnabled = true
        }
        servicePreferences.automatic = false
        draftDidChange()
    }

    func provider(_ id: UUID) -> AIRemoteProviderConfiguration? {
        draftProviderSet.providers.first { $0.id == id }
    }

    func providerTitle(_ provider: AIRemoteProviderConfiguration) -> String {
        if provider.backend == .appleOnDevice { return String(localized: "ai_apple_service_name") }
        let name = provider.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? String(localized: "ai_provider_default_name") : name
    }

    func compactTitle(_ title: String, limit: Int = 15) -> String {
        if title.hasPrefix("Apple Intelligence") { return "Apple AI" }
        if title == "Private Cloud Compute" { return "Apple PCC" }
        if title == "Anthropic" { return "Claude" }
        guard title.count > limit else { return title }
        return "\(title.prefix(limit - 5))…\(title.suffix(4))"
    }

    func providerModelTitle(_ provider: AIRemoteProviderConfiguration, model: String = "") -> String {
        let title = compactTitle(providerTitle(provider))
        let chosen = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chosen.isEmpty, chosen != provider.generationModel else { return title }
        return "\(compactTitle(title, limit: 9)) · \(compactTitle(chosen, limit: 10))"
    }

    var defaultEngineTitle: String {
        switch defaultEngine {
        case .builtIn:
            return String(localized: "ai_settings_engine_builtin")
        case .provider(let id):
            return self.provider(id).map { providerModelTitle($0) }
                ?? String(localized: "ai_provider_default_name")
        }
    }

    func route(for feature: AIFeature) -> AIFeatureRoute? {
        draftProviderSet.route(for: feature)
    }

    func setRoute(_ route: AIFeatureRoute?, for feature: AIFeature) {
        guard draftProviderSet.route(for: feature) != route else { return }
        if route == .builtIn, servicePreferences.primuseAI != .enabled { return }
        if route == .builtIn, needsBuiltInConsentBeforeChoosing {
            afterBuiltInConsent { [weak self] in self?.setRoute(.builtIn, for: feature) }
            return
        }
        draftProviderSet.setRoute(route, for: feature)
        draftDidChange()
    }

    /// 点名的模型照原样记下,以后改这项服务的默认模型也不会把它换掉。
    func route(_ feature: AIFeature, to provider: AIRemoteProviderConfiguration, model: String) {
        setRoute(.provider(id: provider.id, model: model), for: feature)
    }

    func routeTitle(for feature: AIFeature) -> String {
        switch route(for: feature) {
        case nil:
            return String(localized: "ai_route_follow_default")
        case .builtIn:
            return String(localized: "ai_settings_engine_builtin")
        case .provider(let id, let model):
            guard let configuration = self.provider(id) else {
                return String(localized: "ai_route_follow_default")
            }
            return providerModelTitle(configuration, model: model)
        }
    }

    /// 交给了已停用的服务时说一声:眼下由默认服务顶着。
    func routeNote(for feature: AIFeature) -> String? {
        if route(for: feature) == .builtIn, servicePreferences.primuseAI != .enabled {
            return String(format: String(localized: "ai_route_stale_format"), String(localized: "ai_settings_engine_builtin"))
        }
        guard case .provider(let id, _)? = route(for: feature),
              let configuration = self.provider(id), !configuration.isEnabled else { return nil }
        return String(format: String(localized: "ai_route_stale_format"), providerTitle(configuration))
    }

    /// 分工菜单里列的服务:启用了的才列,没填密钥的也能先选上。
    var routableProviders: [AIRemoteProviderConfiguration] {
        draftProviderSet.providers.filter {
            $0.isEnabled && AppleIntelligenceRuntime.supportsOnCurrentPlatform($0.backend)
        }
    }

    /// 菜单里这项服务能选的模型。分给某功能后又从列表里拿掉的模型也留着,勾选才看得见。
    func routeModels(
        for provider: AIRemoteProviderConfiguration,
        feature: AIFeature
    ) -> [String] {
        var models = provider.selectableGenerationModels
        if case .provider(let id, let model)? = route(for: feature), id == provider.id {
            let chosen = model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !chosen.isEmpty, !models.contains(chosen) { models.append(chosen) }
        }
        return models
    }

    func isRouted(
        _ feature: AIFeature,
        to provider: AIRemoteProviderConfiguration,
        model: String
    ) -> Bool {
        guard case .provider(let id, let routed)? = route(for: feature),
              id == provider.id else { return false }
        let chosen = routed.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = chosen.isEmpty
            ? provider.generationModel.trimmingCharacters(in: .whitespacesAndNewlines)
            : chosen
        return resolved == model
    }

    func usageLines(forProvider providerID: UUID?) -> [String] {
        let isDefault = providerID == nil
            ? prefersPrimuseAI
            : !prefersPrimuseAI && draftProviderSet.primaryProviderID == providerID
        let assigned = AIFeature.allCases.filter { feature in
            switch draftProviderSet.route(for: feature) {
            case .builtIn: providerID == nil
            case .provider(let id, _): id == providerID
            case nil: false
            }
        }
        var lines: [String] = []
        if isDefault {
            lines.append(String(localized: "ai_service_usage_default"))
        }
        if !assigned.isEmpty {
            lines.append(String(
                format: String(localized: "ai_service_usage_assigned_format"),
                ListFormatter.localizedString(byJoining: assigned.map(\.localizedTitle))
            ))
        }
        if !isDefault, assigned.isEmpty {
            lines.append(String(localized: "ai_service_usage_none"))
        }
        if let providerID, !isDefault, draftProviderSet.fallbackEnabled,
           provider(providerID)?.isEnabled == true {
            lines.append(String(localized: "ai_service_usage_fallback"))
        }
        return lines
    }

    // MARK: 一项服务的多个模型

    /// 当前服务除默认模型以外、给各功能挑的模型。
    var additionalModels: [String] {
        let defaultModel = draftConfiguration.generationModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return draftConfiguration.selectableGenerationModels.filter { $0 != defaultModel }
    }

    /// 在线模型里还没加进来的,给「添加模型」菜单用。
    var addableModels: [AIProviderModel] {
        let existing = Set(draftConfiguration.selectableGenerationModels)
        return availableModels.filter { !existing.contains($0.id) }
    }

    func addModel(_ model: String) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !draftConfiguration.selectableGenerationModels.contains(trimmed) else { return }
        if draftConfiguration.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draftConfiguration.generationModel = trimmed
        } else {
            draftConfiguration.additionalGenerationModels.append(trimmed)
        }
        draftDidChange()
    }

    func removeAdditionalModel(_ model: String) {
        draftConfiguration.additionalGenerationModels.removeAll {
            $0.trimmingCharacters(in: .whitespacesAndNewlines) == model
        }
        draftDidChange()
    }

    /// 原来的默认模型挪进其余模型的最前面,还能继续分给功能。
    func makeDefaultModel(_ model: String) {
        var configuration = draftConfiguration
        let previous = configuration.generationModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard previous != model else { return }
        configuration.additionalGenerationModels.removeAll {
            $0.trimmingCharacters(in: .whitespacesAndNewlines) == model
        }
        if !previous.isEmpty {
            configuration.additionalGenerationModels.insert(previous, at: 0)
        }
        configuration.generationModel = model
        draftConfiguration = configuration
        draftDidChange()
    }

    func configurationBinding<Value>(
        _ keyPath: WritableKeyPath<AIRemoteProviderConfiguration, Value>,
        clearModels: Bool = false,
        updatesProviderPreset: Bool = false,
        autoSaveDelayNanoseconds: UInt64 = 450_000_000
    ) -> Binding<Value> {
        // crash-pattern: allow system-control-binding-getter 也给输入框用,要读当前值;Mac 上只交给 MacSTToggle、MacSTTextField,前者读的是快照
        Binding(
            get: { self.draftConfiguration[keyPath: keyPath] },
            set: { value in
                self.draftConfiguration[keyPath: keyPath] = value
                if updatesProviderPreset {
                    self.selectedProviderPreset = AIProviderPreset.matching(
                        configuration: self.draftConfiguration
                    )
                }
                self.draftDidChange(
                    clearModels: clearModels,
                    autoSaveDelayNanoseconds: autoSaveDelayNanoseconds
                )
            }
        )
    }

    var consentBinding: Binding<Bool> {
        Binding(
            snapshot: self.consent,
            set: { value in
                self.consent = value
                self.draftDidChange()
            }
        )
    }

    var apiKeyBinding: Binding<String> {
        Binding(
            get: { self.apiKeyDraft },
            set: { value in
                self.apiKeyDraft = value
                self.draftDidChange(
                    clearModels: true,
                    autoSaveDelayNanoseconds: 650_000_000
                )
            }
        )
    }

    var providerPresetBinding: Binding<AIProviderPreset> {
        Binding(
            snapshot: self.selectedProviderPreset,
            set: { self.applyProviderPreset($0) }
        )
    }

    var semanticSearchBinding: Binding<Bool> {
        Binding(
            snapshot: self.semanticSearchEnabled,
            set: { value in
                self.semanticSearchEnabled = value
                self.draftDidChange()
            }
        )
    }

    var primuseRelayBinding: Binding<Bool> {
        Binding(
            snapshot: self.servicePreferences.primuseAI == .enabled && !self.needsBuiltInConsentBeforeChoosing,
            set: { self.setPrimuseAI($0 ? .enabled : .disabled) }
        )
    }

    var recommendationsBinding: Binding<Bool> {
        Binding(
            snapshot: self.recommendationsEnabled,
            set: { value in
                self.recommendationsEnabled = value
                self.draftDidChange()
            }
        )
    }

    var primuseListeningBinding: Binding<Bool> {
        Binding(
            snapshot: self.servicePreferences.primuseListeningConsent,
            set: { value in
                self.servicePreferences.primuseListeningConsent = value
                self.draftDidChange()
            }
        )
    }

    var listeningContextConsentBinding: Binding<Bool> {
        Binding(
            snapshot: self.listeningContextConsent,
            set: { value in
                self.listeningContextConsent = value
                self.draftDidChange()
            }
        )
    }

    var fallbackBinding: Binding<Bool> {
        Binding(
            snapshot: self.draftProviderSet.fallbackEnabled,
            set: { value in
                self.draftProviderSet.fallbackEnabled = value
                self.draftDidChange()
            }
        )
    }

    func providerEnabledBinding(_ providerID: UUID) -> Binding<Bool> {
        Binding(
            snapshot: self.draftProviderSet.providers.first { $0.id == providerID }?.isEnabled ?? false,
            set: { value in
                guard let index = self.draftProviderSet.providers.firstIndex(where: {
                    $0.id == providerID
                }) else { return }
                self.draftProviderSet.providers[index].isEnabled = value
                if !value, self.servicePreferences.automatic, self.draftProviderSet.providers[index].backend == .appleOnDevice {
                    self.servicePreferences.automatic = false
                    self.primuseRelayEnabled = self.servicePreferences.primuseAI == .enabled
                }
                self.draftDidChange()
            }
        )
    }

    func selectProvider(_ providerID: UUID) {
        guard draftProviderSet.providers.contains(where: { $0.id == providerID }) else { return }
        guard selectedProviderID != providerID else {
            status = .idle
            return
        }
        selectedProviderID = providerID
        // Invalidate model/test completions started for the previously selected
        // provider so they cannot update the new provider's UI state.
        draftDidChange()
    }

    func addProvider() {
        var provider = AIRemoteProviderConfiguration(
            displayName: String(localized: "ai_custom_provider_name"),
            baseURL: "https://api.openai.com/v1",
            isEnabled: true
        )
        while draftProviderSet.providers.contains(where: { $0.id == provider.id }) {
            provider.id = UUID()
        }
        draftProviderSet.providers.append(provider)
        selectedProviderID = provider.id
        selectedProviderPreset = .custom
        draftDidChange(clearModels: true)
    }

    func removeSelectedProvider() {
        guard draftConfiguration.backend != .appleOnDevice, draftProviderSet.providers.count > 1,
              let index = draftProviderSet.providers.firstIndex(where: {
                  $0.id == selectedProviderID
              }) else { return }
        let provider = draftProviderSet.providers[index]
        status = .idle
        pendingRemovedProviders[provider.id] = provider
        draftProviderSet.providers.remove(at: index)
        for feature in AIFeature.allCases
        where draftProviderSet.route(for: feature)?.providerID == provider.id {
            draftProviderSet.setRoute(nil, for: feature)
        }
        providerPresets[provider.id] = nil
        apiKeyDrafts[provider.id] = nil
        storedAPIKeyScopes[provider.id] = nil
        availableModelsByProvider[provider.id] = nil
        if draftProviderSet.primaryProviderID == provider.id {
            let next = draftProviderSet.providers.first(where: \.isEnabled) ?? draftProviderSet.providers[0]
            draftProviderSet.primaryProviderID = next.id
            if !next.isEnabled, !primuseRelayEnabled { chooseAutomatic() }
        }
        selectedProviderID = draftProviderSet.providers[
            min(index, draftProviderSet.providers.count - 1)
        ].id
        draftDidChange(clearModels: true)
    }

    func applyProviderPreset(_ preset: AIProviderPreset) {
        selectedProviderPreset = preset
        guard preset != .custom else {
            draftConfiguration = preset.applying(to: draftConfiguration)
            draftDidChange()
            return
        }
        draftConfiguration = preset.applying(to: draftConfiguration)
        // 换了服务商,原来那家的其余模型和点名的模型都用不上了,回到它的默认模型。
        draftConfiguration.additionalGenerationModels = []
        for feature in AIFeature.allCases {
            if case .provider(let id, _)? = draftProviderSet.route(for: feature),
               id == selectedProviderID {
                draftProviderSet.setRoute(.provider(id: id, model: ""), for: feature)
            }
        }
        apiKeyDraft = ""
        draftDidChange(clearModels: true)
    }

    var apiStyleBinding: Binding<AICompatibleAPIStyle> {
        Binding(
            snapshot: self.draftConfiguration.apiStyle,
            set: { value in
                self.draftConfiguration.apiStyle = value
                if !self.draftConfiguration.supportsEmbeddings {
                    self.draftConfiguration.embeddingModel = ""
                }
                self.selectedProviderPreset = AIProviderPreset.matching(
                    configuration: self.draftConfiguration
                )
                self.draftDidChange(clearModels: true)
            }
        )
    }

    var compatibilityModeBinding: Binding<AIProviderCompatibilityMode> {
        Binding(
            snapshot: AIProviderCompatibilityMode(configuration: self.draftConfiguration),
            set: { value in
                self.draftConfiguration = value.applying(to: self.draftConfiguration)
                self.draftConfiguration.prefersCustomConfiguration = true
                self.selectedProviderPreset = .custom
                self.draftDidChange(clearModels: true)
            }
        )
    }

    var resolvedGenerationEndpoint: String? {
        try? AIRemoteEndpointPolicy.generationEndpoint(
            configuration: draftConfiguration
        ).absoluteString
    }

    func fetchModels(using intelligence: MusicIntelligenceService) async {
        let configuration = draftConfiguration
        let apiKey = apiKeyDraft
        let operationGeneration = draftGeneration
        isFetchingModels = true
        status = .idle
        do {
            #if os(macOS)
            if apiKey.isEmpty { await AICredentialStore.prepareUserAccess(configuration: configuration) }
            #endif
            let models = try await intelligence.availableModels(
                configuration: configuration,
                apiKey: apiKey.isEmpty ? nil : apiKey
            )
            guard canApplyCompletion(operationGeneration) else {
                isFetchingModels = false
                resumePendingAutoSaveIfNeeded()
                return
            }
            availableModels = models
            var updatedConfiguration = draftConfiguration
            let currentModel = updatedConfiguration.generationModel
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let presetDefaultModel = selectedProviderPreset
                .applying(to: updatedConfiguration)
                .generationModel
            let defaultNeedsRefresh = selectedProviderPreset != .custom
                && currentModel == presetDefaultModel
                && !models.contains { $0.id == currentModel }
            if (currentModel.isEmpty || defaultNeedsRefresh),
               let model = Self.preferredGenerationModel(from: models) {
                updatedConfiguration.generationModel = model.id
            }
            if updatedConfiguration.supportsEmbeddings,
               updatedConfiguration.embeddingModel
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let model = Self.preferredEmbeddingModel(from: models) {
                updatedConfiguration.embeddingModel = model.id
            }
            draftConfiguration = updatedConfiguration
            draftDidChange()
            status = models.isEmpty ? .modelsEmpty : .modelsLoaded(models.count)
        } catch {
            if canApplyCompletion(operationGeneration) {
                status = .failed(
                    Self.message(for: error, configuration: configuration),
                    .models
                )
            }
        }
        isFetchingModels = false
        resumePendingAutoSaveIfNeeded()
    }

    func save(using intelligence: MusicIntelligenceService) async {
        self.intelligence = intelligence
        autoSaveTask?.cancel()
        autoSaveTask = nil
        await persistPendingChanges(using: intelligence)
    }

    private func persistPendingChanges(using intelligence: MusicIntelligenceService) async {
        guard didLoad, hasUnsavedChanges else { return }
        if isWorking || isFetchingModels {
            saveRequestedWhileWorking = true
            return
        }
        let providerSet = draftProviderSet
        let primuseRelayEnabled = primuseRelayEnabled
        let servicePreferences = servicePreferences
        let semanticSearchEnabled = semanticSearchEnabled
        let recommendationsEnabled = recommendationsEnabled
        let explicitConsent = consent
        let listeningContextConsent = listeningContextConsent
        let apiKeys = apiKeyDrafts
        let removedProviders = pendingRemovedProviders
        let operationGeneration = draftGeneration
        isWorking = true
        status = .saving
        do {
            try await intelligence.save(
                providerSet: providerSet,
                primuseRelayEnabled: primuseRelayEnabled,
                servicePreferences: servicePreferences,
                semanticSearchEnabled: semanticSearchEnabled,
                recommendationsEnabled: recommendationsEnabled,
                hasExplicitRemoteConsent: explicitConsent,
                hasExplicitListeningContextConsent: listeningContextConsent,
                apiKeys: apiKeys
            )
            var failedCredentialRemovals: [UUID: AIRemoteProviderConfiguration] = [:]
            for provider in removedProviders.values {
                do {
                    try await intelligence.deleteAPIKey(configuration: provider)
                } catch {
                    failedCredentialRemovals[provider.id] = provider
                }
            }
            var savedScopes: [UUID: String] = [:]
            for provider in providerSet.providers {
                if await intelligence.hasStoredAPIKey(configuration: provider),
                   let scope = Self.credentialScope(for: provider) {
                    savedScopes[provider.id] = scope
                }
            }
            storedAPIKeyScopes = savedScopes
            for (providerID, submittedKey) in apiKeys
            where apiKeyDrafts[providerID] == submittedKey {
                apiKeyDrafts[providerID] = nil
            }
            for providerID in removedProviders.keys
            where failedCredentialRemovals[providerID] == nil {
                pendingRemovedProviders[providerID] = nil
            }
            if draftGeneration == operationGeneration {
                draftProviderSet = intelligence.settingsStore.providerSet
                savedProviderSet = draftProviderSet
            } else {
                savedProviderSet = providerSet
            }
            savedPrimuseRelayEnabled = primuseRelayEnabled
            savedServicePreferences = servicePreferences
            savedSemanticSearchEnabled = semanticSearchEnabled
            savedRecommendationsEnabled = recommendationsEnabled
            savedConsent = explicitConsent
            savedListeningContextConsent = listeningContextConsent
            for (providerID, provider) in failedCredentialRemovals {
                pendingRemovedProviders[providerID] = provider
            }
            status = failedCredentialRemovals.isEmpty
                ? .saved
                : .failed(String(localized: "ai_error_keychain"), .settings)
        } catch {
            status = .failed(Self.message(for: error), .settings)
        }
        isWorking = false
        let shouldSaveAgain = saveRequestedWhileWorking
            || (draftGeneration != operationGeneration && hasUnsavedChanges)
        saveRequestedWhileWorking = false
        if shouldSaveAgain {
            await persistPendingChanges(using: intelligence)
        }
    }

    func testConnection(using intelligence: MusicIntelligenceService) async {
        let configuration = draftConfiguration
        let apiKey = apiKeyDraft
        let operationGeneration = draftGeneration
        isWorking = true
        status = .idle
        do {
            #if os(macOS)
            if apiKey.isEmpty { await AICredentialStore.prepareUserAccess(configuration: configuration) }
            #endif
            try await intelligence.testConnection(
                configuration: configuration,
                apiKey: apiKey.isEmpty ? nil : apiKey
            )
            if canApplyCompletion(operationGeneration) {
                status = .connectionSucceeded
            }
        } catch {
            if canApplyCompletion(operationGeneration) {
                status = .failed(
                    Self.message(for: error, configuration: configuration),
                    .settings
                )
            }
        }
        isWorking = false
        resumePendingAutoSaveIfNeeded()
    }

    func testPrimuseRelayConnection(using intelligence: MusicIntelligenceService) async {
        guard canTestPrimuseRelayConnection else { return }
        // 测试连接会注册这台设备,算是在用内置 AI:没同意先弹同意页,同意后接着测。
        if !intelligence.settingsStore.hasBuiltInAIConsent {
            pendingBuiltInConsent = BuiltInAIConsentRequest { [weak self, weak intelligence] in
                guard let self, let intelligence else { return }
                Task { await self.testPrimuseRelayConnection(using: intelligence) }
            }
            return
        }
        let providerSet = draftProviderSet
        let apiKeyOverrides = apiKeyDrafts
        isWorking = true
        isTestingPrimuseRelay = true
        status = .idle
        primuseRelayConnectionReport = nil
        primuseRelayConnectionReport = await intelligence.testPrimuseRelayConnection(
            providerSet: providerSet,
            apiKeyOverrides: apiKeyOverrides
        )
        isTestingPrimuseRelay = false
        isWorking = false
        resumePendingAutoSaveIfNeeded()
    }

    func deleteCurrentAPIKey(using intelligence: MusicIntelligenceService) async {
        let configuration = draftConfiguration
        let operationGeneration = draftGeneration
        isWorking = true
        status = .idle
        do {
            try await intelligence.deleteAPIKey(configuration: configuration)
            guard canApplyCompletion(operationGeneration) else {
                isWorking = false
                resumePendingAutoSaveIfNeeded()
                return
            }
            storedAPIKeyScopes[configuration.id] = nil
            availableModels = []
        } catch {
            if canApplyCompletion(operationGeneration) {
                status = .failed(Self.message(for: error), .settings)
            }
        }
        isWorking = false
        resumePendingAutoSaveIfNeeded()
    }

    private var draftCredentialScope: String? {
        Self.credentialScope(for: draftConfiguration)
    }

    private static func credentialScope(
        for configuration: AIRemoteProviderConfiguration
    ) -> String? {
        try? AICredentialStoragePolicy.canonicalScope(configuration: configuration)
    }

    private func draftDidChange(
        clearModels: Bool = false,
        autoSaveDelayNanoseconds: UInt64 = 0
    ) {
        draftGeneration &+= 1
        primuseRelayConnectionReport = nil
        if !isWorking { status = .idle }
        if clearModels { availableModels = [] }
        scheduleAutoSave(afterNanoseconds: autoSaveDelayNanoseconds)
    }

    private func scheduleAutoSave(afterNanoseconds delay: UInt64) {
        guard didLoad, hasUnsavedChanges, let intelligence else { return }
        autoSaveTask?.cancel()
        autoSaveTask = Task { [weak self, weak intelligence] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, let self, let intelligence else { return }
            self.autoSaveTask = nil
            await self.persistPendingChanges(using: intelligence)
        }
    }

    private func resumePendingAutoSaveIfNeeded() {
        guard saveRequestedWhileWorking || hasUnsavedChanges else { return }
        saveRequestedWhileWorking = false
        scheduleAutoSave(afterNanoseconds: 0)
    }

    private func canApplyCompletion(_ operationGeneration: UInt64) -> Bool {
        AISettingsOperationPolicy.canApplyCompletion(
            operationGeneration: operationGeneration,
            currentGeneration: draftGeneration
        )
    }

    private static func preferredGenerationModel(
        from models: [AIProviderModel]
    ) -> AIProviderModel? {
        let nonGenerationMarkers = [
            "embed", "rerank", "tts", "speech", "whisper", "asr",
            "transcription", "moderation", "image", "video",
        ]
        return models.first { model in
            let id = model.id.lowercased()
            return !nonGenerationMarkers.contains { id.contains($0) }
        }
    }

    private static func preferredEmbeddingModel(
        from models: [AIProviderModel]
    ) -> AIProviderModel? {
        models.first { model in
            let id = model.id.lowercased()
            return id.contains("embed") || id.contains("bge")
        }
    }

    static func message(
        for error: Error,
        configuration: AIRemoteProviderConfiguration? = nil
    ) -> String {
        if let error = error as? AppleIntelligenceError { return error.localizedDescription }
        if configuration?.backend != .remote, configuration != nil,
           case MusicIntelligenceError.unavailable(let reason) = error {
            switch reason {
            case .missingConfiguration: return AppleIntelligenceError.permissionMissing.localizedDescription
            case .modelNotReady: return AppleIntelligenceError.modelNotReady.localizedDescription
            case .unsupportedDevice: return AppleIntelligenceError.unavailable.localizedDescription
            default: break
            }
        }
        if case OpenAICompatibleProviderError.invalidConfiguration(let validationError) = error {
            return message(for: validationError)
        }
        switch error {
        case let validationError as AIRemoteEndpointValidationError:
            return message(for: validationError)
        case OpenAICompatibleProviderError.missingCredential:
            if let configuration,
               AIRemoteEndpointPolicy.isOpenAIPlatformEndpoint(
                   configuration: configuration
               ) {
                return String(localized: "ai_error_missing_openai_platform_key")
            }
            return String(localized: "ai_error_missing_key")
        case OpenAICompatibleProviderError.missingGenerationModel:
            return String(localized: "ai_error_missing_model")
        case OpenAICompatibleProviderError.requestFailed(let statusCode, _):
            return String(
                format: String(localized: "ai_error_http_status_format"),
                statusCode
            )
        case OpenAICompatibleProviderError.invalidResponse:
            return String(localized: "ai_error_models_response")
        case MusicIntelligenceError.timedOut:
            return String(localized: "ai_error_timeout")
        case MusicIntelligenceError.unavailable(.regionRestricted):
            return String(localized: "ai_error_region_restricted")
        case is AICredentialStoreError:
            return String(localized: "ai_error_keychain")
        default:
            return String(localized: "ai_error_connection")
        }
    }

    private static func message(for error: AIRemoteEndpointValidationError) -> String {
        switch error {
        case .insecureLocalHTTPRequiresConsent:
            return String(localized: "ai_error_local_http_consent")
        case .insecurePublicHTTP:
            return String(localized: "ai_error_public_http")
        case .unsupportedCapability:
            return String(localized: "ai_error_unsupported_capability")
        default:
            return String(localized: "ai_error_invalid_url")
        }
    }
}

// 电视端不走这套 `Form` 界面:tvOS 有自己的 `TVAISettingsView`(面板行 + 10ft 字号),
// 这里的分组表在 1920 宽的画面上会把标题和控件甩到左右两端。上面的
// `AISettingsEditorModel` 仍然全平台共用。
#if !os(tvOS)
enum AIServiceSelection: Hashable {
    case builtIn, provider(UUID), baiduTranslate
}

extension AISettingsEditorModel {
    var serviceNeedingListeningConsent: AIServiceSelection? {
        if servicePreferences.primuseAI == .enabled,
           draftProviderSet.asksBuiltInFirst(for: .recommendations, relayEnabled: prefersPrimuseAI) {
            return needsBuiltInConsentBeforeChoosing || servicePreferences.primuseListeningConsent ? nil : .builtIn
        }
        guard !listeningContextConsent, let service = draftProviderSet.routedProviders(for: .recommendations).first,
              service.backend != .appleOnDevice else { return nil }
        return .provider(service.id)
    }
}

struct AIDefaultServiceMenu: View {
    let editor: AISettingsEditorModel

    var body: some View {
        Button { editor.chooseAutomatic() } label: {
            AIMenuChoiceLabel(title: String(localized: "ai_recommendation_refresh_automatic"),
                              detail: editor.servicePreferences.automatic ? editor.defaultEngineTitle : nil,
                              isSelected: editor.servicePreferences.automatic)
        }
        Section {
            if let apple = editor.appleProvider { choice(apple) }
            if editor.servicePreferences.primuseAI == .enabled {
                Button { editor.chooseDefaultEngine(.builtIn) } label: {
                    AIMenuChoiceLabel(title: String(localized: "ai_settings_engine_builtin"),
                                      isSelected: !editor.servicePreferences.automatic && editor.defaultEngine == .builtIn)
                }
            }
            ForEach(editor.draftProviderSet.providers.filter { $0.backend != .appleOnDevice }) { choice($0) }
        }
    }

    private func choice(_ provider: AIRemoteProviderConfiguration) -> some View {
        let state = editor.setupState(for: provider)
        return Button { editor.chooseDefaultEngine(.provider(provider.id)) } label: {
            AIMenuChoiceLabel(
                title: editor.providerTitle(provider),
                detail: state != .ready ? state?.localizedTitle : (provider.backend == .remote ? provider.generationModel : nil),
                isSelected: !editor.servicePreferences.automatic && editor.defaultEngine == .provider(provider.id)
            )
        }
    }
}

struct AIServiceMenu: View {
    let intelligence: MusicIntelligenceService // 导航栏菜单里用，由调用方传入
    let editor: AISettingsEditorModel
    let selection: AIServiceSelection
    let choose: (AIServiceSelection) -> Void

    var body: some View {
        if let apple = editor.appleProvider { choice(apple) }
        if editor.servicePreferences.primuseAI != .removed {
            Button { choose(.builtIn) } label: {
                AIMenuChoiceLabel(title: String(localized: "ai_settings_engine_builtin"),
                                  detail: editor.prefersPrimuseAI ? String(localized: "ai_primary_provider") : nil,
                                  isSelected: selection == .builtIn)
            }
        }
        ForEach(editor.draftProviderSet.providers.filter { $0.backend != .appleOnDevice }) { choice($0) }
        Section {
            Button { choose(.baiduTranslate) } label: {
                AIMenuChoiceLabel(title: String(localized: "baidu_translate_title"),
                                  detail: String(localized: BaiduTranslateAccount.shared.isConfigured
                                      ? "baidu_translate_menu_detail" : "baidu_translate_menu_detail_needs_setup"),
                                  isSelected: selection == .baiduTranslate)
            }
        }
        Section {
            Menu {
                if editor.servicePreferences.primuseAI == .removed {
                    Button("ai_settings_engine_builtin") { editor.addPrimuseAI { choose(.builtIn) } }
                }
                let presets = AIProviderPreset.catalog(for: intelligence.regionAvailability.context.region)
                ForEach([.custom] + presets.filter { $0 != .appleOnDevice }, id: \.self) { preset in
                    Button(preset.localizedTitle) {
                        editor.addProvider()
                        editor.applyProviderPreset(preset)
                        choose(.provider(editor.selectedProviderID))
                    }
                }
            } label: { Label("ai_add_provider", systemImage: "plus") }
        }
    }

    private func choice(_ provider: AIRemoteProviderConfiguration) -> some View {
        let state = editor.setupState(for: provider)
        let isDefault = editor.defaultEngine == .provider(provider.id)
        return Button { choose(.provider(provider.id)) } label: {
            AIMenuChoiceLabel(title: editor.providerTitle(provider),
                              detail: isDefault ? String(localized: "ai_primary_provider") : (state != .ready ? state?.localizedTitle : nil),
                              isSelected: selection == .provider(provider.id))
        }
    }
}

struct AISettingsView: View {
    /// 「功能」管每个功能交给谁,「服务」管每项服务怎么连。
    private enum Tab: Hashable {
        case features
        case services
    }

    private typealias ServiceSelection = AIServiceSelection

    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var editor = AISettingsEditorModel()
    @State private var tab: Tab = .features
    @State private var serviceSelection: ServiceSelection?
    @State private var showsRemoveProviderConfirmation = false
    @State private var showsManualModelEntry = false
    @State private var manualModelDraft = ""
    /// 歌词翻译开关与「歌词」设置页同源。
    @State private var lyricsTranslation = LyricsTranslationSettingsStore.shared
    @State private var lyricsRomanization = LyricsRomanizationSettingsStore.shared
    /// 「为你」由 AI 整理的开关与全部意图页同源。
    @State private var listeningIntents = ListeningIntentService.shared
    /// 首页「为你推荐」的推荐单位:歌曲 / 专辑 / 混合。
    @AppStorage(AIRecommendationUnit.storageKey)
    private var recommendationUnitRawValue = AIRecommendationUnit.defaultUnit.rawValue
    /// 场景推荐多久重新问一次智能服务。
    @AppStorage(AIRecommendationRefreshInterval.storageKey)
    private var recommendationRefreshRawValue = AIRecommendationRefreshInterval.defaultInterval.rawValue
    @Environment(\.settingsFocusedAnchor) private var focusedSettingsAnchor

    /// 设置搜索要定位到这些项目时,先切到「服务」栏。
    private static let serviceAnchors: Set<String> = [
        "intelligence.relayTest", "intelligence.privacy", "intelligence.quota",
        "intelligence.apple", "intelligence.externalPrivacy",
        "intelligence.providers",
        "intelligence.addProvider",
        "intelligence.baiduTranslate",
    ]

    var body: some View {
        Form {
            if !intelligence.shouldExposeRemoteConfiguration,
               intelligence.regionAvailability.isRefreshing {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("ai_region_checking")
                    }
                }
            } else if !intelligence.shouldExposeRemoteConfiguration {
                Section {
                    ContentUnavailableView(
                        "ai_region_unavailable_title",
                        systemImage: "globe.asia.australia.fill",
                        description: Text("ai_region_unavailable_description")
                    )
                }
            } else {
                tabPicker
                switch tab {
                case .features:
                    defaultEngineSection
                    automaticFeatureSection
                    onDemandFeatureSection
                case .services:
                    switch resolvedServiceSelection {
                    case .builtIn:
                        builtInServiceSection
                            .onAppear { if serviceSelection == nil { serviceSelection = .builtIn } }
                        privacySection
                        builtInQuotaSection
                        primuseRelayConnectionSection
                        Section {
                            Button("ai_remove_provider", systemImage: "trash", role: .destructive) {
                                showsRemoveProviderConfirmation = true
                            }
                            .confirmationDialog("ai_remove_provider", isPresented: $showsRemoveProviderConfirmation) {
                                Button("ai_remove_provider", role: .destructive) {
                                    editor.setPrimuseAI(.removed)
                                    serviceSelection = nil
                                }
                                Button("cancel", role: .cancel) {}
                            }
                        }
                    case .provider:
                        providerHeaderSection
                        providerSection
                        if editor.draftConfiguration.backend == .remote { modelSection }
                        actionSection
                        providerManagementSection
                        if editor.draftConfiguration.backend == .remote { providerPrivacySection }
                    case .baiduTranslate:
                        BaiduTranslateSettingsSections()
                    }
                }
            }
        }
        .onAppear(perform: followFocusedSetting)
        .onChange(of: focusedSettingsAnchor) { _, _ in followFocusedSetting() }
        .navigationTitle("ai_settings_title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if tab == .services, intelligence.shouldExposeRemoteConfiguration {
                    serviceSwitcher
                }
            }
        }
        .onChange(of: intelligence.settingsStore.revision) {
            editor.adoptStoredConsent(from: intelligence)
        }
        .task {
            await editor.load(using: intelligence)
            followFocusedSetting()
        }
        #if DEBUG
        .task {
            // 取证用：`PRIMUSE_DEBUG_SHEET=aiConsent` 打开智能功能设置后直接弹出内置 AI 同意页
            // (`aiConsentDetails` 再滚到各功能会发送什么)。
            guard ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_SHEET"]?.hasPrefix("aiConsent") == true else { return }
            try? await Task.sleep(for: .seconds(2))
            editor.pendingBuiltInConsent = BuiltInAIConsentRequest()
        }
        #endif
        .builtInAIConsentSheet($editor.pendingBuiltInConsent)
        .alert("ai_model_add", isPresented: $showsManualModelEntry) {
            TextField("ai_model_name_prompt", text: $manualModelDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("cancel", role: .cancel) { manualModelDraft = "" }
            Button("add") {
                editor.addModel(manualModelDraft)
                manualModelDraft = ""
            }
        }
    }

    private var tabPicker: some View {
        Section {
            Picker("ai_settings_title", selection: $tab) {
                Text("ai_settings_tab_features").tag(Tab.features)
                Text("ai_settings_tab_services").tag(Tab.services)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("ai.settings.tab")
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }

    private func followFocusedSetting() {
        guard let focusedSettingsAnchor,
              focusedSettingsAnchor.hasPrefix("intelligence.") else { return }
        if Self.serviceAnchors.contains(focusedSettingsAnchor) {
            if ["intelligence.relayTest", "intelligence.privacy", "intelligence.quota"].contains(focusedSettingsAnchor) {
                serviceSelection = .builtIn
            } else if focusedSettingsAnchor == "intelligence.apple", let apple = editor.appleProvider {
                showService(.provider(apple.id))
            } else if focusedSettingsAnchor == "intelligence.externalPrivacy",
                      let service = editor.draftProviderSet.providers.first(where: { $0.backend != .appleOnDevice || $0.allowsPrivateCloudComputeFallback }) {
                showService(.provider(service.id))
            } else if focusedSettingsAnchor == "intelligence.baiduTranslate" {
                serviceSelection = .baiduTranslate
            }
            tab = .services
        } else {
            tab = .features
        }
    }

    // MARK: 功能

    private var defaultEngineSection: some View {
        Section {
            LabeledContent {
                Menu {
                    AIDefaultServiceMenu(editor: editor)
                } label: {
                    menuValueLabel(editor.defaultEngineTitle)
                }
            } label: {
                SettingsInfoLabel("ai_default_engine_label") {
                    Text("ai_default_engine_footer")
                }
            }
            .settingsAnchor("intelligence.relay")
            .accessibilityIdentifier("ai.settings.defaultEngine")

            builtInConsentPendingRow
            if !editor.prefersPrimuseAI, editor.draftProviderSet.primaryProvider.backend == .appleOnDevice,
               let note = editor.appleStatus {
                Label(note, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
            }
            if editor.draftProviderSet.providers.contains(where: { $0.backend != .appleOnDevice }) || editor.prefersPrimuseAI {
                Toggle("ai_fallback_enabled", isOn: editor.fallbackBinding)
                    .settingsAnchor("intelligence.fallback")
            }
        }
    }

    private var automaticFeatureSection: some View {
        Section {
            Toggle("ai_enable_recommendations", isOn: editor.recommendationsBinding.animation())
                .settingsAnchor("intelligence.recommendations")
            Picker("ai_recommendation_unit", selection: $recommendationUnitRawValue) {
                ForEach([AIRecommendationUnit.songs, .albums, .mixed], id: \.self) { unit in
                    Text(verbatim: unit.localizedTitle).tag(unit.rawValue)
                }
            }
            .settingsAnchor("intelligence.recommendationUnit")
            Picker("ai_recommendation_refresh_interval", selection: $recommendationRefreshRawValue) {
                ForEach(AIRecommendationRefreshInterval.pickerCases, id: \.self) { interval in
                    Text(verbatim: interval.displayTitle(
                        automatic: intelligence.automaticRecommendationRefreshInterval
                    )).tag(interval.rawValue)
                }
            }
            .settingsAnchor("intelligence.recommendationRefresh")
            if editor.recommendationsEnabled {
                routeRow(.recommendations)
                if let service = editor.serviceNeedingListeningConsent {
                    Button("ai_recommendation_status_needs_consent", systemImage: "hand.raised") { showService(service) }
                        .font(.footnote)
                }
            }

            Toggle("ai_enable_semantic_search", isOn: editor.semanticSearchBinding.animation())
                .settingsAnchor("intelligence.semanticSearch")
            if editor.semanticSearchEnabled {
                routeRow(.semanticSearch)
            }

            Toggle("lyrics_translation_enabled", isOn: $lyricsTranslation.isEnabled.animation())
                .settingsAnchor("intelligence.lyricsTranslation")
            if lyricsTranslation.isEnabled {
                Picker("lyrics_translation_mode", selection: $lyricsTranslation.mode.animation()) {
                    Text("lyrics_translation_mode_system")
                        .tag(LyricsTranslationMode.system)
                    Text("lyrics_translation_mode_intelligent")
                        .tag(LyricsTranslationMode.intelligentWithSystemFallback)
                    Text("lyrics_translation_mode_baidu")
                        .tag(LyricsTranslationMode.baidu)
                }
                if lyricsTranslation.mode == .intelligentWithSystemFallback {
                    routeRow(.lyricsTranslation)
                    LyricsAITranslationReadinessRow(linksToIntelligenceSettings: false)
                }
                if lyricsTranslation.mode == .baidu {
                    Button {
                        showService(.baiduTranslate)
                    } label: {
                        LabeledContent {
                            Text(BaiduTranslateAccount.shared.isConfigured
                                 ? "baidu_translate_status_ready" : "baidu_translate_status_needs_setup")
                                .font(.caption)
                                .foregroundStyle(BaiduTranslateAccount.shared.isConfigured ? Color.secondary : Color.orange)
                        } label: {
                            Label("baidu_translate_title", systemImage: "character.bubble")
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }

            // 和歌词设置里「罗马音 › 生成方式」是同一个设置；打开后在这里选由谁生成。
            Toggle("lyrics_romanization_use_intelligent", isOn: lyricsRomanizationIntelligentBinding.animation())
                .settingsAnchor("intelligence.lyricsRomanization")
            if lyricsRomanizationIntelligentBinding.wrappedValue {
                routeRow(.lyricsRomanization)
                LyricsAIRomanizationReadinessRow(linksToIntelligenceSettings: false)
            }

            Toggle("listening_intent_ai_toggle", isOn: listeningIntentCurationBinding.animation())
            if listeningIntents.isAICurationEnabled {
                routeRow(.listeningIntents)
            }
        } header: {
            SettingsInfoHeader("ai_capability_section") {
                Text("ai_recommendation_unit_footer")
                Text("ai_recommendation_refresh_footer")
                Text("ai_settings_lyrics_translation_footer")
            }
        }
    }

    private var listeningIntentCurationBinding: Binding<Bool> {
        Binding(
            snapshot: listeningIntents.isAICurationEnabled,
            set: { listeningIntents.setAICurationEnabled($0) }
        )
    }

    /// 打开 = 自动生成罗马音并交给智能功能；关掉 = 改回本机生成（自动生成本身不关）。
    private var lyricsRomanizationIntelligentBinding: Binding<Bool> {
        Binding(
            snapshot: lyricsRomanization.isAutoGenerationEnabled && lyricsRomanization.method == .intelligent,
            set: { enabled in
                if enabled {
                    lyricsRomanization.isAutoGenerationEnabled = true
                    lyricsRomanization.method = .intelligent
                } else if lyricsRomanization.method == .intelligent {
                    lyricsRomanization.method = .local
                }
            }
        )
    }

    private var onDemandFeatureSection: some View {
        Section {
            routeRow(.tagCleanup, title: AIFeature.tagCleanup.localizedTitle)
                .settingsAnchor("intelligence.routes")
            routeRow(.songDiscovery, title: AIFeature.songDiscovery.localizedTitle)
            routeRow(.libraryInsight, title: AIFeature.libraryInsight.localizedTitle)
            routeRow(.spokenChapters, title: AIFeature.spokenChapters.localizedTitle)
            routeRow(.listeningMood, title: AIFeature.listeningMood.localizedTitle)
        } header: {
            SettingsInfoHeader("ai_features_on_demand_section") {
                Text("ai_features_on_demand_footer")
            }
        }
    }

    /// 一个功能交给谁。开关下面的那种标题是「由谁处理」,按需功能直接用功能名。
    private func routeRow(_ feature: AIFeature, title: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            LabeledContent {
                Menu {
                    AIFeatureRouteMenuItems(editor: editor, feature: feature)
                } label: {
                    menuValueLabel(editor.routeTitle(for: feature))
                }
            } label: {
                Text(verbatim: title ?? String(localized: "ai_route_label"))
            }
            if let note = editor.routeNote(for: feature) {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .accessibilityIdentifier("ai.settings.route.\(feature.rawValue)")
    }

    private func menuValueLabel(_ value: String) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: value)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .truncationMode(.middle)
                .frame(maxWidth: 150, alignment: .trailing)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(.secondary)
    }

    private var disclosureChevron: some View {
        Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
    }

    @ViewBuilder
    private var builtInConsentPendingRow: some View {
        if editor.didLoad, editor.draftUsesBuiltIn, editor.needsBuiltInConsentBeforeChoosing {
            BuiltInAIConsentPendingRow {
                editor.pendingBuiltInConsent = BuiltInAIConsentRequest()
            }
        }
    }

    private var privacySection: some View {
        Section {
            Button {
                editor.pendingBuiltInConsent = BuiltInAIConsentRequest()
            } label: {
                LabeledContent("ai_consent_privacy_row") {
                    HStack(spacing: 6) {
                        Text(intelligence.settingsStore.hasBuiltInAIConsent
                             ? LocalizedStringKey("ai_consent_status_agreed")
                             : LocalizedStringKey("ai_consent_status_not_agreed"))
                        disclosureChevron
                    }
                    .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ai.settings.builtInConsent")
            Toggle("ai_listening_context_consent", isOn: editor.primuseListeningBinding)
        } header: {
            Text("ai_privacy_section").settingsAnchor("intelligence.privacy")
        }
    }

    // MARK: 服务

    private var resolvedServiceSelection: ServiceSelection {
        switch serviceSelection {
        case .builtIn where editor.servicePreferences.primuseAI != .removed:
            return .builtIn
        case .baiduTranslate:
            return .baiduTranslate
        case .provider(let id) where editor.provider(id) != nil:
            return .provider(id)
        default:
            return editor.prefersPrimuseAI ? .builtIn : .provider(editor.selectedProviderID)
        }
    }

    private func showService(_ selection: ServiceSelection) {
        if case .provider(let id) = selection {
            editor.selectProvider(id)
        }
        serviceSelection = selection
        tab = .services
    }

    private var currentServiceTitle: String {
        switch resolvedServiceSelection {
        case .builtIn:
            return String(localized: "ai_settings_engine_builtin")
        case .provider:
            return editor.providerTitle(editor.draftConfiguration)
        case .baiduTranslate:
            return String(localized: "baidu_translate_title")
        }
    }

    private var serviceSwitcher: some View {
        Menu {
            AIServiceMenu(intelligence: intelligence, editor: editor, selection: resolvedServiceSelection, choose: showService)
        } label: {
            HStack(spacing: 3) {
                Text(verbatim: editor.compactTitle(currentServiceTitle, limit: 13))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
            }
            .frame(maxWidth: 110)
        }
        .accessibilityLabel(Text("ai_service_switcher"))
        .accessibilityValue(Text(verbatim: currentServiceTitle))
        .accessibilityIdentifier("ai.settings.serviceSwitcher")
    }

    /// 服务页最上面:是谁、配到哪一步、正在用于哪些功能。
    private func serviceHeader(
        title: String,
        systemImage: String,
        state: AIProviderSetupState?,
        usage: [String]
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 38, height: 38)
                .background(
                    Color.accentColor.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10)
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.headline)
                if let state {
                    Text(verbatim: state.localizedTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(providerStateColor(state))
                }
                ForEach(usage, id: \.self) { line in
                    Text(verbatim: line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    /// 别的功能用不到它时,缺密钥不算问题,不用橙色催。
    private func providerStateColor(_ state: AIProviderSetupState) -> Color {
        switch state {
        case .ready:
            return .green
        case .needsAPIKey, .needsModel:
            return editor.defaultEngine == .provider(editor.selectedProviderID)
                ? .orange : .secondary
        case .disabled:
            return .secondary
        }
    }

    private var builtInServiceSection: some View {
        Section {
            serviceHeader(
                title: String(localized: "ai_primuse_relay_name"),
                systemImage: "sparkles",
                state: nil,
                usage: editor.usageLines(forProvider: nil)
            )
            Toggle("ai_provider_enabled", isOn: editor.primuseRelayBinding)
            if editor.defaultEngine != .builtIn, editor.servicePreferences.primuseAI == .enabled {
                Button("ai_set_primary", systemImage: "star") {
                    withAnimation { editor.chooseDefaultEngine(.builtIn) }
                }
            }
            builtInConsentPendingRow
            if !PrimuseAIRelayClient.isSupportedOnCurrentDevice {
                Label("ai_primuse_relay_unsupported", systemImage: "exclamationmark.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 内置 AI 的额度:套餐和来源、活动或内测加量、各功能今天(和本月)还剩多少。
    /// 打开时读一次,之后每次调用的回复都会把对应那一行换成最新的。
    @ViewBuilder
    private var builtInQuotaSection: some View {
        Group {
            let quota = intelligence.builtInQuota
            Section {
                if let status = BuiltInAIQuotaText.status(intelligence.builtInQuotaAccess) {
                    Text(verbatim: status)
                        .foregroundStyle(.secondary)
                } else if let overview = quota.overview {
                    let plan = BuiltInAIQuotaText.plan(overview)
                    if !plan.isEmpty {
                        LabeledContent("ai_quota_plan") {
                            Text(verbatim: plan)
                        }
                    }
                    if let banner = BuiltInAIQuotaText.bonusBanner(overview) {
                        Label {
                            Text(verbatim: banner)
                        } icon: {
                            Image(systemName: "gift")
                        }
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                    }
                    ForEach(overview.orderedFeatures(preferredOrder: BuiltInAIQuotaText.featureOrder)) { feature in
                        quotaRow(
                            title: BuiltInAIQuotaText.title(for: feature),
                            counter: feature.today,
                            detail: BuiltInAIQuotaText.detail(for: feature)
                        )
                    }
                    if let today = overview.today {
                        quotaRow(
                            title: String(localized: "ai_quota_total_today"),
                            counter: today,
                            detail: overview.month.map {
                                String(localized: "ai_quota_month_remaining \($0.remaining) \($0.limit)")
                            }
                        )
                    }
                } else if quota.isLoading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("ai_quota_loading")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("ai_quota_unavailable")
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("ai_quota_section")
                    Spacer()
                    Button {
                        Task { await intelligence.refreshBuiltInQuota(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel(Text("ai_quota_refresh"))
                    .disabled(quota.isLoading || !intelligence.canRefreshBuiltInQuota)
                }
            } footer: {
                Text(verbatim: BuiltInAIQuotaText.footer(quota.overview))
            }
            .settingsAnchor("intelligence.quota")
            .accessibilityIdentifier("ai.quota.section")
            .task(id: intelligence.canRefreshBuiltInQuota) {
                await intelligence.refreshBuiltInQuota()
            }
        }
    }

    private func quotaRow(title: String, counter: BuiltInAIQuotaCounter, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: title)
                Spacer(minLength: 12)
                Text(verbatim: BuiltInAIQuotaText.remaining(counter))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(counter.isExhausted ? Color.red : Color.secondary)
            }
            ProgressView(value: counter.fractionUsed)
                .tint(counter.isExhausted ? Color.red : Color.accentColor)
            if let detail {
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// 内置 AI 的连接测试与结果。
    private var primuseRelayConnectionSection: some View {
        Section {
            Button {
                Task { await editor.testPrimuseRelayConnection(using: intelligence) }
            } label: {
                HStack(spacing: 8) {
                    if editor.isTestingPrimuseRelay {
                        ProgressView()
                    } else {
                        Image(systemName: "network")
                    }
                    Text("ai_primuse_relay_test_connection")
                }
                .settingsAnchor("intelligence.relayTest")
            }
            .disabled(!editor.canTestPrimuseRelayConnection)

            if editor.primuseRelayConnectionPresentation != .notTested {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: primuseRelayConnectionIcon)
                        .foregroundStyle(primuseRelayConnectionColor)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: editor.primuseRelayConnectionTitle)
                            .font(.subheadline.weight(.semibold))
                        if let detail = editor.primuseRelayConnectionDetail {
                            Text(verbatim: detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("ai_connection_section")
        }
    }

    private var providerHeaderSection: some View {
        Section {
            serviceHeader(
                title: editor.providerTitle(editor.draftConfiguration),
                systemImage: editor.draftConfiguration.backend == .remote ? "key.horizontal" : "apple.logo",
                state: editor.draftConfiguration.backend == .appleOnDevice && editor.appleStatus != nil
                    ? nil : editor.setupState(for: editor.draftConfiguration),
                usage: editor.usageLines(forProvider: editor.selectedProviderID)
            )
            if editor.draftConfiguration.backend == .appleOnDevice, let note = editor.appleStatus {
                Label(note, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .settingsAnchor("intelligence.providers")
        .settingsAnchor("intelligence.apple")
    }

    private var providerManagementSection: some View {
        let providerID = editor.selectedProviderID
        return Section {
            Toggle("ai_provider_enabled", isOn: editor.providerEnabledBinding(providerID))
            if editor.defaultEngine != .provider(providerID) {
                Button("ai_set_primary", systemImage: "star") {
                    withAnimation { editor.chooseDefaultEngine(.provider(providerID)) }
                }
            }
            if editor.draftConfiguration.backend != .appleOnDevice, editor.draftProviderSet.providers.count > 1 {
                Button("ai_remove_provider", systemImage: "trash", role: .destructive) {
                    showsRemoveProviderConfirmation = true
                }
                // 挂在按钮上才从这一行弹出;挂在整页上,iOS 26 起会锚到页面顶部或底部。
                .confirmationDialog(
                    "ai_remove_provider_confirm",
                    isPresented: $showsRemoveProviderConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("ai_remove_provider", role: .destructive) {
                        editor.removeSelectedProvider()
                    }
                    Button("cancel", role: .cancel) {}
                }
            }
        } header: {
            SettingsInfoHeader("ai_service_manage_section") {
                Text("ai_fallback_footer")
            }
        }
    }

    private var providerSection: some View {
        Section {
            if editor.draftConfiguration.backend != .appleOnDevice {
                Picker("ai_provider_preset", selection: editor.providerPresetBinding) {
                    ForEach(visibleProviderPresets, id: \.self) { preset in
                        Text(preset.localizedTitle).tag(preset)
                    }
                }
            }

            if editor.selectedProviderPreset == .custom {
                TextField(
                    "ai_provider_name",
                    text: editor.configurationBinding(\.displayName)
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                TextField(
                    "ai_base_url",
                    text: editor.configurationBinding(
                        \.baseURL,
                        clearModels: true,
                        updatesProviderPreset: true
                    )
                )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Picker("ai_compatibility_mode", selection: editor.compatibilityModeBinding) {
                    ForEach(AIProviderCompatibilityMode.allCases, id: \.self) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }
            } else if editor.draftConfiguration.backend == .remote {
                LabeledContent("ai_service_address") {
                    Text(verbatim: editor.draftConfiguration.baseURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }

            if editor.draftConfiguration.backend == .appleOnDevice {
                Toggle("ai_apple_cloud_fallback", isOn: editor.configurationBinding(\.allowsPrivateCloudComputeFallback))
            }
            if editor.draftConfiguration.backend == .applePrivateCloudCompute
                || (editor.draftConfiguration.backend == .appleOnDevice && editor.draftConfiguration.allowsPrivateCloudComputeFallback) {
                Toggle("ai_remote_consent", isOn: editor.consentBinding).settingsAnchor("intelligence.externalPrivacy")
                Toggle("ai_listening_context_consent", isOn: editor.listeningContextConsentBinding)
            }

            if editor.draftConfiguration.backend.requiresAPIKey {
                SecureField(editor.apiKeyTitle, text: editor.apiKeyBinding)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if editor.hasStoredAPIKeyForDraft && editor.apiKeyDraft.isEmpty {
                    Label("ai_api_key_stored", systemImage: "checkmark.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            // 订阅不含 API 用量、要单独计费,这条直接摆出来;发送范围的说明在下面隐私分区的圈问号里。
            if editor.usesOpenAIPlatformAPI {
                Text("ai_openai_platform_billing_footer")
            }
        }
    }

    private var modelSection: some View {
        Section {
            AIModelSelectionField(
                title: String(localized: "ai_default_model"),
                text: editor.configurationBinding(\.generationModel),
                models: editor.availableModels
            )
            ForEach(editor.additionalModels, id: \.self) { model in
                Text(verbatim: model)
                    .contextMenu {
                        Button("ai_model_make_default", systemImage: "star") {
                            editor.makeDefaultModel(model)
                        }
                        Button("ai_model_remove", systemImage: "trash", role: .destructive) {
                            editor.removeAdditionalModel(model)
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button("ai_model_remove", systemImage: "trash", role: .destructive) { // crash-pattern: allow swipe-destructive-deferred 当场从草稿里删
                            editor.removeAdditionalModel(model)
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button("ai_model_make_default", systemImage: "star") {
                            editor.makeDefaultModel(model)
                        }
                        .tint(.accentColor)
                    }
            }
            addModelControl

            if editor.draftConfiguration.supportsEmbeddings {
                AIModelSelectionField(
                    title: String(localized: "ai_embedding_model"),
                    text: editor.configurationBinding(\.embeddingModel),
                    models: editor.availableModels
                )
            } else {
                Label("ai_embedding_unsupported", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await editor.fetchModels(using: intelligence) }
            } label: {
                HStack {
                    Label("ai_fetch_models", systemImage: "arrow.triangle.2.circlepath")
                    if editor.isFetchingModels {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(!editor.canFetchModels)

            statusView(onlyModelStatus: true)
        } header: {
            SettingsInfoHeader("ai_models_section") {
                Text("ai_models_routing_footer")
            }
        }
    }

    /// 拉过在线模型就从里面挑,也能手动输入。
    @ViewBuilder
    private var addModelControl: some View {
        if editor.addableModels.isEmpty {
            Button {
                manualModelDraft = ""
                showsManualModelEntry = true
            } label: {
                Label("ai_model_add", systemImage: "plus")
            }
        } else {
            Menu {
                ForEach(editor.addableModels) { model in
                    Button(model.id) { editor.addModel(model.id) }
                }
                Divider()
                Button("ai_model_add_manual") {
                    manualModelDraft = ""
                    showsManualModelEntry = true
                }
            } label: {
                Label("ai_model_add", systemImage: "plus")
            }
        }
    }

    private var providerPrivacySection: some View {
        Section {
            Toggle("ai_remote_consent", isOn: editor.consentBinding).settingsAnchor("intelligence.externalPrivacy")
            Toggle("ai_listening_context_consent", isOn: editor.listeningContextConsentBinding)
            Toggle(
                "ai_allow_insecure_local_http",
                isOn: editor.configurationBinding(
                    \.allowInsecureLocalHTTP,
                    clearModels: true,
                    autoSaveDelayNanoseconds: 0
                )
            )
        } header: {
            SettingsInfoHeader("ai_privacy_section") {
                Text("ai_provider_footer")
                Text("ai_key_sync_footer")
            }
        }
    }

    private var actionSection: some View {
        Section {
            Button {
                Task { await editor.testConnection(using: intelligence) }
            } label: {
                Label("ai_test_connection", systemImage: "network")
            }
            .disabled(!editor.canTestConnection)

            if editor.hasStoredAPIKeyForDraft {
                Button("ai_delete_current_api_key", role: .destructive) {
                    Task { await editor.deleteCurrentAPIKey(using: intelligence) }
                }
                .disabled(editor.isWorking || editor.isFetchingModels)
            }

            statusView(onlyModelStatus: false)
        }
    }

    @ViewBuilder
    private func statusView(onlyModelStatus: Bool) -> some View {
        switch editor.status {
        case .idle:
            EmptyView()
        case .saving where !onlyModelStatus:
            HStack {
                ProgressView()
                Text("ai_saving_changes")
            }
        case .modelsLoaded(let count) where onlyModelStatus:
            Label(
                String(format: String(localized: "ai_models_loaded_format"), count),
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green)
        case .modelsEmpty where onlyModelStatus:
            Label("ai_models_empty", systemImage: "info.circle")
                .foregroundStyle(.secondary)
        case .saved where !onlyModelStatus:
            Label("ai_settings_saved", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .connectionSucceeded where !onlyModelStatus:
            Label("ai_connection_success", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let message, .models) where onlyModelStatus:
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        case .failed(let message, .settings) where !onlyModelStatus:
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        default:
            EmptyView()
        }
    }

    private var primuseRelayConnectionIcon: String {
        switch editor.primuseRelayConnectionPresentation {
        case .notTested:
            return "questionmark.circle"
        case .testing:
            return "arrow.triangle.2.circlepath"
        case .success:
            return "checkmark.circle.fill"
        case .degraded:
            return "arrow.down.right.circle.fill"
        case .failure:
            return "exclamationmark.triangle.fill"
        }
    }

    private var primuseRelayConnectionColor: Color {
        switch editor.primuseRelayConnectionPresentation {
        case .success:
            return .green
        case .degraded:
            return .orange
        case .failure:
            return .red
        case .notTested, .testing:
            return .secondary
        }
    }

    private var visibleProviderPresets: [AIProviderPreset] {
        var presets = [AIProviderPreset.custom]
        presets.append(contentsOf: AIProviderPreset.catalog(
            for: intelligence.regionAvailability.context.region
        ).filter { $0 != .appleOnDevice })
        return presets
    }
}

/// 功能可跟随默认服务，或单独指定服务和模型。
/// iPhone 与 Mac 的设置页共用。
struct AIFeatureRouteMenuItems: View {
    let editor: AISettingsEditorModel
    let feature: AIFeature

    var body: some View {
        Button {
            editor.setRoute(nil, for: feature)
        } label: {
            AIMenuChoiceLabel(
                title: String(
                    format: String(localized: "ai_route_follow_default_format"),
                    editor.defaultEngineTitle
                ),
                isSelected: editor.route(for: feature) == nil
            )
        }
        if let apple = editor.appleProvider, apple.isEnabled {
            Button {
                editor.route(feature, to: apple, model: "")
            } label: {
                AIMenuChoiceLabel(title: editor.providerTitle(apple), isSelected: editor.route(for: feature)?.providerID == apple.id)
            }
        }
        if editor.servicePreferences.primuseAI == .enabled {
            Button {
                editor.setRoute(.builtIn, for: feature)
            } label: {
                AIMenuChoiceLabel(title: String(localized: "ai_settings_engine_builtin"), isSelected: editor.route(for: feature) == .builtIn)
            }
        }
        ForEach(editor.routableProviders.filter { $0.backend != .appleOnDevice }) { provider in
            Section(sectionTitle(provider)) {
                let models = editor.routeModels(for: provider, feature: feature)
                if models.isEmpty {
                    Button("ai_route_no_model") {}
                        .disabled(true)
                }
                ForEach(models, id: \.self) { model in
                    Button {
                        editor.route(feature, to: provider, model: model)
                    } label: {
                        AIMenuChoiceLabel(
                            title: modelTitle(model, of: provider),
                            isSelected: editor.isRouted(feature, to: provider, model: model)
                        )
                    }
                }
            }
        }
    }

    private func sectionTitle(_ provider: AIRemoteProviderConfiguration) -> String {
        let name = editor.providerTitle(provider)
        guard let state = editor.setupState(for: provider), state != .ready else { return name }
        return "\(name) · \(state.localizedTitle)"
    }

    private func modelTitle(_ model: String, of provider: AIRemoteProviderConfiguration) -> String {
        guard model == provider.generationModel.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return model
        }
        return String(format: String(localized: "ai_route_default_model_format"), model)
    }
}

/// 菜单里可勾选的一项:选中的带勾(macOS 27 起菜单默认不画图标,勾要显式要求)。
/// 第二行文字是副标题。
struct AIMenuChoiceLabel: View {
    let title: String
    var detail: String?
    let isSelected: Bool

    var body: some View {
        if isSelected {
            Label {
                titleLines
            } icon: {
                Image(systemName: "checkmark")
            }
            .labelStyle(.titleAndIcon)
        } else {
            titleLines
        }
    }

    @ViewBuilder
    private var titleLines: some View {
        Text(verbatim: title)
        if let detail {
            Text(verbatim: detail)
        }
    }
}

#endif

extension AIFeature {
    var localizedTitle: String {
        switch self {
        case .recommendations: String(localized: "ai_enable_recommendations")
        case .semanticSearch: String(localized: "ai_enable_semantic_search")
        case .lyricsTranslation: String(localized: "lyrics_translation_title")
        case .listeningIntents: String(localized: "ai_feature_listening_intents")
        case .tagCleanup: String(localized: "ai_feature_tag_cleanup")
        case .songDiscovery: String(localized: "ai_song_discovery_title")
        case .libraryInsight: String(localized: "ai_feature_library_insight")
        case .spokenChapters: String(localized: "chapter_generation_title")
        case .listeningMood: String(localized: "ai_feature_listening_mood")
        case .lyricsRomanization: String(localized: "lyrics_romanization_feature_title")
        }
    }
}

extension AIProviderSetupState {
    var localizedTitle: String {
        switch self {
        case .disabled: String(localized: "ai_provider_state_disabled")
        case .needsAPIKey: String(localized: "ai_provider_state_needs_key")
        case .needsModel: String(localized: "ai_provider_state_needs_model")
        case .ready: String(localized: "ai_provider_state_ready")
        }
    }
}

extension AIProviderPreset {
    var localizedTitle: String {
        switch self {
        case .appleOnDevice: String(localized: "ai_apple_service_name")
        case .applePrivateCloudCompute: "Apple · Private Cloud Compute"
        case .custom: String(localized: "ai_provider_preset_custom")
        case .openAI: String(localized: "ai_provider_preset_openai")
        case .anthropic: String(localized: "ai_provider_preset_anthropic")
        case .gemini: String(localized: "ai_provider_preset_gemini")
        case .deepSeekOpenAI: String(localized: "ai_provider_preset_deepseek")
        case .deepSeekAnthropic: String(localized: "ai_provider_preset_deepseek_anthropic")
        case .qwen: String(localized: "ai_provider_preset_qwen")
        case .zhipu: String(localized: "ai_provider_preset_zhipu")
        case .xiaomiMiMo: String(localized: "ai_provider_preset_xiaomi_mimo")
        case .kimi: String(localized: "ai_provider_preset_kimi")
        case .miniMax: String(localized: "ai_provider_preset_minimax")
        case .volcengineArk: String(localized: "ai_provider_preset_volcengine_ark")
        case .tencentTokenHub: String(localized: "ai_provider_preset_tencent_tokenhub")
        case .baiduQianfan: String(localized: "ai_provider_preset_baidu_qianfan")
        case .stepFun: String(localized: "ai_provider_preset_stepfun")
        case .siliconFlow: String(localized: "ai_provider_preset_siliconflow")
        case .senseNova: String(localized: "ai_provider_preset_sensenova")
        case .agnesAI: String(localized: "ai_provider_preset_agnes")
        case .agnesAIMainland: String(localized: "ai_provider_preset_agnes_mainland")
        case .openRouter: String(localized: "ai_provider_preset_openrouter")
        case .nvidiaNIM: String(localized: "ai_provider_preset_nvidia_nim")
        case .xAI: String(localized: "ai_provider_preset_xai")
        case .mistral: String(localized: "ai_provider_preset_mistral")
        case .groq: String(localized: "ai_provider_preset_groq")
        case .togetherAI: String(localized: "ai_provider_preset_together")
        case .fireworksAI: String(localized: "ai_provider_preset_fireworks")
        }
    }
}

extension AIProviderCompatibilityMode {
    var localizedTitle: String {
        switch self {
        case .openAIResponses: String(localized: "ai_compatibility_openai_responses")
        case .openAIChatCompletions: String(localized: "ai_compatibility_openai_chat")
        case .anthropicMessages: String(localized: "ai_compatibility_anthropic")
        case .geminiGenerateContent: String(localized: "ai_compatibility_gemini")
        }
    }
}

#if !os(tvOS)
private struct AIModelSelectionField: View {
    let title: String
    @Binding var text: String
    let models: [AIProviderModel]

    var body: some View {
        HStack(spacing: 8) {
            TextField("", text: $text, prompt: Text(verbatim: title))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

            if !models.isEmpty {
                Menu {
                    ForEach(models) { model in
                        Button(model.id) { text = model.id }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
            }
        }
    }
}
#endif
