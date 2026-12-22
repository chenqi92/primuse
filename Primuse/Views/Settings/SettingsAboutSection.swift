import SwiftUI

private extension SettingsPage {
    @MainActor static var aboutLinks: [SettingsPage] {
        DeveloperTipStore.shared.isAvailable ? [.feedback, .developerTips, .licenses] : [.feedback, .licenses]
    }

    var aboutAnchor: String { self == .licenses ? "about.licenses" : id }
}

struct SettingsAboutSection: View {
    var body: some View {
        Section {
            NavigationLink(value: SettingsDestination.page(.versionUpdates, nil)) {
                VersionUpdateLabel()
            }
            .settingsAnchor("about.version")
            .accessibilityIdentifier("settings.about.versionUpdates")
            ForEach(SettingsPage.aboutLinks) { page in
                NavigationLink(value: SettingsDestination.page(page, nil)) {
                    Label(LocalizedStringKey(page.titleKey), systemImage: page.icon)
                }
                .settingsAnchor(page.aboutAnchor)
                .accessibilityIdentifier("settings.about." + page.rawValue)
            }
        } header: {
            Text("about")
        }
        .settingsAnchor("page.about")
    }
}

#if os(macOS)
struct MacSettingsAboutLinks: View {
    let open: (SettingsPage) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(SettingsPage.aboutLinks) { page in
                if page != .feedback { Divider().padding(.leading, 46) }
                Button { open(page) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: page.icon).foregroundStyle(PMColor.brand).frame(width: 20)
                        Text(LocalizedStringKey(page.titleKey))
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 15)
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .settingsAnchor(page.aboutAnchor)
            }
        }
        .background(PMColor.bgElev, in: .rect(cornerRadius: 12))
    }
}
#endif
