import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

struct SourceNetworkAccessNotice: View {
    @Environment(\.openURL) private var openURL
    let restriction: SourceNetworkRestriction

    private var message: LocalizedStringKey {
        switch restriction {
        case .wifi: "source_access_wifi_denied"
        case .cellular: "source_access_cellular_denied"
        case .localNetwork: "source_access_local_denied"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(message).fixedSize(horizontal: false, vertical: true)
                Button("open_system_settings") {
                    #if os(iOS)
                    let address = UIApplication.openSettingsURLString
                    #else
                    let address = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
                    #endif
                    if let url = URL(string: address) { openURL(url) }
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("sourceNetwork.openSettings")
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
}

struct SourceAddressNetworkNotice: View {
    @Environment(NetworkDiscoveryService.self) private var discovery: NetworkDiscoveryService?
    let reading: SourceAddressFormPolicy.FormReading
    let rows: [SourceAddressRow]
    let selected: UUID?

    var usesLocalNetwork: Bool {
        zip(rows, reading.rows).contains { row, parsed in
            guard selected == nil || selected == row.id, case .endpoint(let endpoint) = parsed else { return false }
            return endpoint.slot != nil && endpoint.hostClass == .lan
        }
    }

    var body: some View {
        if let restriction = SourceNetworkRestriction.resolve(
            reason: NetworkMonitor.shared.unsatisfiedReason,
            bonjourDenied: discovery?.localNetworkDenied == true,
            usesLocalNetwork: usesLocalNetwork
        ) {
            SourceNetworkAccessNotice(restriction: restriction)
        }
    }
}

extension SourceTypeSelectionView {
    private var discoveryRestriction: SourceNetworkRestriction? {
        SourceNetworkRestriction.resolve(
            reason: NetworkMonitor.shared.unsatisfiedReason,
            bonjourDenied: discoveryService.localNetworkDenied,
            usesLocalNetwork: true
        )
    }

    var trimmedSearchQuery: String {
        SourceCatalogPresentationPolicy.normalizedQuery(searchQuery)
    }

    var isSearchingCatalog: Bool {
        !trimmedSearchQuery.isEmpty
    }

    var filteredDiscoveredDevices: [DiscoveredDevice] {
        guard isSearchingCatalog else { return discoveryService.devices }
        return discoveryService.devices.filter { device in
            SourceCatalogPresentationPolicy.matchesDevice(
                name: device.name,
                host: device.host,
                sourceType: device.sourceType,
                query: trimmedSearchQuery
            )
        }
    }

    var filteredAppleSectionTypes: [MusicSourceType] {
        guard isSearchingCatalog else { return appleSectionTypes }
        return appleSectionTypes.filter {
            SourceCatalogPresentationPolicy.matches(type: $0, query: trimmedSearchQuery)
        }
    }

    var showsLocalSection: Bool {
        SourceCatalogPresentationPolicy.matchesLocalSection(
            query: trimmedSearchQuery,
            localizedTitles: [
                String(localized: "local_add_title"),
                String(localized: "local_add_subtitle"),
                WiFiTransferText.string("wifiReceiveTitle"),
            ]
        )
    }

    var filteredCollapsibleGroups: [(category: SourceCategory, types: [MusicSourceType])] {
        SourceCatalogPresentationPolicy.filteredGroups(query: trimmedSearchQuery)
    }

    func isCategoryExpanded(_ category: SourceCategory) -> Bool {
        SourceCatalogPresentationPolicy.isCategoryExpanded(
            category,
            query: trimmedSearchQuery,
            manuallyExpanded: expandedCategories
        )
    }

    func toggleCategoryExpansion(_ category: SourceCategory) {
        withAnimation(.snappy(duration: 0.22)) {
            if expandedCategories.contains(category) {
                expandedCategories.remove(category)
            } else {
                expandedCategories.insert(category)
            }
        }
    }

    // MARK: - macOS layout

    #if os(macOS)
    var macSheet: some View {
        let groups = filteredCollapsibleGroups
        let appleTypes = filteredAppleSectionTypes
        let devices = filteredDiscoveredDevices
        let showsLocal = showsLocalSection
        let hasAnySearchMatch = !devices.isEmpty || showsLocal || !appleTypes.isEmpty || !groups.isEmpty

        return VStack(spacing: 0) {
            macSheetChrome

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    if !isSearchingCatalog || !devices.isEmpty {
                        macDiscoverySection(devices: devices)
                    }
                    if !isSearchingCatalog {
                        PalveniConnectPickerDiscoverySection { addTarget = .palveniConnect($0) }
                    }
                    if showsLocal {
                        macProtocolSection(
                            title: SourceCategory.local.displayNameFallback,
                            types: [.local]
                        )
                    }
                    if !appleTypes.isEmpty {
                        macProtocolSection(
                            title: "Apple",
                            types: appleTypes
                        )
                    }
                    ForEach(groups, id: \.category) { group in
                        macCollapsibleProtocolSection(
                            category: group.category,
                            types: group.types
                        )
                    }
                    if isSearchingCatalog && !hasAnySearchMatch {
                        ContentUnavailableView.search(text: trimmedSearchQuery)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .padding(.bottom, 80)
            }

            macSheetFooter
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 560, idealHeight: 680)
        .background(PMColor.bg.ignoresSafeArea())
        .foregroundStyle(PMColor.text)
        .tint(theme.uiAccentColor)
    }

    private var macSheetChrome: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("add_source")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Text("select_source_type")
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textFaint)
            }
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(PMColor.textMuted)
                TextField("search_title", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(PMColor.textFaint)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .frame(width: 190, height: 28)
            .background(PMColor.card, in: .rect(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
            }
        }
        .frame(height: 56)
        .padding(.horizontal, 18)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }

    private func macDiscoverySection(devices: [DiscoveredDevice]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                macSectionLabel("discovered_devices")
                if discoveryService.isDiscovering {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
                if !discoveryService.isDiscovering {
                    Button("rescan") { discoveryService.startDiscovery() }
                        .font(.system(size: 11.5))
                        .buttonStyle(.plain)
                        .foregroundStyle(PMColor.textMuted)
                }
            }

            if let restriction = discoveryRestriction {
                SourceNetworkAccessNotice(restriction: restriction)
            }
            if devices.isEmpty && discoveryRestriction == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(discoveryService.isDiscovering ? "discovering_devices" : "no_files_found")
                        .font(.system(size: 12.5))
                        .foregroundStyle(PMColor.textMuted)
                    Spacer()
                }
                .padding(12)
                .pmCard(cornerRadius: 8)
                .pmAppearFade(.contentAppear)
            } else if !devices.isEmpty {
                LazyVGrid(columns: macGridColumns, alignment: .leading, spacing: 8) {
                    ForEach(devices) { device in
                        macDeviceTile(device)
                            .pmFadeTransition(motion: .list)
                    }
                }
                .pmAppearFade(.contentAppear)
            }
        }
    }

    private func macCollapsibleProtocolSection(category: SourceCategory, types: [MusicSourceType]) -> some View {
        let expanded = isCategoryExpanded(category)
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                toggleCategoryExpansion(category)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: SourceCatalogPresentationPolicy.iconName(for: category))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(theme.uiAccentColor)
                        .frame(width: 18)
                    Text(verbatim: category.displayNameFallback)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Spacer(minLength: 8)
                    Text("\(types.count)")
                        .font(.system(size: 11.5, design: .rounded).monospacedDigit())
                        .foregroundStyle(PMColor.textMuted)
                    if !isSearchingCatalog {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PMColor.textFaint)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PMColor.card, in: .rect(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                }
            }
            .buttonStyle(.plain)
            .disabled(isSearchingCatalog)
            .accessibilityIdentifier("sourceCategory.\(category.rawValue)")

            if expanded {
                LazyVGrid(columns: macGridColumns, alignment: .leading, spacing: 8) {
                    ForEach(types, id: \.self) { type in
                        macSourceTypeTile(type)
                    }
                }
            }
        }
    }

    private func macProtocolSection(title: String, types: [MusicSourceType]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            macSectionLabelText(title)
            LazyVGrid(columns: macGridColumns, alignment: .leading, spacing: 8) {
                ForEach(types, id: \.self) { type in
                    macSourceTypeTile(type)
                }
            }
        }
    }

    private var macGridColumns: [GridItem] {
        [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
    }

    private func macSourceTypeTile(_ type: MusicSourceType) -> some View {
        Button {
            guard !type.isAwaitingPublicAPI else { return }
            pendingType = type
        } label: {
            HStack(spacing: 10) {
                Text(String(type.rawValue.prefix(2)).uppercased())
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.uiAccentColor)
                    .frame(width: 28, height: 28)
                    .background(theme.uiAccentColor.opacity(0.16), in: .rect(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 2) {
                    Text(type == .local ? String(localized: "local_add_title") : type.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                        .lineLimit(1)
                    Text(type == .local ? String(localized: "local_add_subtitle") : type.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(PMColor.textFaint)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)
                if type.isAwaitingPublicAPI {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(PMColor.warn)
                } else if type.supports2FA {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(PMColor.warn)
                }
                if !type.isAwaitingPublicAPI {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PMColor.textFaint)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tileBackground(selected: pendingType == type), in: .rect(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(pendingType == type ? theme.uiAccentColor.opacity(0.55) : PMColor.cardBorder, lineWidth: 0.5)
            }
            .pmAnimation(.hover, value: pendingType == type)
        }
        .buttonStyle(.pmPressable)
        .disabled(type.isAwaitingPublicAPI)
        .opacity(type.isAwaitingPublicAPI ? 0.62 : 1)
        .onTapGesture(count: 2) {
            selectSourceType(type)
        }
    }

    private func macDeviceTile(_ device: DiscoveredDevice) -> some View {
        Button {
            guard !device.sourceType.isAwaitingPublicAPI else { return }
            addTarget = .device(device)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: device.sourceType.iconName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(PMColor.ok, in: .rect(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                        .lineLimit(1)
                    Text(device.sourceType.isAwaitingPublicAPI
                         ? "\(device.sourceType.displayName) · \(device.sourceType.subtitle)"
                         : "\(device.sourceType.displayName) · \(device.host)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(PMColor.textFaint)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)
                if device.sourceType.isAwaitingPublicAPI {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.warn)
                } else {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.ok)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pmCard(cornerRadius: 8)
        }
        .buttonStyle(.pmPressable)
        .disabled(device.sourceType.isAwaitingPublicAPI)
        .opacity(device.sourceType.isAwaitingPublicAPI ? 0.62 : 1)
    }

    private var macSheetFooter: some View {
        HStack(spacing: 10) {
            Spacer()
            Button("cancel") { dismiss() }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .font(.system(size: 12))
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PMColor.cardBorder, lineWidth: 0.5) }

            Button {
                if let pendingType {
                    selectSourceType(pendingType)
                }
            } label: {
                Text("next")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .background((pendingType == nil || pendingType?.isAwaitingPublicAPI == true ? PMColor.textFaint : theme.uiAccentColor), in: .rect(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .disabled(pendingType == nil || pendingType?.isAwaitingPublicAPI == true)
        }
        .padding(.horizontal, 18)
        .frame(height: 64)
        .background(PMColor.bg)
        .overlay(alignment: .top) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }

    private func macSectionLabel(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.8)
            .textCase(.uppercase)
            .foregroundStyle(PMColor.textFaint)
    }

    private func macSectionLabelText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.8)
            .textCase(.uppercase)
            .foregroundStyle(PMColor.textFaint)
    }

    private func tileBackground(selected: Bool) -> Color {
        selected ? theme.uiAccentColor.opacity(0.14) : PMColor.card
    }
    #endif

    // MARK: - iOS layout

    #if os(iOS)
    var iosList: some View {
        let groups = filteredCollapsibleGroups
        let appleTypes = filteredAppleSectionTypes
        let devices = filteredDiscoveredDevices
        let showsLocal = showsLocalSection
        let hasAnySearchMatch = !devices.isEmpty || showsLocal || !appleTypes.isEmpty || !groups.isEmpty

        return List {
            if !isSearchingCatalog || !devices.isEmpty {
                iosDiscoverySection(devices: devices)
            }
            if !isSearchingCatalog {
                PalveniConnectPickerDiscoverySection { addTarget = .palveniConnect($0) }
            }
            if let localImportProgress {
                iosLocalImportProgressSection(localImportProgress)
            }
            if showsLocal {
                iosLocalImportSection
            }
            if !appleTypes.isEmpty {
                Section(header: Text(verbatim: "Apple")) {
                    ForEach(appleTypes, id: \.self) { type in
                        Button {
                            selectSourceType(type)
                        } label: {
                            iosSourceTypeRow(type)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if isSearchingCatalog {
                ForEach(groups, id: \.category) { group in
                    Section(header: Text(group.category.displayNameFallback)) {
                        ForEach(group.types, id: \.self) { type in
                            iosSelectableSourceRow(type)
                        }
                    }
                }
                if !hasAnySearchMatch {
                    Section {
                        ContentUnavailableView.search(text: trimmedSearchQuery)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                }
            } else {
                ForEach(groups, id: \.category) { group in
                    Section {
                        iosCategoryHeaderButton(category: group.category, count: group.types.count)
                        if isCategoryExpanded(group.category) {
                            ForEach(group.types, id: \.self) { type in
                                iosSelectableSourceRow(type)
                            }
                        }
                    }
                }
            }
        }
        .searchable(
            text: $searchQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text("search_title")
        )
        .navigationTitle("select_source_type")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("cancel") {
                    cancelLocalImport()
                    dismiss()
                }
            }
        }
    }

    private func iosCategoryHeaderButton(category: SourceCategory, count: Int) -> some View {
        let expanded = isCategoryExpanded(category)
        return Button {
            toggleCategoryExpansion(category)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SourceCatalogPresentationPolicy.iconName(for: category))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 36, height: 36)
                    .background(Color.accentColor.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                Text(category.displayNameFallback)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)

                Spacer()

                Text("\(count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)

                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sourceCategory.\(category.rawValue)")
    }

    private func iosSelectableSourceRow(_ type: MusicSourceType) -> some View {
        Button {
            selectSourceType(type)
        } label: {
            iosSourceTypeRow(type)
        }
        .buttonStyle(.plain)
        .disabled(type.isAwaitingPublicAPI)
        .accessibilityIdentifier("sourceType.\(type.rawValue)")
    }

    private var iosLocalImportSection: some View {
        Section {
            NavigationLink {
                WiFiTransferView(initialMode: "receive")
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.title3).foregroundStyle(.textOnAccent)
                        .frame(width: 36, height: 36)
                        .background(Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(WiFiTransferText.string("wifiReceiveTitle"))
                        Text(WiFiTransferText.string("wifiReceiveSubtitle"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(localImportProgress != nil)
            .accessibilityIdentifier("localImport.wifi")

            Button {
                presentedLocalImportMode = .items
            } label: {
                iosImportRow(icon: "folder.badge.plus",
                             title: "local_add_title",
                             subtitle: "local_add_subtitle")
            }
            .buttonStyle(.plain)
            .disabled(localImportProgress != nil)
            .accessibilityIdentifier("localImport.add")
            .contextMenu {
                Button("local_add_files_only") { presentedLocalImportMode = .referenceFiles }
            }
            .accessibilityAction(named: Text("local_add_files_only")) {
                presentedLocalImportMode = .referenceFiles
            }
        } header: {
            Text(SourceCategory.local.displayNameFallback)
        }
    }

    private func iosImportRow(icon: String, title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.textOnAccent)
                .frame(width: 36, height: 36)
                .background(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private func iosLocalImportProgressSection(_ progress: LocalImportService.CopyProgress) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("local_import_progress_title")
                        .font(.body.weight(.medium))
                    Spacer()
                    Button("cancel") {
                        cancelLocalImport()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
                    .disabled(progress.phase == .cancelling || progress.phase == .cancelled)
                    .accessibilityIdentifier("localImport.cancel")
                }

                if let fraction = progress.fraction {
                    ProgressView(value: fraction)
                        .tint(.accentColor)
                }

                Text(LocalSourceImportSupport.progressMessage(progress))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("localImport.progress")

                if !progress.currentFileName.isEmpty {
                    Text(progress.currentFileName)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func iosDiscoverySection(devices: [DiscoveredDevice]) -> some View {
        Section {
            if let restriction = discoveryRestriction, !isSearchingCatalog {
                SourceNetworkAccessNotice(restriction: restriction)
            } else if discoveryService.isDiscovering && devices.isEmpty && !isSearchingCatalog {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("discovering_devices").foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                .pmFadeTransition(motion: .contentAppear)
            }

            ForEach(devices) { device in
                Button {
                    guard !device.sourceType.isAwaitingPublicAPI else { return }
                    addTarget = .device(device)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: device.sourceType.iconName)
                            .font(.title3)
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.green)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name).font(.body)
                            Text(device.sourceType.isAwaitingPublicAPI
                                 ? "\(device.sourceType.displayName) · \(device.sourceType.subtitle)"
                                 : "\(device.sourceType.displayName) · \(device.host)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: device.sourceType.isAwaitingPublicAPI
                              ? "clock.badge.exclamationmark"
                              : "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(device.sourceType.isAwaitingPublicAPI ? Color.orange : Color.green)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(device.sourceType.isAwaitingPublicAPI)
                .pmFadeTransition(motion: .list)
            }

            if !discoveryService.isDiscovering && !devices.isEmpty && !isSearchingCatalog {
                Button {
                    discoveryService.startDiscovery()
                } label: {
                    HStack {
                        Image(systemName: "arrow.clockwise")
                        Text("rescan")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                .pmFadeTransition(motion: .list)
            }
        } header: {
            HStack {
                Text("discovered_devices")
                if discoveryService.isDiscovering {
                    ProgressView().controlSize(.mini).padding(.leading, 4)
                }
            }
        }
    }

    private func iosSourceTypeRow(_ type: MusicSourceType) -> some View {
        HStack(spacing: 12) {
            SourceTypeIcon(type: type, size: 36, glyph: .title3, cornerRadius: 8, gradient: false)

            VStack(alignment: .leading, spacing: 2) {
                Text(type.displayName).font(.body)
                Text(type.subtitle)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if type.isAwaitingPublicAPI {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(.caption).foregroundStyle(.orange)
            } else if type.supports2FA {
                Image(systemName: "lock.shield.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !type.isAwaitingPublicAPI {
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
    #endif
}
