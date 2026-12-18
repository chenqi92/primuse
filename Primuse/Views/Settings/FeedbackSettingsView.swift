import SwiftUI
import PrimuseKit

struct FeedbackSettingsView: View {
    #if os(macOS)
    var openDiagnostics: () -> Void = {}
    #else
    @State private var reportCount = 0
    #endif

    var body: some View {
        List {
            Section {
                externalLink("github_bug_report", icon: "exclamationmark.bubble", url: feedbackURL(.bugReport))
                    .settingsAnchor("about.bugReport")
                externalLink("github_feature_request", icon: "lightbulb", url: feedbackURL(.featureRequest))
                    .settingsAnchor("about.featureRequest")
            } header: {
                HStack {
                    SettingsInfoHeader("about_feedback_section") { Text("github_feedback_hint") }
                    Spacer()
                    Text(verbatim: "GitHub Issues").textCase(nil)
                }
            }

            Section {
                #if os(macOS)
                Button(action: openDiagnostics) {
                    HStack {
                        Label("Diagnostic Logs", systemImage: "stethoscope")
                        Spacer()
                        Image(systemName: "macwindow.on.rectangle").foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .settingsAnchor("about.diagnostics")
                #else
                NavigationLink(value: SettingsDestination.page(.diagnostics, nil)) {
                    HStack {
                        Label("diagnostics_title", systemImage: "stethoscope")
                        Spacer()
                        if reportCount > 0 {
                            Text(reportCount, format: .number).foregroundStyle(.secondary)
                        }
                    }
                }
                .onAppear {
                    let diagnostics = AppServices.shared.crashDiagnostics
                    reportCount = diagnostics.collectsSystemReports ? diagnostics.reports().count : 0
                }
                .settingsAnchor("about.diagnostics")
                #endif
            }

            Section {
                externalLink("about_rate", icon: "star", url: PrimuseAppStore.reviewURL)
                    .settingsAnchor("about.rate")
            } header: {
                Text(verbatim: "App Store").textCase(nil)
            }
        }
        #if os(iOS)
        .navigationTitle("about_feedback")
        .navigationBarTitleDisplayMode(.inline)
        #else
        .environment(\.defaultMinListRowHeight, 42)
        #endif
    }

    private func feedbackURL(_ template: IssueFeedbackLink.Template) -> URL {
        IssueFeedbackLink.url(for: template, environment: RunningAppEnvironment.diagnosticEnvironment(),
                              platform: RunningAppEnvironment.issuePlatform)
    }

    private func externalLink(_ title: LocalizedStringKey, icon: String, url: URL) -> some View {
        Link(destination: url) {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
