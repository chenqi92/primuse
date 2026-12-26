import SwiftUI
import PrimuseKit

private struct VersionAppIcon: View {
    let size: CGFloat

    var body: some View {
        #if os(iOS)
        let service = AppIconService.shared
        let name = service.availableOptions.first(where: { $0.id == service.currentIconID })?.previewAsset ?? "AppIconPreview"
        #else
        let name = MacAppIcon.option(for: MacUIPreferences.shared.appIconID).previewAsset
        #endif
        Image(name)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct VersionUpdateLabel: View {
    @Environment(AppUpdateChecker.self) private var checker
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                layout {
                    Text("about_versions")
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 5) }
                    if let update = checker.reminder {
                        Text(verbatim: String(format: String(localized: "about_new_version"), update.version))
                            .font(.subheadline.weight(.medium)).foregroundStyle(.tint)
                    } else {
                        Text(verbatim: checker.installedVersion).foregroundStyle(.secondary)
                    }
                }
                if let line = BuildReleaseNotes.storeEntries(checker.reminder?.releaseNotes).first {
                    Text(verbatim: line.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        } icon: {
            VersionAppIcon(size: 24)
        }
    }
}

struct VersionUpdateView: View {
    var checkOnOpen = false
    #if os(macOS)
    var openHiddenIcons: () -> Void = {}
    #else
    @State private var showsHiddenAppIcons = false
    #endif
    @State private var iconEasterEgg = AppIconEasterEggTrigger()
    @Environment(AppUpdateChecker.self) private var checker
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var expanded = false
    @State private var showDetails = false

    private var update: AppUpdateChecker.UpdateInfo? { checker.newerVersion }
    private var installed: BuildReleaseNotes? {
        guard checker.installedVersion == Bundle.main.appVersion else { return nil }
        return BuildReleaseNotes.current
    }
    // 商店信息只用于顶部卡片，各构建的历史始终来自安装包。
    private var storeRelease: AppUpdateChecker.UpdateInfo? {
        if let update { return update }
        guard Bundle.main.distributionChannel == .appStore, let info = checker.latestUpdateInfo,
              info.version == checker.installedVersion, info.releaseNotes != nil else { return nil }
        return info
    }
    private var entries: [BuildReleaseNotes.Entry] {
        if let storeRelease { return BuildReleaseNotes.storeEntries(storeRelease.releaseNotes) }
        return installed?.entries() ?? []
    }

    private var releaseDate: String? {
        if let storeRelease { return storeRelease.releaseDate?.formatted(date: .abbreviated, time: .omitted) }
        return installed?.formattedDate
    }

    var body: some View {
        Group {
            #if os(macOS)
            contents
            #else
            ScrollView {
                contents
                    .padding(16)
                    .frame(maxWidth: 660)
                    .frame(maxWidth: .infinity)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .sheet(isPresented: $showsHiddenAppIcons) { HiddenAppIconSettingsView() }
            .navigationTitle("about_versions")
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .task {
            if checkOnOpen {
                await checker.checkForUpdate(force: true, userInitiated: true)
            } else {
                await checker.checkForUpdate()
            }
        }
        .onChange(of: update?.version) { _, _ in expanded = false }
        .onDisappear { iconEasterEgg = AppIconEasterEggTrigger() }
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 12) {
            if checker.lastErrorMessage != nil && !checker.isChecking {
                HStack {
                    Label("Couldn't Check for Updates", systemImage: "exclamationmark.circle")
                    Spacer()
                    checkButton
                }
                .font(.subheadline)
                .padding(.horizontal, 10)
            }

            VStack(alignment: .leading, spacing: 18) {
                header
                if update != nil || !entries.isEmpty {
                    Divider()
                    notes
                }
                #if os(iOS)
                if update != nil { updateButton }
                #endif
            }
            .padding(20)
            #if os(iOS)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 24))
            #else
            .background(PMColor.bgElev, in: RoundedRectangle(cornerRadius: 16))
            #endif
            .settingsAnchor("about.version")
            .accessibilityIdentifier("settings.version.card")

            ViewThatFits(in: .horizontal) {
                HStack { currentBuild.fixedSize(); Spacer(); secondaryActions.fixedSize() }
                VStack(alignment: .leading, spacing: 4) { currentBuild; secondaryActions }
            }
            .font(.footnote)
            .padding(.horizontal, 6)
            .settingsAnchor("about.update")
            if showDetails { details }
            historySection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 13))
        return layout {
            VersionAppIcon(size: 54)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Primuse \(update?.version ?? installed?.displayVersion ?? checker.installedVersion)")
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                status.font(.subheadline)
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            #if os(macOS)
            if update != nil { updateButton }
            #endif
        }
    }

    @ViewBuilder private var status: some View {
        if checker.isChecking {
            Text("Checking for Updates").foregroundStyle(.secondary)
        } else if update != nil {
            Text("Update Available").foregroundStyle(.tint)
        } else if Bundle.main.isTestFlightInstall {
            Text(verbatim: "TestFlight").foregroundStyle(.secondary)
        } else if Bundle.main.distributionChannel == .testFlight {
            // 收据同样是 sandboxReceipt、却带着描述文件的包(Ad Hoc、开发签名):不冒称 TestFlight,也不拿 App Store 的版本比。
            Text("about_installed").foregroundStyle(.secondary)
        } else if let store = checker.latestUpdateInfo, store.version == checker.installedVersion {
            Label("check_for_updates_up_to_date", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else if let store = checker.latestUpdateInfo {
            Text(verbatim: "App Store · \(store.version)").foregroundStyle(.secondary)
        } else {
            Text("about_installed").foregroundStyle(.secondary)
        }
    }

    private var notes: some View {
        let all = entries
        let canExpand = all.count > 3 || all.prefix(3).contains { $0.title.count > 100 || $0.body.count > 160 }
        return VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .firstTextBaseline) {
                Text("update_whats_new").font(.headline)
                Spacer()
                if let releaseDate {
                    Text(verbatim: releaseDate).font(.caption).foregroundStyle(.secondary)
                }
            }
            if all.isEmpty {
                Text("App Store does not provide release notes yet.").font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(Array(all.prefix(expanded ? all.count : 3).enumerated()), id: \.offset) { _, entry in
                entryRow(entry, condensed: canExpand && !expanded)
            }
            if canExpand {
                Button {
                    expanded.toggle()
                } label: {
                    Label(LocalizedStringKey(expanded ? "update_show_less" : "update_show_more"),
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func entryRow(_ entry: BuildReleaseNotes.Entry, condensed: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: entry.body.isEmpty ? "circle.fill" : "checkmark.circle")
                .font(entry.body.isEmpty ? .system(size: 6) : .body)
                .padding(.top, entry.body.isEmpty ? 7 : 1)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: entry.title)
                    .font(entry.body.isEmpty ? .subheadline : .subheadline.weight(.semibold))
                if !entry.body.isEmpty {
                    Text(verbatim: entry.body).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(condensed ? 4 : nil)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
    }

    @ViewBuilder private var historySection: some View {
        let releases = installed?.releases(includingCurrent: storeRelease != nil) ?? []
        if !releases.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Label("update_history", systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                ForEach(releases, id: \.build) { release in
                    Divider()
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 15) {
                            ForEach(Array(release.entries().enumerated()), id: \.offset) { _, entry in
                                entryRow(entry, condensed: false)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack { historyLabel(release) }.fixedSize()
                            VStack(alignment: .leading, spacing: 4) { historyLabel(release) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("settings.history.\(release.build)")
                }
            }
            .padding(20)
            #if os(iOS)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 24))
            #else
            .background(PMColor.bgElev, in: RoundedRectangle(cornerRadius: 16))
            #endif
        }
    }

    @ViewBuilder private func historyLabel(_ release: BuildReleaseNotes) -> some View {
        Text(verbatim: release.displayVersion).font(.subheadline.weight(.semibold))
        if let date = release.formattedDate {
            Text(verbatim: date).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var currentBuild: some View {
        Text(verbatim: String(format: String(localized: "about_current_version"),
                              "\(checker.installedVersion) (\(Bundle.main.appBuildNumber))"))
            .foregroundStyle(.secondary)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
            .onTapGesture {
                guard iconEasterEgg.recordTap() else { return }
                #if os(macOS)
                openHiddenIcons()
                #else
                showsHiddenAppIcons = true
                #endif
            }
            .accessibilityIdentifier("settings.about.version")
    }

    private var updateButton: some View {
        Button {
            checker.openAppStore()
        } label: {
            HStack(spacing: 6) {
                Text("about_store_update")
                Image(systemName: "arrow.up.forward")
            }
            .font(.body.weight(.semibold))
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: 48)
            #endif
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .disabled(checker.isChecking)
        .accessibilityIdentifier("settings.update.store")
    }

    private var secondaryActions: some View {
        HStack(spacing: 8) {
            if checker.lastErrorMessage == nil || checker.isChecking { checkButton }
            Menu {
                if update != nil {
                    Button("update_banner_later") { checker.snooze() }
                    Button("update_banner_skip") { checker.skipCurrentVersion() }
                }
                if checker.storeURL != nil { Button("Open App Store") { checker.openAppStore() } }
                Button("about_version_details") { showDetails.toggle() }
            } label: {
                Label("a11y_more_actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                    .font(.body)
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
        }
    }

    private var checkButton: some View {
        Button {
            Task { await checker.checkForUpdate(force: true, userInitiated: true) }
        } label: {
            HStack(spacing: 5) {
                if checker.isChecking {
                    ProgressView().controlSize(.small)
                    Text("Checking...")
                } else if checker.lastErrorMessage != nil {
                    Text("retry")
                } else {
                    Label("Check Again", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
        }
        .buttonStyle(.borderless)
        .disabled(checker.isChecking)
        .accessibilityIdentifier("settings.update.retry")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let info = checker.latestUpdateInfo {
                LabeledContent(String("App Store"), value: "\(info.trackName ?? "Primuse") \(info.version)")
                if storeRelease == nil, let storeNotes = info.releaseNotes {
                    Text(verbatim: storeNotes)
                }
                if let minimum = info.minimumOSVersion {
                    LabeledContent("Minimum OS", value: checker.platformName + " " + minimum)
                }
                if let date = info.releaseDate {
                    LabeledContent("Release Date", value: date.formatted(date: .abbreviated, time: .omitted))
                }
            }
            if let last = checker.lastCheckedAt {
                Text(verbatim: String(format: String(localized: "Last checked: %@"),
                                      last.formatted(date: .abbreviated, time: .shortened)))
            }
            if let error = checker.lastErrorMessage { Text(verbatim: error) }
            Text("Auto-check for updates (daily)")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .textSelection(.enabled)
    }
}
