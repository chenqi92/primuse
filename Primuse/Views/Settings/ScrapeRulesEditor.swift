import SwiftUI
import PrimuseKit

struct ScrapeRulesEditor: View {
    @Bindable var settings: ScraperSettingsStore
    @Environment(\.dismiss) private var dismiss
    #if !os(tvOS)
    @AppStorage(ScrapeReviewLayout.candidateListDefaultsKey) private var usesCandidateList = false
    #endif
    #if os(macOS)
    @State private var macEditingField: ScrapeField?
    #endif

    var body: some View {
        #if os(macOS)
        macBody
        #else
        navigationBody
        #endif
    }

    #if !os(macOS)
    private var navigationBody: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: $settings.onlyFillMissingFields) {
                        SettingsInfoLabel("only_fill_missing") {
                            Text("scrape_review_rules_scope_footer")
                        }
                    }
                    #if !os(tvOS)
                    Toggle("scrape_review_candidate_list", isOn: $usesCandidateList)
                        .accessibilityIdentifier("scraping.rule.candidateList")
                    #endif
                }
                Section {
                    ForEach(ScrapeField.allCases, id: \.self) { field in
                        NavigationLink {
                            fieldEditor(field)
                        } label: {
                            LabeledContent {
                                let rule = settings.fieldRules[field]
                                if let source = settings.sources.first(where: { $0.isEnabled && $0.type.rawValue == rule.preferredSource }),
                                   rule.mode != .skip {
                                    Text(verbatim: source.displayName)
                                }
                                Text(rule.mode.label)
                            } label: {
                                Text(field.label)
                            }
                        }
                        .accessibilityIdentifier("scraping.rule." + field.rawValue)
                    }
                }
                Section {
                    Menu("scrape_rules_all_fields") {
                        ForEach(ScrapeFieldMode.allCases, id: \.self) { mode in
                            Button(mode.label) {
                                applyModeToAllFields(mode)
                            }
                        }
                    }
                }
            }
            .navigationTitle("scrape_field_rules")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
        }
    }

    private func fieldEditor(_ field: ScrapeField) -> some View {
        let sources = enabledSources(for: field)
        let preferredSource = preferredSourceBinding(for: field, in: sources)
        return Form {
            Section {
                Picker("scrape_field_rules", selection: $settings.fieldRules[field].mode) {
                    ForEach(ScrapeFieldMode.allCases, id: \.self) { mode in Text(mode.label).tag(mode) }
                }
                .pickerStyle(.inline)
            }
            if settings.fieldRules[field].mode != .skip {
                Section {
                    Picker("scrape_preferred_source", selection: preferredSource) {
                        Text("scrape_source_order").tag(String?.none)
                        ForEach(sources) { source in
                            Text(verbatim: source.displayName).tag(Optional(source.type.rawValue))
                        }
                    }
                    .pickerStyle(.inline)
                }
            }
        }
        .navigationTitle(field.label)
    }
    #endif

    #if os(macOS)
    private var macBody: some View {
        Group {
            if let field = macEditingField {
                macFieldDetail(field)
            } else {
                macRulesOverview
            }
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 460, idealHeight: 520)
        .background(PMColor.bg)
    }

    private var macRulesOverview: some View {
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("scrape_field_rules"),
                systemImage: "slider.horizontal.3",
                onClose: { dismiss() }
            )

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    MacSTGroup {
                        MacSTRow(
                            String(localized: "only_fill_missing"),
                            help: String(localized: "scrape_review_rules_scope_footer"),
                            divider: false
                        ) {
                            MacSTToggle(isOn: $settings.onlyFillMissingFields)
                        }
                        MacSTRow(String(localized: "scrape_review_candidate_list")) {
                            MacSTToggle(isOn: $usesCandidateList)
                        }
                        .accessibilityIdentifier("scraping.rule.candidateList")
                    }

                    MacSTGroup {
                        ForEach(Array(ScrapeField.allCases.enumerated()), id: \.element) { index, field in
                            MacSTRow(field.macTitle, divider: index != 0) {
                                HStack(spacing: 8) {
                                    Text(verbatim: macRuleSummary(for: field))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(PMColor.textMuted)
                                    MacSTButton(title: String(localized: "edit")) {
                                        macEditingField = field
                                    }
                                }
                            }
                            .accessibilityIdentifier("scraping.rule." + field.rawValue)
                        }
                    }
                }
                .padding(.horizontal, MacSheetMetrics.horizontalPadding)
                .padding(.vertical, 14)
            }
            .frame(maxHeight: .infinity)

            MacSheetFooter {
                Menu("scrape_rules_all_fields") {
                    ForEach(ScrapeFieldMode.allCases, id: \.self) { mode in
                        Button(mode.label) {
                            applyModeToAllFields(mode)
                        }
                    }
                }
                .fixedSize()
            } trailing: {
                Button("done") { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func macFieldDetail(_ field: ScrapeField) -> some View {
        let sources = enabledSources(for: field)
        let preferredSource = preferredSourceBinding(for: field, in: sources)
        return VStack(spacing: 0) {
            MacSheetHeader(
                Text(field.label),
                subtitle: Text("scrape_field_rules"),
                systemImage: "slider.horizontal.3",
                onBack: { macEditingField = nil },
                onClose: { dismiss() }
            )

            ScrollView(.vertical) {
                MacSTGroup {
                    MacSTRow(String(localized: "scrape_field_rules"), divider: false) {
                        MacSTPicker(
                            selection: $settings.fieldRules[field].mode,
                            options: ScrapeFieldMode.allCases.map { ($0, $0.macTitle) },
                            width: 180
                        )
                    }
                    if settings.fieldRules[field].mode != .skip {
                        MacSTRow(String(localized: "scrape_preferred_source")) {
                            MacSTPicker(
                                selection: preferredSource,
                                options: [(String?.none, String(localized: "scrape_source_order"))]
                                    + sources.map { (Optional($0.type.rawValue), $0.displayName) },
                                width: 180
                            )
                        }
                    }
                }
                .padding(.horizontal, MacSheetMetrics.horizontalPadding)
                .padding(.vertical, 14)
            }
            .frame(maxHeight: .infinity)

            MacSheetFooter {
                Button("back_to_options") { macEditingField = nil }
                    .buttonStyle(.macSheet)
            } trailing: {
                Button("done") { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func macRuleSummary(for field: ScrapeField) -> String {
        let rule = settings.fieldRules[field]
        if let source = settings.sources.first(where: { $0.isEnabled && $0.type.rawValue == rule.preferredSource }),
           rule.mode != .skip {
            return "\(source.displayName) · \(rule.mode.macTitle)"
        }
        return rule.mode.macTitle
    }
    #endif

    private func enabledSources(for field: ScrapeField) -> [ScraperSourceConfig] {
        settings.sources.filter { field.isSupported(by: $0.type) && $0.isEnabled }
    }

    private func preferredSourceBinding(
        for field: ScrapeField,
        in sources: [ScraperSourceConfig]
    ) -> Binding<String?> {
        Binding<String?>(
            snapshot: sources.first { $0.type.rawValue == settings.fieldRules[field].preferredSource }?.type.rawValue,
            set: { settings.fieldRules[field].preferredSource = $0 }
        )
    }

    private func applyModeToAllFields(_ mode: ScrapeFieldMode) {
        var rules = settings.fieldRules
        for field in ScrapeField.allCases { rules[field].mode = mode }
        settings.fieldRules = rules
    }
}

extension ScrapeField {
    var label: LocalizedStringKey {
        switch self {
        case .title: "title"
        case .artist: "artist_label"
        case .album: "album_label"
        case .albumArtist: "album_metadata_album_artist"
        case .year: "library_release_date_title"
        case .track: "tag_editor_track"
        case .disc: "tag_editor_disc"
        case .genre: "genre"
        case .cover: "cover"
        case .lyrics: "lyrics_title"
        }
    }

    #if os(macOS)
    fileprivate var macTitle: String {
        switch self {
        case .title: String(localized: "title")
        case .artist: String(localized: "artist_label")
        case .album: String(localized: "album_label")
        case .albumArtist: String(localized: "album_metadata_album_artist")
        case .year: String(localized: "library_release_date_title")
        case .track: String(localized: "tag_editor_track")
        case .disc: String(localized: "tag_editor_disc")
        case .genre: String(localized: "genre")
        case .cover: String(localized: "cover")
        case .lyrics: String(localized: "lyrics_title")
        }
    }
    #endif

    func isSupported(by type: MusicScraperType) -> Bool {
        switch self {
        case .cover: type.supportsCover
        case .lyrics: type.supportsLyrics
        default: type.supportsMetadata
        }
    }
}

private extension ScrapeFieldMode {
    var label: LocalizedStringKey {
        switch self {
        case .inherit: "ai_route_follow_default"
        case .skip: "skip"
        case .fillMissing: "scrape_rule_fill"
        case .overwrite: "scrape_rule_overwrite"
        }
    }

    #if os(macOS)
    var macTitle: String {
        switch self {
        case .inherit: String(localized: "ai_route_follow_default")
        case .skip: String(localized: "skip")
        case .fillMissing: String(localized: "scrape_rule_fill")
        case .overwrite: String(localized: "scrape_rule_overwrite")
        }
    }
    #endif
}
