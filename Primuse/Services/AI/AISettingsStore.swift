import Foundation
import Observation
import PrimuseKit
import StoreKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 同步的是用户的选择。系统模型能否使用由每台设备自己判断。
struct AIServicePreferences: Codable, Equatable, Sendable {
    enum Membership: String, Codable, Sendable { case enabled, disabled, removed }
    var primuseAI: Membership = .enabled
    var automatic = false
    var primuseListeningConsent = false

    static func appleProfile(enabled: Bool) -> AIRemoteProviderConfiguration {
        AIProviderPreset.appleOnDevice.applying(to: .init(
            id: UUID(uuidString: "EEBA2DF5-AC11-42D5-9637-B1790FE2D001")!, isEnabled: enabled
        ))
    }

    func prefersPrimuseAI(manual: Bool, apple: AIProviderRuntimeAvailability?) -> Bool {
        guard primuseAI == .enabled else { return false }
        guard automatic else { return manual }
        return apple == .unavailable(.unsupportedDevice)
    }
}

@MainActor
@Observable
final class AISettingsStore {
    private let defaults: UserDefaults
    private let syncsThroughICloud: Bool
    @ObservationIgnored var externalReloadHandler: (() -> Void)?

    private(set) var providerSet: AIRemoteProviderSet
    private(set) var primuseRelayEnabled: Bool
    private(set) var servicePreferences: AIServicePreferences
    private(set) var appleAvailability: AIProviderRuntimeAvailability?
    @ObservationIgnored private var availabilityGeneration: UInt64 = 0
    @ObservationIgnored private var activationTask: Task<Void, Never>?
    private(set) var semanticSearchEnabled: Bool
    private(set) var recommendationsEnabled: Bool
    private(set) var audioTranscriptionEnabled: Bool
    private(set) var hasExplicitRemoteConsent: Bool
    private(set) var hasExplicitListeningContextConsent: Bool
    private(set) var hasExplicitAudioUploadConsent: Bool
    private(set) var hasPersistedSettings: Bool
    /// 最近一次在内置 AI 同意页点同意时的版本,没同意过或撤回了是 0。
    private(set) var builtInConsentVersion: Int
    private(set) var revision: UInt64 = 0

    init(
        defaults: UserDefaults = .standard,
        syncsThroughICloud: Bool? = nil
    ) {
        self.defaults = defaults
        self.syncsThroughICloud = syncsThroughICloud ?? (defaults === UserDefaults.standard)
        let persistedData = defaults.data(forKey: Self.storageKey)
        let loaded = Self.decodeSettings(from: persistedData)
        servicePreferences = loaded.servicePreferences
        providerSet = loaded.providerSet
        primuseRelayEnabled = loaded.primuseRelayEnabled
        semanticSearchEnabled = loaded.semanticSearchEnabled
        recommendationsEnabled = loaded.recommendationsEnabled
        audioTranscriptionEnabled = loaded.audioTranscriptionEnabled
        hasExplicitRemoteConsent = loaded.hasExplicitRemoteConsent
        hasExplicitListeningContextConsent = loaded.hasExplicitListeningContextConsent
        hasExplicitAudioUploadConsent = loaded.hasExplicitAudioUploadConsent
        hasPersistedSettings = persistedData != nil
        builtInConsentVersion = defaults.integer(forKey: Self.builtInConsentKey)
        applyDebugOverrides()

        if self.syncsThroughICloud {
            CloudKVSSync.shared.register(key: Self.storageKey) { [weak self] in
                self?.reloadFromDefaults()
            }
            CloudKVSSync.shared.register(key: Self.builtInConsentKey) { [weak self] in
                self?.reloadBuiltInConsent()
            }
        }
    }

    deinit { activationTask?.cancel() }
}

extension AISettingsStore {
    private struct PersistedSettingsV5: Codable {
        var schemaVersion: Int
        var servicePreferences: AIServicePreferences?
        var providerSet: AIRemoteProviderSet
        var primuseRelayEnabled: Bool
        var semanticSearchEnabled: Bool
        var recommendationsEnabled: Bool
        var audioTranscriptionEnabled: Bool
        var hasExplicitRemoteConsent: Bool
        var hasExplicitListeningContextConsent: Bool
        var hasExplicitAudioUploadConsent: Bool
    }

    private struct PersistedSettingsV4: Codable {
        var schemaVersion: Int
        var providerSet: AIRemoteProviderSet
        var semanticSearchEnabled: Bool
        var recommendationsEnabled: Bool
        var audioTranscriptionEnabled: Bool
        var hasExplicitRemoteConsent: Bool
        var hasExplicitListeningContextConsent: Bool
        var hasExplicitAudioUploadConsent: Bool
    }

    private struct PersistedSettingsV3: Codable {
        var schemaVersion: Int
        var providerSet: AIRemoteProviderSet
        var semanticSearchEnabled: Bool
        var recommendationsEnabled: Bool
        var hasExplicitRemoteConsent: Bool
        var hasExplicitListeningContextConsent: Bool
    }

    private struct PersistedSettingsV2: Codable {
        var schemaVersion: Int
        var providerSet: AIRemoteProviderSet
        var semanticSearchEnabled: Bool
        var hasExplicitRemoteConsent: Bool
    }

    private struct PersistedSettingsV1: Codable {
        var schemaVersion: Int
        var configuration: AIRemoteProviderConfiguration
        var hasExplicitRemoteConsent: Bool
    }

    nonisolated static let storageKey = "ai.settings.v1"
    /// 旧版字段只记录手选的默认项，自动选择和隐私同意分别判断。
    nonisolated static let defaultPrimuseRelayEnabled = false
    /// 自配服务和 Apple 私有云的授权独立于 Primuse AI。
    nonisolated static let defaultRemoteConsent = false
    /// 内置 AI 同意页记下的版本。和智能设置分开存,智能设置整份保存时不会把它写回旧值;
    /// 跟着 iCloud 同步,同意页上写明了同一账号的设备一起生效。
    nonisolated static let builtInConsentKey = "ai.builtIn.consent.v1"
    /// 同意页说明的内容有实质变化(多发了一类数据、换了处理方式)时加一,所有人重新确认一次。
    nonisolated static let currentBuiltInConsentVersion = 1

    var prefersPrimuseAI: Bool {
        servicePreferences.prefersPrimuseAI(manual: primuseRelayEnabled, apple: appleAvailability)
    }

    var primuseAIEnabled: Bool { servicePreferences.primuseAI == .enabled }

    func observeAppleAvailability() {
        #if os(iOS) || os(macOS)
        guard activationTask == nil else { return }
        #if os(iOS)
        let name = UIApplication.didBecomeActiveNotification
        #else
        let name = NSApplication.didBecomeActiveNotification
        #endif
        activationTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: name).map({ _ in true }) {
                guard !Task.isCancelled, let self else { return }
                await self.refreshAppleAvailability()
            }
        }
        #endif
    }

    func refreshAppleAvailability(using client: AppleIntelligenceClient = .live) async {
        availabilityGeneration &+= 1
        let generation = availabilityGeneration
        let state = await client.availability(.appleOnDevice)
        guard generation == availabilityGeneration, state != appleAvailability else { return }
        appleAvailability = state
        plog("AI model availability apple=\(state) automatic=\(servicePreferences.automatic) prefersPrimuseAI=\(prefersPrimuseAI)")
        revision &+= 1
    }

    /// 同意页当前这一版点过同意。没有它,内置 AI 即使选上了也不发任何请求。
    var hasBuiltInAIConsent: Bool {
        servicePreferences.primuseAI != .removed && builtInConsentVersion >= Self.currentBuiltInConsentVersion
    }

    var configuration: AIRemoteProviderConfiguration {
        providerSet.primaryProvider
    }

    /// 同意页上点了同意。
    func recordBuiltInAIConsent() {
        setBuiltInConsentVersion(Self.currentBuiltInConsentVersion)
    }

    /// 撤回同意:内置 AI 的选择留着,但在再次同意之前不发任何请求。
    func withdrawBuiltInAIConsent() {
        setBuiltInConsentVersion(0)
    }

    private func setBuiltInConsentVersion(_ version: Int) {
        guard builtInConsentVersion != version else { return }
        defaults.set(version, forKey: Self.builtInConsentKey)
        builtInConsentVersion = version
        revision &+= 1
        if syncsThroughICloud {
            CloudKVSSync.shared.markChanged(key: Self.builtInConsentKey)
        }
    }

    private func reloadBuiltInConsent() {
        let version = defaults.integer(forKey: Self.builtInConsentKey)
        guard version != builtInConsentVersion else { return }
        builtInConsentVersion = version
        revision &+= 1
        externalReloadHandler?()
    }

    /// 截图钩子 `PRIMUSE_DEBUG_AI_RECOMMENDATIONS_ON=1`:不改存着的设置,这次启动把场景推荐和它要的
    /// 听歌偏好授权当作打开(电视首页的智能推荐一排才会出现)。每次从存储重新读入后都要再套一次,
    /// 注册云同步时就会读一遍。
    private func applyDebugOverrides() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_AI_RECOMMENDATIONS_ON"] == "1" else { return }
        recommendationsEnabled = true
        hasExplicitListeningContextConsent = true
        #endif
    }

    func save(
        providerSet: AIRemoteProviderSet,
        primuseRelayEnabled: Bool = false,
        servicePreferences preferences: AIServicePreferences? = nil,
        semanticSearchEnabled: Bool,
        recommendationsEnabled: Bool = false,
        audioTranscriptionEnabled: Bool = false,
        hasExplicitRemoteConsent: Bool,
        hasExplicitListeningContextConsent: Bool = false,
        hasExplicitAudioUploadConsent: Bool = false
    ) throws {
        var choices = preferences ?? servicePreferences
        if preferences == nil, primuseRelayEnabled != self.primuseRelayEnabled
            || providerSet.primaryProviderID != self.providerSet.primaryProviderID {
            choices.automatic = false
        }
        var normalized = providerSet.normalized()
        if choices.primuseAI == .removed {
            if servicePreferences.primuseAI != .removed { choices.primuseListeningConsent = false }
            normalized.featureRoutes = normalized.featureRoutes.filter { $0.value != .builtIn }
        }
        let manualRelay = choices.primuseAI == .enabled && primuseRelayEnabled && !choices.automatic
        for provider in normalized.providers where provider.isEnabled {
            try provider.validateGenerationConfiguration()
        }
        if audioTranscriptionEnabled,
           !normalized.routedProviders.contains(where: {
               AIAudioTranscriptionPolicy.supports(configuration: $0)
           }) {
            throw AIRemoteEndpointValidationError.unsupportedCapability
        }
        let persisted = PersistedSettingsV5(
            schemaVersion: 5,
            servicePreferences: choices,
            providerSet: normalized,
            primuseRelayEnabled: manualRelay,
            semanticSearchEnabled: semanticSearchEnabled,
            recommendationsEnabled: recommendationsEnabled,
            audioTranscriptionEnabled: audioTranscriptionEnabled,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent,
            hasExplicitListeningContextConsent: hasExplicitListeningContextConsent,
            hasExplicitAudioUploadConsent: hasExplicitAudioUploadConsent
        )
        let data = try JSONEncoder().encode(persisted)
        defaults.set(data, forKey: Self.storageKey)
        self.providerSet = normalized
        self.primuseRelayEnabled = manualRelay
        if choices.primuseAI == .removed, servicePreferences.primuseAI != .removed { withdrawBuiltInAIConsent() }
        servicePreferences = choices
        self.semanticSearchEnabled = semanticSearchEnabled
        self.recommendationsEnabled = recommendationsEnabled
        self.audioTranscriptionEnabled = audioTranscriptionEnabled
        self.hasExplicitRemoteConsent = hasExplicitRemoteConsent
        self.hasExplicitListeningContextConsent = hasExplicitListeningContextConsent
        self.hasExplicitAudioUploadConsent = hasExplicitAudioUploadConsent
        hasPersistedSettings = true
        revision &+= 1
        if syncsThroughICloud {
            CloudKVSSync.shared.markChanged(key: Self.storageKey)
        }
    }

    func save(
        configuration: AIRemoteProviderConfiguration,
        hasExplicitRemoteConsent: Bool
    ) throws {
        try save(
            providerSet: AIRemoteProviderSet(
                providers: [configuration],
                primaryProviderID: configuration.id,
                fallbackEnabled: false
            ),
            primuseRelayEnabled: primuseRelayEnabled,
            semanticSearchEnabled: configuration.isEnabled,
            recommendationsEnabled: false,
            audioTranscriptionEnabled: false,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent,
            hasExplicitListeningContextConsent: false,
            hasExplicitAudioUploadConsent: false
        )
    }

    private func reloadFromDefaults() {
        let persistedData = defaults.data(forKey: Self.storageKey)
        let loaded = Self.decodeSettings(from: persistedData)
        servicePreferences = loaded.servicePreferences
        providerSet = loaded.providerSet
        primuseRelayEnabled = loaded.primuseRelayEnabled
        semanticSearchEnabled = loaded.semanticSearchEnabled
        recommendationsEnabled = loaded.recommendationsEnabled
        audioTranscriptionEnabled = loaded.audioTranscriptionEnabled
        hasExplicitRemoteConsent = loaded.hasExplicitRemoteConsent
        hasExplicitListeningContextConsent = loaded.hasExplicitListeningContextConsent
        hasExplicitAudioUploadConsent = loaded.hasExplicitAudioUploadConsent
        hasPersistedSettings = persistedData != nil
        applyDebugOverrides()
        revision &+= 1
        externalReloadHandler?()
    }

    private static func decodeSettings(
        from data: Data?
    ) -> (
        servicePreferences: AIServicePreferences,
        providerSet: AIRemoteProviderSet,
        primuseRelayEnabled: Bool,
        semanticSearchEnabled: Bool,
        recommendationsEnabled: Bool,
        audioTranscriptionEnabled: Bool,
        hasExplicitRemoteConsent: Bool,
        hasExplicitListeningContextConsent: Bool,
        hasExplicitAudioUploadConsent: Bool
    ) {
        if let data,
           let persisted = try? JSONDecoder().decode(PersistedSettingsV5.self, from: data),
           persisted.schemaVersion == 5 {
            var providers = persisted.providerSet.normalized()
            let primary = providers.primaryProvider
            let legacyApple = !persisted.primuseRelayEnabled && providers.providers.count == 1
                && primary.backend == .appleOnDevice && primary.isEnabled && !primary.allowsPrivateCloudComputeFallback
            let choices = persisted.servicePreferences ?? AIServicePreferences(
                automatic: legacyApple, primuseListeningConsent: persisted.hasExplicitListeningContextConsent
            )
            if choices.primuseAI == .removed {
                providers.featureRoutes = providers.featureRoutes.filter { $0.value != .builtIn }
            }
            return (
                choices, providers,
                persisted.primuseRelayEnabled,
                persisted.semanticSearchEnabled,
                persisted.recommendationsEnabled,
                persisted.audioTranscriptionEnabled,
                persisted.hasExplicitRemoteConsent,
                persisted.hasExplicitListeningContextConsent,
                persisted.hasExplicitAudioUploadConsent
            )
        }
        if let data,
           let persisted = try? JSONDecoder().decode(PersistedSettingsV4.self, from: data),
           persisted.schemaVersion == 4 {
            return (
                AIServicePreferences(), persisted.providerSet.normalized(),
                false,
                persisted.semanticSearchEnabled,
                persisted.recommendationsEnabled,
                persisted.audioTranscriptionEnabled,
                persisted.hasExplicitRemoteConsent,
                persisted.hasExplicitListeningContextConsent,
                persisted.hasExplicitAudioUploadConsent
            )
        }
        if let data,
           let persisted = try? JSONDecoder().decode(PersistedSettingsV3.self, from: data),
           persisted.schemaVersion == 3 {
            return (
                AIServicePreferences(), persisted.providerSet.normalized(),
                false,
                persisted.semanticSearchEnabled,
                persisted.recommendationsEnabled,
                false,
                persisted.hasExplicitRemoteConsent,
                persisted.hasExplicitListeningContextConsent,
                false
            )
        }
        if let data,
           let persisted = try? JSONDecoder().decode(PersistedSettingsV2.self, from: data),
           persisted.schemaVersion == 2 {
            return (
                AIServicePreferences(), persisted.providerSet.normalized(),
                false,
                persisted.semanticSearchEnabled,
                false,
                false,
                persisted.hasExplicitRemoteConsent,
                false,
                false
            )
        }
        if let data,
           let persisted = try? JSONDecoder().decode(PersistedSettingsV1.self, from: data),
           persisted.schemaVersion == 1 {
            var provider = persisted.configuration
            let semanticSearchEnabled = provider.isEnabled
            provider.isEnabled = true
            return (
                AIServicePreferences(), AIRemoteProviderSet(
                    providers: [provider],
                    primaryProviderID: provider.id,
                    fallbackEnabled: false
                ),
                false,
                semanticSearchEnabled,
                false,
                false,
                persisted.hasExplicitRemoteConsent,
                false,
                false
            )
        }
        return (
            AIServicePreferences(automatic: true),
            AIRemoteProviderSet(providers: [AIServicePreferences.appleProfile(enabled: true)], fallbackEnabled: false),
            defaultPrimuseRelayEnabled,
            false,
            false,
            false,
            defaultRemoteConsent,
            false,
            false
        )
    }
}

@MainActor
@Observable
final class LyricsTranscriptionSettingsStore {
    private struct PersistedSettingsV1: Codable {
        var schemaVersion: Int
        var configuration: AIRemoteProviderConfiguration
        var isEnabled: Bool
        var hasExplicitAudioUploadConsent: Bool
        var legacyCredentialConfiguration: AIRemoteProviderConfiguration?
        var credentialMigrationCompleted: Bool
        var awaitsLegacySettingsMigration: Bool?
        /// 交给内置 AI 还是自己的 Google 密钥。旧记录没有这一项:已经配好
        /// 转写模型的照旧用自己的密钥,其余用内置 AI。
        var usesBuiltIn: Bool?
    }

    nonisolated static let storageKey = "lyrics.transcription.settings.v1"

    private let defaults: UserDefaults
    private let syncsThroughICloud: Bool
    @ObservationIgnored var externalReloadHandler: (() -> Void)?
    private(set) var configuration: AIRemoteProviderConfiguration
    private(set) var isEnabled: Bool
    private(set) var hasExplicitAudioUploadConsent: Bool
    /// 听歌识词交给内置 AI(在本机转码后上传),而不是自己的 Google 密钥。
    private(set) var usesBuiltIn: Bool
    private(set) var legacyCredentialConfiguration: AIRemoteProviderConfiguration?
    private(set) var credentialMigrationCompleted: Bool
    private(set) var awaitsLegacySettingsMigration: Bool
    private(set) var revision: UInt64 = 0

    init(
        defaults: UserDefaults = .standard,
        legacySettingsStore: AISettingsStore? = nil,
        syncsThroughICloud: Bool? = nil,
        identifier: @autoclosure () -> UUID = UUID()
    ) {
        self.defaults = defaults
        self.syncsThroughICloud = syncsThroughICloud ?? (defaults === UserDefaults.standard)

        if let data = defaults.data(forKey: Self.storageKey),
           let persisted = try? JSONDecoder().decode(PersistedSettingsV1.self, from: data),
           persisted.schemaVersion == 1 {
            let normalized = Self.normalizedGoogleConfiguration(persisted.configuration)
            let usesBuiltIn = persisted.usesBuiltIn
                ?? !AIAudioTranscriptionPolicy.supports(configuration: normalized)
            configuration = normalized
            self.usesBuiltIn = usesBuiltIn
            isEnabled = persisted.isEnabled
                && (usesBuiltIn || AIAudioTranscriptionPolicy.supports(configuration: normalized))
            hasExplicitAudioUploadConsent = persisted.hasExplicitAudioUploadConsent
            legacyCredentialConfiguration = persisted.legacyCredentialConfiguration
            credentialMigrationCompleted = persisted.credentialMigrationCompleted
            awaitsLegacySettingsMigration = persisted.awaitsLegacySettingsMigration
                ?? (persisted.legacyCredentialConfiguration == nil
                    && normalized.transcriptionModel.isEmpty)
        } else if let legacySettingsStore,
                  let legacy = Self.legacyConfiguration(from: legacySettingsStore) {
            var migrated = Self.normalizedGoogleConfiguration(legacy)
            migrated.id = identifier()
            configuration = migrated
            usesBuiltIn = false
            isEnabled = legacySettingsStore.audioTranscriptionEnabled
                && AIAudioTranscriptionPolicy.supports(configuration: migrated)
            hasExplicitAudioUploadConsent = legacySettingsStore
                .hasExplicitAudioUploadConsent
            legacyCredentialConfiguration = legacy
            credentialMigrationCompleted = false
            awaitsLegacySettingsMigration = false
            persistCurrentSettings()
        } else {
            configuration = Self.defaultConfiguration(id: identifier())
            usesBuiltIn = true
            isEnabled = false
            hasExplicitAudioUploadConsent = false
            legacyCredentialConfiguration = nil
            credentialMigrationCompleted = true
            awaitsLegacySettingsMigration = true
            // Keep a concrete disabled value in UserDefaults. A manual settings
            // sync must not interpret a fresh device's missing value as a
            // deletion of transcription settings configured on another device.
            persistCurrentSettings()
        }

        if self.syncsThroughICloud {
            CloudKVSSync.shared.register(key: Self.storageKey) { [weak self] in
                self?.reloadFromDefaults()
            }
        }
    }

    static func defaultConfiguration(id: UUID = UUID()) -> AIRemoteProviderConfiguration {
        AIRemoteProviderConfiguration(
            id: id,
            displayName: "Google",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            apiStyle: .geminiGenerateContent,
            apiPathMode: .asEntered,
            authenticationStyle: .xGoogAPIKey,
            generationModel: "",
            embeddingModel: "",
            transcriptionModel: "",
            isEnabled: true
        )
    }

    func save(
        configuration: AIRemoteProviderConfiguration,
        isEnabled: Bool,
        hasExplicitAudioUploadConsent: Bool,
        usesBuiltIn: Bool,
        credentialMigrationCompleted: Bool = true
    ) throws {
        let normalized = Self.normalizedGoogleConfiguration(configuration)
        guard AIAudioTranscriptionPolicy.isCompatibleEndpoint(
            configuration: normalized
        ) else {
            throw AIRemoteEndpointValidationError.unsupportedCapability
        }
        if isEnabled,
           !usesBuiltIn,
           !AIAudioTranscriptionPolicy.supports(configuration: normalized) {
            throw AIRemoteEndpointValidationError.unsupportedCapability
        }
        let persisted = PersistedSettingsV1(
            schemaVersion: 1,
            configuration: normalized,
            isEnabled: isEnabled,
            hasExplicitAudioUploadConsent: hasExplicitAudioUploadConsent,
            legacyCredentialConfiguration: legacyCredentialConfiguration,
            credentialMigrationCompleted: credentialMigrationCompleted,
            awaitsLegacySettingsMigration: false,
            usesBuiltIn: usesBuiltIn
        )
        defaults.set(try JSONEncoder().encode(persisted), forKey: Self.storageKey)
        self.configuration = normalized
        self.usesBuiltIn = usesBuiltIn
        self.isEnabled = isEnabled
        self.hasExplicitAudioUploadConsent = hasExplicitAudioUploadConsent
        self.credentialMigrationCompleted = credentialMigrationCompleted
        awaitsLegacySettingsMigration = false
        revision &+= 1
        if syncsThroughICloud {
            CloudKVSSync.shared.markChanged(key: Self.storageKey)
        }
    }

    func markCredentialMigrationCompleted() {
        guard !credentialMigrationCompleted else { return }
        credentialMigrationCompleted = true
        persistCurrentSettings()
        revision &+= 1
        if syncsThroughICloud {
            CloudKVSSync.shared.markChanged(key: Self.storageKey)
        }
    }

    private func reloadFromDefaults() {
        guard let data = defaults.data(forKey: Self.storageKey),
              let persisted = try? JSONDecoder().decode(PersistedSettingsV1.self, from: data),
              persisted.schemaVersion == 1 else {
            guard CloudKVSSync.shared.isApplyingOfflineSnapshot else { return }
            configuration = Self.defaultConfiguration(id: configuration.id)
            usesBuiltIn = true
            isEnabled = false
            hasExplicitAudioUploadConsent = false
            legacyCredentialConfiguration = nil
            credentialMigrationCompleted = true
            awaitsLegacySettingsMigration = true
            revision &+= 1
            externalReloadHandler?()
            return
        }
        configuration = Self.normalizedGoogleConfiguration(persisted.configuration)
        usesBuiltIn = persisted.usesBuiltIn
            ?? !AIAudioTranscriptionPolicy.supports(configuration: configuration)
        isEnabled = persisted.isEnabled
            && (usesBuiltIn || AIAudioTranscriptionPolicy.supports(configuration: configuration))
        hasExplicitAudioUploadConsent = persisted.hasExplicitAudioUploadConsent
        legacyCredentialConfiguration = persisted.legacyCredentialConfiguration
        credentialMigrationCompleted = persisted.credentialMigrationCompleted
        awaitsLegacySettingsMigration = persisted.awaitsLegacySettingsMigration
            ?? (persisted.legacyCredentialConfiguration == nil
                && configuration.transcriptionModel.isEmpty)
        revision &+= 1
        externalReloadHandler?()
    }

    private func persistCurrentSettings() {
        let persisted = PersistedSettingsV1(
            schemaVersion: 1,
            configuration: configuration,
            isEnabled: isEnabled,
            hasExplicitAudioUploadConsent: hasExplicitAudioUploadConsent,
            legacyCredentialConfiguration: legacyCredentialConfiguration,
            credentialMigrationCompleted: credentialMigrationCompleted,
            awaitsLegacySettingsMigration: awaitsLegacySettingsMigration,
            usesBuiltIn: usesBuiltIn
        )
        if let data = try? JSONEncoder().encode(persisted) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    @discardableResult
    func adoptLegacySettingsIfNeeded(from store: AISettingsStore) -> Bool {
        guard awaitsLegacySettingsMigration,
              legacyCredentialConfiguration == nil,
              configuration.transcriptionModel.isEmpty,
              !isEnabled,
              !hasExplicitAudioUploadConsent,
              let legacy = Self.legacyConfiguration(from: store) else {
            return false
        }

        var migrated = Self.normalizedGoogleConfiguration(legacy)
        migrated.id = configuration.id
        configuration = migrated
        usesBuiltIn = false
        isEnabled = store.audioTranscriptionEnabled
            && AIAudioTranscriptionPolicy.supports(configuration: migrated)
        hasExplicitAudioUploadConsent = store.hasExplicitAudioUploadConsent
        legacyCredentialConfiguration = legacy
        credentialMigrationCompleted = false
        awaitsLegacySettingsMigration = false
        persistCurrentSettings()
        revision &+= 1
        if syncsThroughICloud {
            CloudKVSSync.shared.markChanged(key: Self.storageKey)
        }
        return true
    }

    private static func legacyConfiguration(
        from store: AISettingsStore
    ) -> AIRemoteProviderConfiguration? {
        let routed = store.providerSet.routedProviders
        let routedIDs = Set(routed.map(\.id))
        let remaining = store.providerSet.providers.filter { !routedIDs.contains($0.id) }
        return (routed + remaining).first {
            AIAudioTranscriptionPolicy.isCompatibleEndpoint(configuration: $0)
                && AIAudioTranscriptionPolicy.isSupportedModelID($0.transcriptionModel)
        }
    }

    static func normalizedGoogleConfiguration(
        _ source: AIRemoteProviderConfiguration
    ) -> AIRemoteProviderConfiguration {
        var configuration = source
        configuration.displayName = "Google"
        configuration.baseURL = "https://generativelanguage.googleapis.com/v1beta"
        configuration.apiStyle = .geminiGenerateContent
        configuration.apiPathMode = .asEntered
        configuration.authenticationStyle = .xGoogAPIKey
        configuration.generationModel = ""
        configuration.embeddingModel = ""
        configuration.transcriptionModel = AIAudioTranscriptionPolicy.normalizedModel(
            source.transcriptionModel
        )
        configuration.allowInsecureLocalHTTP = false
        configuration.isEnabled = true
        configuration.prefersCustomConfiguration = false
        return configuration
    }
}

private enum AIStoreDistributionEnvironmentResolver {
    static func current() async -> AIDistributionEnvironment {
        #if DEBUG || targetEnvironment(simulator)
        return .testing
        #else
        if hasEmbeddedProvisioningProfile {
            return .testing
        }

        do {
            let result = try await AppTransaction.shared
            guard case .verified(let transaction) = result else {
                return .production
            }
            if transaction.environment == .sandbox || transaction.environment == .xcode {
                return .testing
            }
        } catch {
            return .production
        }
        return .production
        #endif
    }

    private static var hasEmbeddedProvisioningProfile: Bool {
        #if os(macOS)
        let profileURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("embedded.provisionprofile", isDirectory: false)
        #else
        let profileURL = Bundle.main.bundleURL
            .appendingPathComponent("embedded.mobileprovision", isDirectory: false)
        #endif
        return FileManager.default.fileExists(atPath: profileURL.path)
    }
}

@MainActor
@Observable
final class AIRegionAvailabilityService {
    private(set) var context: AIRegionContext = .unknown
    private(set) var revision: UInt64 = 0
    private(set) var isRefreshing = false
    @ObservationIgnored private var refreshGeneration: UInt64 = 0
    @ObservationIgnored private var storefrontUpdatesTask: Task<Void, Never>?
    @ObservationIgnored private var contextDidChange: (@MainActor @Sendable () -> Void)?

    var snapshot: AIRegionSnapshot {
        AIRegionSnapshot(context: context, revision: revision)
    }

    var remoteProviderDecision: AIAccessDecision {
        AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: context
        )
    }

    func start(onContextChange: @escaping @MainActor @Sendable () -> Void) {
        contextDidChange = onContextChange
        guard storefrontUpdatesTask == nil else { return }

        storefrontUpdatesTask = Task { @MainActor [weak self] in
            for await storefront in Storefront.updates {
                guard !Task.isCancelled, let self else { return }
                await self.applyStorefrontUpdate(countryCode: storefront.countryCode)
            }
        }
        Task { @MainActor [weak self] in
            await self?.refresh()
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let generation = invalidateContext()
        let distributionEnvironment = await AIStoreDistributionEnvironmentResolver.current()
        let storefront = await Storefront.current
        guard generation == refreshGeneration else { return }
        publishContext(AIRegionResolver.resolve(
            storefrontCountryCode: storefront?.countryCode,
            localeRegionCode: Locale.current.region?.identifier,
            distributionEnvironment: distributionEnvironment
        ))
    }

    private func applyStorefrontUpdate(countryCode: String) async {
        let generation = invalidateContext()
        let distributionEnvironment = await AIStoreDistributionEnvironmentResolver.current()
        guard generation == refreshGeneration else { return }
        publishContext(AIRegionResolver.resolve(
            storefrontCountryCode: countryCode,
            localeRegionCode: Locale.current.region?.identifier,
            distributionEnvironment: distributionEnvironment
        ))
    }

    @discardableResult
    private func invalidateContext() -> UInt64 {
        refreshGeneration &+= 1
        revision &+= 1
        context = .unknown
        contextDidChange?()
        return refreshGeneration
    }

    private func publishContext(_ newContext: AIRegionContext) {
        revision &+= 1
        context = newContext
        contextDidChange?()
    }

    deinit {
        storefrontUpdatesTask?.cancel()
    }
}
