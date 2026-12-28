import SwiftUI
import PrimuseKit

extension ScrobbleSettingsView {
    // MARK: - Threshold & Source Filter (iOS)

    var listenRuleSection: some View {
        Section {
            Picker(selection: listenPercentBinding) {
                ForEach(ListenCountRule.percentChoices, id: \.self) { percent in
                    Text(verbatim: Self.percentText(percent)).tag(percent)
                }
            } label: {
                SettingsInfoLabel("listen_rule_percent") {
                    Text("listen_rule_percent_info")
                }
            }
            .settingsAnchor("scrobble.listenPercent")

            Toggle(isOn: $settings.listenCountRule.countsAfterFourMinutes) {
                SettingsInfoLabel("listen_rule_long_track") {
                    Text("listen_rule_long_track_info")
                }
            }
            .settingsAnchor("scrobble.listenLongTrack")

            if settings.listenCountRule.countsAfterFourMinutes {
                Picker("listen_rule_seconds_cap", selection: listenSecondsCapBinding) {
                    ForEach(ListenCountRule.secondsCapChoices, id: \.self) { seconds in
                        Text(verbatim: Self.secondsText(seconds)).tag(seconds)
                    }
                }
                .settingsAnchor("scrobble.listenSecondsCap")

                Picker("listen_rule_match_mode", selection: $settings.listenCountRule.thresholdMatchMode) {
                    Text("listen_rule_match_either").tag(ListenCountRule.ThresholdMatchMode.whicheverComesFirst)
                    Text("listen_rule_match_both").tag(ListenCountRule.ThresholdMatchMode.bothRequired)
                }
                .settingsAnchor("scrobble.listenMatchMode")
            }

            Toggle(isOn: $settings.countsListeningHistoryByRule) {
                SettingsInfoLabel("listen_rule_local_history") {
                    Text("listen_rule_local_history_info")
                }
            }
            .settingsAnchor("scrobble.listenLocalHistory")
        } header: {
            Text("listen_rule_section")
        }
    }

    @ViewBuilder
    var sourceFilterSection: some View {
        let sources = scrobbleFilterableSources
        if !sources.isEmpty {
            Section {
                ForEach(sources) { source in
                    Toggle(isOn: sourceScrobbleBinding(source.id)) {
                        Label(source.name, systemImage: source.type.iconName)
                    }
                }
            } header: {
                Text("scrobble_sources_section")
            } footer: {
                Text("scrobble_sources_footer")
            }
        }
    }

    // MARK: - Threshold & Source Filter (macOS)

    #if os(macOS)
    var macRulesSection: some View {
        MacSTSection(String(localized: "listen_rule_section")) {
            MacSTGroup {
                MacSTRow(
                    String(localized: "listen_rule_percent"),
                    help: String(localized: "listen_rule_percent_info"),
                    divider: false
                ) {
                    MacSTPicker(
                        selection: listenPercentBinding,
                        options: ListenCountRule.percentChoices.map { ($0, Self.percentText($0)) },
                        width: 110
                    )
                }
                .settingsAnchor("scrobble.listenPercent")

                MacSTRow(
                    String(localized: "listen_rule_long_track"),
                    help: String(localized: "listen_rule_long_track_info")
                ) {
                    MacSTToggle(isOn: $settings.listenCountRule.countsAfterFourMinutes)
                }
                .settingsAnchor("scrobble.listenLongTrack")

                if settings.listenCountRule.countsAfterFourMinutes {
                    MacSTRow(String(localized: "listen_rule_seconds_cap")) {
                        MacSTPicker(
                            selection: listenSecondsCapBinding,
                            options: ListenCountRule.secondsCapChoices.map { ($0, Self.secondsText($0)) },
                            width: 110
                        )
                    }
                    .settingsAnchor("scrobble.listenSecondsCap")

                    MacSTRow(String(localized: "listen_rule_match_mode")) {
                        MacSTPicker(
                            selection: $settings.listenCountRule.thresholdMatchMode,
                            options: [
                                (ListenCountRule.ThresholdMatchMode.whicheverComesFirst, String(localized: "listen_rule_match_either")),
                                (ListenCountRule.ThresholdMatchMode.bothRequired, String(localized: "listen_rule_match_both")),
                            ],
                            width: 160
                        )
                    }
                    .settingsAnchor("scrobble.listenMatchMode")
                }

                MacSTRow(
                    String(localized: "listen_rule_local_history"),
                    help: String(localized: "listen_rule_local_history_info")
                ) {
                    MacSTToggle(isOn: $settings.countsListeningHistoryByRule)
                }
                .settingsAnchor("scrobble.listenLocalHistory")

                MacSTRow(
                    String(localized: "scrobble_report_to_server"),
                    help: String(localized: "scrobble_report_to_server_footer")
                ) {
                    MacSTToggle(isOn: $settings.reportPlaybackToServer)
                }
                .settingsAnchor("scrobble.server")
            }
        }
    }

    @ViewBuilder
    var macSourceFilterSection: some View {
        let sources = scrobbleFilterableSources
        if !sources.isEmpty {
            MacSTSection(String(localized: "scrobble_sources_section")) {
                MacSTGroup {
                    ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                        MacSTRow(
                            source.name,
                            help: index == 0 ? String(localized: "scrobble_sources_footer") : nil,
                            divider: index > 0
                        ) {
                            MacSTToggle(isOn: sourceScrobbleBinding(source.id))
                        }
                    }
                }
            }
        }
    }
    #endif

    // MARK: - Bindings & Formatters

    var scrobbleFilterableSources: [MusicSource] {
        (sourcesStore?.sources ?? []).filter { !$0.isDeleted }
    }

    var listenPercentBinding: Binding<Int> {
        Binding(
            snapshot: settings.listenCountRule.effectivePercent,
            set: { settings.listenCountRule.percent = $0 }
        )
    }

    var listenSecondsCapBinding: Binding<Int> {
        Binding(
            snapshot: settings.listenCountRule.effectiveSecondsChoice,
            set: { settings.listenCountRule.customSecondsThreshold = $0 }
        )
    }

    func sourceScrobbleBinding(_ sourceID: String) -> Binding<Bool> {
        Binding(
            snapshot: settings.isSourceScrobbleEnabled(sourceID),
            set: { settings.setSourceScrobbleEnabled($0, for: sourceID) }
        )
    }

    static func percentText(_ percent: Int) -> String {
        percent.formatted(.percent)
    }

    static func secondsText(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
    }
}
