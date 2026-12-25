import Observation
import SwiftUI
import PrimuseKit

extension EmbeddedLyricsVariantPriority {
    var settingsTitle: String {
        switch self {
        case .timingType: String(localized: "embedded_lyrics_variant_timing")
        case .lyricsFormat: String(localized: "embedded_lyrics_variant_format")
        case .firstInFile: String(localized: "embedded_lyrics_variant_first")
        }
    }
}

struct EmbeddedLyricsOrderRows: View {
    let priority: EmbeddedLyricsVariantPriority
    @AppStorage(EmbeddedLyricsVariantPriority.timingOrderKey) private var timingOrder = ""
    @AppStorage(EmbeddedLyricsVariantPriority.formatOrderKey) private var formatOrder = ""

    private var order: [String] {
        priority.order(from: priority == .timingType ? timingOrder : formatOrder)
    }

    var body: some View {
        let rows = order
        ForEach(rows, id: \.self) { id in
            #if os(macOS)
            let index = rows.firstIndex(of: id) ?? 0
            HStack(spacing: 10) {
                MacScraperReorderHandle(index: index, sourceCount: rows.count, move: move, rowStep: 32)
                    .frame(width: 18, height: 22)
                    .help(Lz("Drag to Reorder"))
                Text(title(for: id))
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .accessibilityAction(named: Text("home_edit_move_up")) {
                if index > 0 { move(IndexSet(integer: index), index - 1) }
            }
            .accessibilityAction(named: Text("home_edit_move_down")) {
                if index + 1 < rows.count { move(IndexSet(integer: index), index + 2) }
            }
            #else
            Text(title(for: id))
            #endif
        }
        #if os(iOS)
        .onMove(perform: move)
        #endif
    }

    private func move(_ offsets: IndexSet, _ destination: Int) {
        var rows = order
        rows.move(fromOffsets: offsets, toOffset: destination)
        let stored = rows.joined(separator: ",")
        switch priority {
        case .timingType: timingOrder = stored
        case .lyricsFormat: formatOrder = stored
        case .firstInFile: return
        }
        LyricsLoader.applyEmbeddedVariantPriorityChange()
    }

    private func title(for id: String) -> String {
        if priority == .timingType {
            switch LyricsFormat(rawValue: id) {
            case .wordLevel: return String(localized: "embedded_lyrics_word_timing")
            case .lineLevel: return String(localized: "embedded_lyrics_line_timing")
            case .plain, nil: return String(localized: "lyrics_format_plain_short")
            }
        }
        switch EmbeddedLyricsContentFormat(rawValue: id) {
        case .lrc: return "LRC / ELRC / LYL"
        case .webVTT: return "WebVTT"
        case .subRip: return "SRT"
        case .substationAlpha: return "ASS / SSA"
        case .plainText: return String(localized: "lyrics_format_plain_short")
        default: return id.uppercased()
        }
    }
}

/// 歌词翻译设置 — 用 Apple Translation Framework 离线翻译。
/// 已安装语言包自动工作；缺少语言包时播放器先显示显式翻译操作，只有用户
/// 点击后才允许系统展示下载或源语言确认界面。
struct LyricsSettingsView: View {
    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var settings = LyricsTranslationSettingsStore.shared
    @State private var languageCatalog = LyricsTranslationLanguageCatalog.shared
    @AppStorage(WordLyricsDiscoveryPreferences.enabledKey)
    private var exploresWordLyrics = WordLyricsDiscoveryPreferences.enabledByDefault
    @AppStorage(EmbeddedLyricsVariantPriority.storageKey)
    private var embeddedVariantPriority = EmbeddedLyricsVariantPriority.defaultValue
    @State private var cacheCount: Int = 0
    @State private var showClearConfirm = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $exploresWordLyrics) {
                    SettingsInfoLabel("explore_word_lyrics") {
                        Text("explore_word_lyrics_footer")
                    }
                }
                .settingsAnchor("lyrics.exploreWordTiming")

                Picker(selection: $embeddedVariantPriority) {
                    ForEach(EmbeddedLyricsVariantPriority.allCases, id: \.self) { priority in
                        Text(priority.settingsTitle).tag(priority)
                    }
                } label: {
                    SettingsInfoLabel("embedded_lyrics_variant_priority") {
                        Text("embedded_lyrics_variant_priority_footer")
                    }
                }
                .settingsAnchor("lyrics.embeddedVariantPriority")
                .onChange(of: embeddedVariantPriority) { _, _ in
                    LyricsLoader.applyEmbeddedVariantPriorityChange()
                }
                EmbeddedLyricsOrderRows(priority: embeddedVariantPriority)
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            #endif
            #if os(iOS)
            Section { LyricsPlaybackCheckModeRow() }
            #endif
            Section {
                Toggle(isOn: $settings.isEnabled) {
                    SettingsInfoLabel("lyrics_translation_enabled") {
                        Text("lyrics_translation_overall_footer")
                    }
                }
                .settingsAnchor("lyrics.translationEnabled")

                Toggle(isOn: $settings.showsBundledTranslations) {
                    SettingsInfoLabel("lyrics_bundled_translation_shown") {
                        Text("lyrics_bundled_translation_shown_footer")
                    }
                }
                .settingsAnchor("lyrics.bundledTranslation")
            }

            if settings.isEnabled {
                Section {
                    Picker(selection: displayedMode) {
                        Text("lyrics_translation_mode_system")
                            .tag(LyricsTranslationMode.system)
                        if intelligence.shouldExposeRemoteConfiguration {
                            Text("lyrics_translation_mode_intelligent")
                                .tag(LyricsTranslationMode.intelligentWithSystemFallback)
                        }
                        Text("lyrics_translation_mode_baidu")
                            .tag(LyricsTranslationMode.baidu)
                    } label: {
                        SettingsInfoLabel("lyrics_translation_mode") {
                            Text(Self.modeFooterKey(displayedMode.wrappedValue))
                        }
                    }
                    if displayedMode.wrappedValue == .intelligentWithSystemFallback {
                        LyricsAITranslationReadinessRow()
                    }
                    if displayedMode.wrappedValue == .baidu {
                        BaiduTranslateStatusRow()
                    }
                    Picker(selection: $settings.spokenWordTranslationTiming) {
                        Text("lyrics_translation_spoken_word_timing_automatic")
                            .tag(SpokenWordTranslationTiming.automatic)
                        Text("lyrics_translation_spoken_word_timing_on_request")
                            .tag(SpokenWordTranslationTiming.onRequest)
                    } label: {
                        SettingsInfoLabel("lyrics_translation_spoken_word_timing") {
                            Text("lyrics_translation_spoken_word_timing_footer")
                        }
                    }
                    .settingsAnchor("lyrics.spokenWordTranslationTiming")
                }

                Section("lyrics_translation_target_language") {
                    Picker("lyrics_translation_target", selection: $settings.targetLanguageCode) {
                        ForEach(
                            languageCatalog.options(including: settings.targetLanguageCode),
                            id: \.self
                        ) { code in
                            Text(languageCatalog.displayName(for: code)).tag(code)
                        }
                    }
                    NavigationLink {
                        LyricsTranslationSkippedLanguagesView()
                    } label: {
                        LabeledContent {
                            Text(verbatim: languageCatalog.skippedLanguagesSummary(
                                settings.skippedSourceLanguageCodes,
                                targetLanguageCode: settings.targetLanguageCode
                            ))
                            .lineLimit(1)
                        } label: {
                            Text("lyrics_translation_skipped_languages")
                        }
                    }
                    .settingsAnchor("lyrics.translationSkippedLanguages")
                }

                LocalTranslationModelSection()

                Section {
                    HStack {
                        Label("lyrics_translation_cached", systemImage: "internaldrive")
                        Spacer()
                        Text("\(cacheCount)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if cacheCount > 0 {
                        Button("lyrics_translation_clear_cache", role: .destructive) {
                            showClearConfirm = true
                        }
                        // 挂在触发按钮上，弹框从按钮长出来而不是贴在整页边缘。
                        .confirmationDialog(
                            "lyrics_translation_clear_confirm",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible
                        ) {
                            Button("clear_all", role: .destructive) {
                                LyricsTranslationCache.shared.clearAll()
                                cacheCount = 0
                            }
                            Button("cancel", role: .cancel) {}
                        }
                    }
                } header: {
                    SettingsInfoHeader("lyrics_translation_cache_section") {
                        Text("lyrics_translation_cache_footer")
                    }
                }
            }

            // 罗马音紧跟在翻译后面：都是原文下面的那一行。
            LyricsRomanizationSettingsSection()

            // 歌词外观（字色、对齐、模糊、常亮、点按跳转）此前是「播放器外观」
            // 里的一个区块，和这里的来源与翻译分在两个分类下 —— 同一件事要去两个
            // 地方找。并到这一页里。
            #if os(iOS)
            LyricsAppearanceSections()
            #endif

            Section {
                NavigationLink {
                    GoogleLyricsTranscriptionSettingsView()
                } label: {
                    LabeledContent {
                        Text(intelligence.isAudioTranscriptionConfigured
                             ? "lyrics_transcription_status_ready"
                             : "lyrics_transcription_status_needs_setup")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } label: {
                        Label(
                            "lyrics_transcription_settings_title",
                            systemImage: "waveform.badge.mic"
                        )
                    }
                }
            } header: {
                SettingsInfoHeader("lyrics_audio_tools_section") {
                    Text("lyrics_audio_tools_footer")
                }
            }
            .settingsAnchor("lyrics.transcription")
        }
        .navigationTitle("lyrics_settings_title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            cacheCount = LyricsTranslationCache.shared.count
        }
        .task {
            await languageCatalog.refresh()
        }
        #if os(macOS)
        .macReadablePane(maxWidth: 720)
        #endif
    }

    /// 百度翻译用自己的 APP ID，不看智能功能在这个地区开不开放。
    private var displayedMode: Binding<LyricsTranslationMode> {
        Binding(
            snapshot: settings.mode == .intelligentWithSystemFallback && !intelligence.shouldExposeRemoteConfiguration
                ? .system : settings.mode,
            set: { settings.mode = $0 }
        )
    }

    static func modeFooterKey(_ mode: LyricsTranslationMode) -> LocalizedStringKey {
        switch mode {
        case .system: "lyrics_translation_mode_system_footer"
        case .intelligentWithSystemFallback: "lyrics_translation_mode_intelligent_footer"
        case .baidu: "lyrics_translation_mode_baidu_footer"
        }
    }
}

/// 「不翻译的语言」:勾上的语言歌词保持原文。目标语言本来就不翻译,不列出来。
struct LyricsTranslationSkippedLanguagesView: View {
    @Environment(ThemeService.self) private var themeService
    @State private var settings = LyricsTranslationSettingsStore.shared
    @State private var languageCatalog = LyricsTranslationLanguageCatalog.shared

    var body: some View {
        Form {
            Section {
                ForEach(languageCatalog.skippableLanguageCodes(
                    excludingTarget: settings.targetLanguageCode,
                    including: settings.skippedSourceLanguageCodes
                ), id: \.self) { code in
                    languageRow(code)
                }
            } header: {
                SettingsInfoHeader("lyrics_translation_skipped_languages") {
                    Text("lyrics_translation_skipped_languages_footer")
                }
            }
        }
        .navigationTitle("lyrics_translation_skipped_languages")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            await languageCatalog.refresh()
        }
    }

    private func languageRow(_ code: String) -> some View {
        let isSkipped = settings.isSourceLanguageSkipped(code)
        return Button {
            settings.setSourceLanguage(code, skipped: !isSkipped)
        } label: {
            HStack {
                Text(verbatim: languageCatalog.displayName(for: code))
                    .foregroundStyle(.primary)
                Spacer()
                if isSkipped {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(themeService.uiAccentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSkipped ? [.isButton, .isSelected] : .isButton)
    }
}

/// 选了智能翻译、它却发不出去时,放在翻译方式下面:说清楚差哪一步,并就地给出解决办法。
/// 不然歌词照样出现(其实是系统翻译),人会以为智能翻译已经在用,或者以为它坏了。
struct LyricsAITranslationReadinessRow: View {
    @Environment(MusicIntelligenceService.self) private var intelligence
    /// 已经在智能功能页里时不再给「前往智能功能」。
    var linksToIntelligenceSettings = true
    @State private var consentRequest: BuiltInAIConsentRequest?

    var body: some View {
        let readiness = intelligence.lyricsAITranslationReadiness
        if readiness != .ready, readiness != .regionUnavailable {
            VStack(alignment: .leading, spacing: 8) {
                Label(readiness.settingsExplanation, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                fixButton(for: readiness)
                    .font(.footnote.weight(.semibold))
            }
            .padding(.vertical, 2)
            .builtInAIConsentSheet($consentRequest)
        }
    }

    @ViewBuilder
    private func fixButton(for readiness: LyricsAITranslationReadiness) -> some View {
        switch readiness {
        case .needsBuiltInConsent:
            Button("ai_consent_pending_action") {
                consentRequest = BuiltInAIConsentRequest()
            }
        case .needsRemoteConsent:
            Button("lyrics_translation_ai_allow_sending") {
                try? intelligence.grantRemoteConsent()
            }
        case .noService where linksToIntelligenceSettings:
            Button("ai_settings_title") {
                SettingsNavigation.shared.open(SettingsPage.intelligence.id)
            }
        case .noService, .ready, .regionUnavailable:
            EmptyView()
        }
    }
}

extension LyricsAITranslationReadiness {
    /// 设置页里的一句说明(三端同一套)。
    var settingsExplanation: String {
        switch self {
        case .needsBuiltInConsent:
            String(localized: "lyrics_translation_ai_needs_builtin_consent")
        case .needsRemoteConsent:
            String(localized: "lyrics_translation_ai_needs_remote_consent")
        case .noService:
            String(localized: "lyrics_translation_ai_no_service")
        case .ready, .regionUnavailable:
            ""
        }
    }
}

@MainActor
@Observable
final class LyricsTranscriptionSettingsEditorModel {
    enum Status: Equatable {
        case idle
        case modelsLoaded(Int)
        case modelsEmpty
        case saved
        case failed(String)
    }

    var configuration = LyricsTranscriptionSettingsStore.defaultConfiguration()
    var isEnabled = false
    var hasExplicitAudioUploadConsent = false
    /// 交给内置 AI(本机转码后上传)还是自己的 Google 密钥。
    var usesBuiltIn = true
    var apiKeyDraft = ""
    var hasStoredAPIKey = false
    var availableModels: [AIProviderModel] = []
    var isWorking = false
    var isFetchingModels = false
    var isLoading = false
    var didLoad = false
    var status: Status = .idle

    var hasUsableAPIKey: Bool {
        hasStoredAPIKey
            || !apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canFetchModels: Bool {
        didLoad && !isWorking && !isFetchingModels && hasUsableAPIKey
    }

    var canSave: Bool {
        guard didLoad, !isWorking, !isFetchingModels else { return false }
        guard isEnabled else { return true }
        guard hasExplicitAudioUploadConsent else { return false }
        return usesBuiltIn
            || (hasUsableAPIKey && AIAudioTranscriptionPolicy.supports(configuration: configuration))
    }

    func load(using intelligence: MusicIntelligenceService) async {
        guard !didLoad, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        await intelligence.regionAvailability.refresh()
        await intelligence.prepareLyricsTranscriptionCredentialMigration()
        let store = intelligence.lyricsTranscriptionSettingsStore
        configuration = store.configuration
        isEnabled = store.isEnabled
        hasExplicitAudioUploadConsent = store.hasExplicitAudioUploadConsent
        usesBuiltIn = store.usesBuiltIn
        hasStoredAPIKey = await intelligence.hasStoredLyricsTranscriptionAPIKey()
        didLoad = true
        await intelligence.refreshBuiltInTranscriptionOffer(force: true)
    }

    func fetchModels(using intelligence: MusicIntelligenceService) async {
        guard canFetchModels else { return }
        isFetchingModels = true
        status = .idle
        do {
            let models = try await intelligence.availableModels(
                configuration: configuration,
                apiKey: apiKeyDraft.isEmpty ? nil : apiKeyDraft
            )
            let transcriptionModels = AIAudioTranscriptionPolicy.supportedModels(
                from: models
            )
            availableModels = transcriptionModels
            if let first = transcriptionModels.first,
               !transcriptionModels.contains(where: {
                   AIAudioTranscriptionPolicy.normalizedModel($0.id)
                       == AIAudioTranscriptionPolicy.normalizedModel(
                           configuration.transcriptionModel
                       )
               }) {
                configuration.transcriptionModel = first.id
            }
            status = transcriptionModels.isEmpty
                ? .modelsEmpty
                : .modelsLoaded(transcriptionModels.count)
        } catch {
            status = .failed(AISettingsEditorModel.message(
                for: error,
                configuration: configuration
            ))
        }
        isFetchingModels = false
    }

    func save(using intelligence: MusicIntelligenceService) async {
        guard canSave else { return }
        isWorking = true
        status = .idle
        do {
            try await intelligence.saveLyricsTranscriptionSettings(
                configuration: configuration,
                isEnabled: isEnabled,
                hasExplicitAudioUploadConsent: hasExplicitAudioUploadConsent,
                usesBuiltIn: usesBuiltIn,
                apiKey: apiKeyDraft.isEmpty ? nil : apiKeyDraft
            )
            configuration = intelligence.lyricsTranscriptionSettingsStore.configuration
            apiKeyDraft = ""
            hasStoredAPIKey = await intelligence.hasStoredLyricsTranscriptionAPIKey()
            status = .saved
        } catch {
            status = .failed(AISettingsEditorModel.message(
                for: error,
                configuration: configuration
            ))
        }
        isWorking = false
    }

    func deleteAPIKey(using intelligence: MusicIntelligenceService) async {
        isWorking = true
        status = .idle
        do {
            try await intelligence.deleteLyricsTranscriptionAPIKey()
            hasStoredAPIKey = false
            apiKeyDraft = ""
        } catch {
            status = .failed(AISettingsEditorModel.message(for: error))
        }
        isWorking = false
    }
}

struct GoogleLyricsTranscriptionSettingsView: View {
    /// Mac 设置窗口里以弹框打开(而不是设置页本身)时为真:画弹框的标题行和底栏。
    var presentedAsSheet = false
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(\.dismiss) private var dismiss
    @State private var editor = LyricsTranscriptionSettingsEditorModel()
    @State private var builtInConsent: BuiltInAIConsentRequest?
    @State private var showsDeleteAPIKeyConfirmation = false

    /// 识别交给内置 AI、内置 AI 也开着,但同意页还没点过同意。
    private var builtInAwaitsConsent: Bool {
        editor.usesBuiltIn
            && intelligence.settingsStore.primuseAIEnabled
            && !intelligence.settingsStore.hasBuiltInAIConsent
            && PrimuseAIRelayClient.isSupportedOnCurrentDevice
    }

    var body: some View {
        #if os(macOS)
        if presentedAsSheet {
            // 和其他 Mac 弹框同一种标题行、分组表单、底栏「完成」(弹框里工具栏按钮会是底部的系统蓝按钮)。
            form
                .formStyle(.grouped)
                .macFormSheet(title: Text("lyrics_transcription_settings_title"), systemImage: "waveform.and.mic") {
                    Button("done") { dismiss() }
                        .buttonStyle(.macSheetPrimary)
                        .keyboardShortcut(.defaultAction)
                }
                .frame(minWidth: 560, idealWidth: 600, minHeight: 600, idealHeight: 680)
        } else {
            VStack(spacing: 0) {
                MacSheetHeader(
                    Text("lyrics_transcription_settings_title"),
                    systemImage: "waveform.and.mic",
                    onClose: { dismiss() }
                )
                form
                    .formStyle(.grouped)
            }
            .background(PMColor.bg)
            .frame(minWidth: 560, minHeight: 600)
        }
        #else
        form
        #endif
    }

    private var form: some View {
        Form {
            if intelligence.regionAvailability.isRefreshing,
               intelligence.regionAvailability.context.region == .unknown {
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
                Section {
                    Picker("lyrics_transcription_service", selection: $editor.usesBuiltIn) {
                        Text("lyrics_transcription_service_builtin").tag(true)
                        Text("lyrics_transcription_service_own_key").tag(false)
                    }
                    .settingsAnchor("lyrics.transcriptionService")
                    if builtInAwaitsConsent {
                        BuiltInAIConsentPendingRow {
                            // 同意之前没问过开没开放,同意后补问一次。
                            builtInConsent = BuiltInAIConsentRequest {
                                Task { await intelligence.refreshBuiltInTranscriptionOffer(force: true) }
                            }
                        }
                    }
                } footer: {
                    // 内置 AI 的次数取决于套餐、音频交给谁识别,这段告知不收进圈问号。
                    if editor.usesBuiltIn {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("lyrics_transcription_builtin_footer")
                            if !intelligence.settingsStore.primuseAIEnabled {
                                Text("lyrics_transcription_builtin_needs_relay")
                                    .foregroundStyle(.orange)
                            } else if !intelligence.settingsStore.hasBuiltInAIConsent {
                                // 还没同意时不知道开没开放,上面那一行会带去同意页。
                            } else if intelligence.builtInTranscriptionNotInPlan {
                                Text("lyrics_transcription_builtin_not_in_plan")
                                    .foregroundStyle(.orange)
                            } else if !intelligence.isBuiltInTranscriptionReady {
                                Text("lyrics_transcription_builtin_not_offered")
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }

                if !editor.usesBuiltIn {
                    Section {
                        LabeledContent {
                            Text(verbatim: "Google")
                        } label: {
                            SettingsInfoLabel("lyrics_transcription_provider") {
                                Text("lyrics_transcription_google_footer")
                            }
                        }
                        LabeledContent("lyrics_transcription_service_address") {
                            Text(verbatim: "generativelanguage.googleapis.com")
                                .font(.caption.monospaced())
                        }
                    }

                    Section {
                        SecureField("lyrics_transcription_api_key", text: $editor.apiKeyDraft)
                        .settingsAnchor("lyrics.transcriptionAPIKey")
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if editor.hasStoredAPIKey && editor.apiKeyDraft.isEmpty {
                            Label("ai_api_key_stored", systemImage: "checkmark.shield")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Button {
                            Task { await editor.fetchModels(using: intelligence) }
                        } label: {
                            HStack {
                                Label("lyrics_transcription_fetch_models", systemImage: "arrow.triangle.2.circlepath")
                                if editor.isFetchingModels {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                            .settingsAnchor("lyrics.transcriptionFetchModels")
                        }
                        .disabled(!editor.canFetchModels)

                        if !editor.availableModels.isEmpty {
                            Picker(
                                "lyrics_transcription_model",
                                selection: $editor.configuration.transcriptionModel
                            ) {
                                ForEach(editor.availableModels) { model in
                                    Text(verbatim: model.id).tag(model.id)
                                }
                            }
                            .settingsAnchor("lyrics.transcriptionModel")
                        } else if !editor.configuration.transcriptionModel.isEmpty {
                            LabeledContent("lyrics_transcription_model") {
                                Text(verbatim: editor.configuration.transcriptionModel)
                                    .font(.caption.monospaced())
                            }
                        }
                    } header: {
                        SettingsInfoHeader("lyrics_transcription_configuration_section") {
                            Text("lyrics_transcription_model_footer")
                        }
                    }
                }

                Section {
                    Toggle("lyrics_transcription_enabled", isOn: $editor.isEnabled)
                    .settingsAnchor("lyrics.transcriptionEnabled")
                    Toggle(isOn: $editor.hasExplicitAudioUploadConsent) {
                        SettingsInfoLabel("lyrics_transcription_audio_consent") {
                            Text("lyrics_transcription_consent_footer")
                        }
                    }
                    .settingsAnchor("lyrics.transcriptionConsent")
                }

                Section {
                    Button {
                        // 打开识别、交给内置 AI 时,先在同意页说明会上传什么。
                        if editor.isEnabled, builtInAwaitsConsent {
                            builtInConsent = BuiltInAIConsentRequest {
                                Task {
                                    await editor.save(using: intelligence)
                                    await intelligence.refreshBuiltInTranscriptionOffer(force: true)
                                }
                            }
                            return
                        }
                        Task { await editor.save(using: intelligence) }
                    } label: {
                        HStack {
                            Label("save", systemImage: "square.and.arrow.down")
                            if editor.isWorking {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(!editor.canSave)

                    if editor.hasStoredAPIKey && !editor.usesBuiltIn {
                        Button("ai_delete_current_api_key", role: .destructive) {
                            showsDeleteAPIKeyConfirmation = true
                        }
                        .disabled(editor.isWorking || editor.isFetchingModels)
                        .confirmationDialog(
                            "ai_delete_current_api_key",
                            isPresented: $showsDeleteAPIKeyConfirmation,
                            titleVisibility: .visible
                        ) {
                            Button("ai_delete_current_api_key", role: .destructive) {
                                Task { await editor.deleteAPIKey(using: intelligence) }
                            }
                            Button("cancel", role: .cancel) {}
                        }
                    }

                    statusView
                }

                // 生成文字稿(#314)用的另一项服务,和上面听歌识词的设置互不影响。
                AliyunSpeechTranscriptionSettingsSection()
            }
        }
        .navigationTitle("lyrics_transcription_settings_title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await editor.load(using: intelligence) }
        .builtInAIConsentSheet($builtInConsent)
    }

    @ViewBuilder
    private var statusView: some View {
        switch editor.status {
        case .idle:
            EmptyView()
        case .modelsLoaded(let count):
            Label(
                String(
                    format: String(localized: "lyrics_transcription_models_loaded_format"),
                    count
                ),
                systemImage: "checkmark.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        case .modelsEmpty:
            Label("lyrics_transcription_models_empty", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        case .saved:
            Label("lyrics_transcription_saved", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}

/// 「听歌识词」页里的阿里云百炼(#314 生成文字稿):API Key、地区、保存并测试、移除。
/// 只给文字稿生成用;密钥存钥匙串,测试只是要一次上传凭证,不上传音频、不产生费用。
struct AliyunSpeechTranscriptionSettingsSection: View {
    @State private var account = AliyunSpeechTranscriptionAccount.shared
    @State private var apiKeyDraft = ""
    @State private var region = AliyunFunASR.Region.defaultValue
    @State private var isWorking = false
    @State private var outcome: AliyunSpeechTranscriptionAccount.TestOutcome?
    @State private var didLoad = false
    @State private var showsRemoveKeyConfirmation = false

    var body: some View {
        Section {
            Picker("aliyun_speech_region", selection: $region) {
                ForEach(AliyunFunASR.Region.allCases, id: \.self) { region in
                    Text(verbatim: region.localizedTitle).tag(region)
                }
            }
            .settingsAnchor("lyrics.transcriptionAliyun")

            SecureField("aliyun_speech_api_key", text: $apiKeyDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if let summary = account.summary, apiKeyDraft.isEmpty {
                Label {
                    Text(verbatim: "\(summary.maskedAPIKey) · \(summary.region.localizedTitle)")
                } icon: {
                    Image(systemName: "checkmark.shield")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Button {
                Task { await save() }
            } label: {
                HStack {
                    Label("aliyun_speech_save", systemImage: "square.and.arrow.down")
                    if isWorking {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(!canSave)

            if account.isConfigured {
                Button {
                    Task { await test() }
                } label: {
                    Label("aliyun_speech_test", systemImage: "checkmark.circle")
                }
                .disabled(isWorking)

                Button("aliyun_speech_remove", role: .destructive) {
                    showsRemoveKeyConfirmation = true
                }
                .disabled(isWorking)
                .confirmationDialog(
                    "aliyun_speech_remove",
                    isPresented: $showsRemoveKeyConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("aliyun_speech_remove", role: .destructive) {
                        account.remove()
                        apiKeyDraft = ""
                        outcome = nil
                    }
                    Button("cancel", role: .cancel) {}
                }
            }

            statusView
        } header: {
            SettingsInfoHeader("aliyun_speech_section") {
                Text("aliyun_speech_footer")
            }
        }
        .task {
            guard !didLoad else { return }
            didLoad = true
            account.reload()
            if let summary = account.summary { region = summary.region }
        }
    }

    /// 填了新密钥,或者只换了地区(沿用存着的密钥)。
    private var canSave: Bool {
        guard !isWorking else { return false }
        let draft = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty { return true }
        guard let summary = account.summary else { return false }
        return summary.region != region
    }

    @ViewBuilder
    private var statusView: some View {
        switch outcome {
        case .success?:
            Label("aliyun_speech_test_success", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .failure(let message)?:
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        case nil:
            if let lastError = account.lastError {
                Label(
                    String(format: String(localized: "aliyun_speech_last_error_format"), lastError),
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
    }

    private func save() async {
        isWorking = true
        outcome = nil
        let result = await account.save(apiKey: apiKeyDraft, region: region)
        if account.isConfigured { apiKeyDraft = "" }
        outcome = result
        isWorking = false
    }

    private func test() async {
        isWorking = true
        outcome = nil
        outcome = await account.test()
        isWorking = false
    }
}
