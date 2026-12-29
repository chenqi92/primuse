import SwiftUI
import PrimuseKit

/// 建/改文件夹和标签都只需要一个名字，所以四种情形共用一个输入弹框。
enum RadioNamePrompt: Identifiable, Hashable {
    /// 新建文件夹，顺带把这些电台放进去(为空就只是建一个空文件夹)。
    case createFolder(assigning: [String])
    case renameFolder(String)
    /// 新建标签并贴到这些电台上。
    case createTag(assigning: [String])
    case renameTag(String)

    var id: String {
        switch self {
        case .createFolder: return "createFolder"
        case .renameFolder(let name): return "renameFolder:\(name)"
        case .createTag: return "createTag"
        case .renameTag(let name): return "renameTag:\(name)"
        }
    }

    var title: String {
        switch self {
        case .createFolder: return String(localized: "radio_folder_new")
        case .renameFolder: return String(localized: "radio_folder_rename")
        case .createTag: return String(localized: "radio_tag_new")
        case .renameTag: return String(localized: "radio_tag_rename")
        }
    }

    var fieldTitle: String {
        switch self {
        case .createFolder, .renameFolder: return String(localized: "radio_folder_name")
        case .createTag, .renameTag: return String(localized: "radio_tag_name")
        }
    }

    /// 重命名时把原名填进去 —— 用户多半只想改一两个字。
    var initialText: String {
        switch self {
        case .createFolder, .createTag: return ""
        case .renameFolder(let name), .renameTag(let name): return name
        }
    }
}

/// 电台列表的两种版式。封面版把台标放大成方格，适合台标齐全、靠图认台；
/// 列表版一行一个台，名字、正在播的曲目和地址都看得全。
enum RadioStationLayoutMode: String, CaseIterable, Identifiable {
    case cover
    case list

    var id: String { rawValue }

    var titleKey: String.LocalizationValue {
        switch self {
        case .cover: return "radio_layout_cover"
        case .list: return "radio_layout_list"
        }
    }

    var icon: String {
        switch self {
        case .cover: return "square.grid.2x2"
        case .list: return "list.bullet"
        }
    }

    /// 存进 `@AppStorage` 的键。iPhone 和 Mac 各记各的 —— 同一个人在手机上
    /// 想要封面墙，在桌面上想要信息密度高的列表，这很正常。
    static let storageKey = "radio.layoutMode"
}

/// 标签配色。颜色由标签名算出来(见 `RadioStationOrganization.paletteIndex`)，
/// 不落库也不让用户选 —— 同一个标签在每台设备上都是同一个颜色。
/// 用的是系统语义色，明暗两套外观各自有合适的对比度。
enum RadioTagPalette {
    static let colors: [Color] = [
        .blue, .purple, .pink, .orange, .teal, .indigo, .green, .brown,
    ]

    static func color(for tagName: String) -> Color {
        colors[RadioStationOrganization.paletteIndex(forTag: tagName, paletteSize: colors.count)]
    }
}

struct RadioStationFilterBar: View {
    @Binding var folderScope: RadioStationFilter.FolderScope
    @Binding var activeTags: Set<String>
    @Environment(RadioStationsStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    RadioFilterChip(
                        title: String(localized: "radio_folder_all"), systemImage: "square.grid.2x2",
                        count: store.stations.count, isSelected: folderScope == .all && activeTags.isEmpty
                    ) {
                        folderScope = .all
                        activeTags = []
                    }
                    .accessibilityIdentifier("home.radio.filter.all")
                    if store.ungroupedStationCount > 0, !store.folders.isEmpty {
                        RadioFilterChip(
                            title: String(localized: "radio_folder_ungrouped"), systemImage: "tray",
                            count: store.ungroupedStationCount, isSelected: folderScope == .ungrouped
                        ) { folderScope = folderScope == .ungrouped ? .all : .ungrouped }
                    }
                    ForEach(store.folders) { folder in
                        RadioFilterChip(
                            title: folder.name, systemImage: "folder", count: folder.stationCount,
                            isSelected: folderScope == .folder(folder.name)
                        ) { folderScope = folderScope == .folder(folder.name) ? .all : .folder(folder.name) }
                        .accessibilityIdentifier("home.radio.filter.folder.\(folder.name)")
                    }
                }
                .padding(.horizontal, 16)
            }
            if !store.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(store.tags) { tag in
                            RadioFilterChip(
                                title: tag.name, systemImage: "tag", count: tag.stationCount,
                                isSelected: activeTags.contains(tag.name), tint: RadioTagPalette.color(for: tag.name)
                            ) {
                                if !activeTags.insert(tag.name).inserted { activeTags.remove(tag.name) }
                            }
                            .accessibilityIdentifier("home.radio.filter.tag.\(tag.name)")
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .pmPinnedRowStopsAtVerticalBar()
    }
}

/// 电台页的文件夹与标签筛选条：支持上下文菜单与不区分大小写的文件夹匹配，
/// 放在纵向滚动容器或列表页眉里随内容一起滚走。
struct RadioStationsOrganizeBar<FolderMenu: View, TagMenu: View>: View {
    let folders: [RadioStationFolderSummary]
    let tags: [RadioStationTagSummary]
    let totalStationCount: Int
    let ungroupedStationCount: Int
    @Binding var folderScope: RadioStationFilter.FolderScope
    @Binding var activeTags: Set<String>
    @ViewBuilder let folderActions: (String) -> FolderMenu
    @ViewBuilder let tagActions: (String) -> TagMenu

    var body: some View {
        if !folders.isEmpty || !tags.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if !folders.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 8) {
                            RadioOrganizeChip(
                                title: String(localized: "radio_folder_all"),
                                systemImage: "square.grid.2x2",
                                selectedSystemImage: "square.grid.2x2.fill",
                                count: totalStationCount,
                                isSelected: isScopeSelected(.all),
                                tint: RadioSpacePalette.accent
                            ) { folderScope = .all }

                            if ungroupedStationCount > 0 {
                                RadioOrganizeChip(
                                    title: String(localized: "radio_folder_ungrouped"),
                                    systemImage: "tray",
                                    selectedSystemImage: "tray.fill",
                                    count: ungroupedStationCount,
                                    isSelected: isScopeSelected(.ungrouped),
                                    tint: RadioSpacePalette.accent
                                ) { folderScope = .ungrouped }
                            }

                            RadioFilterRowDivider()

                            ForEach(folders) { folder in
                                RadioOrganizeChip(
                                    title: folder.name,
                                    systemImage: "folder",
                                    selectedSystemImage: "folder.fill",
                                    count: folder.stationCount,
                                    isSelected: isScopeSelected(.folder(folder.name)),
                                    tint: RadioSpacePalette.accent
                                ) {
                                    folderScope = isScopeSelected(.folder(folder.name))
                                        ? .all
                                        : .folder(folder.name)
                                }
                                .contextMenu { folderActions(folder.name) }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .pmPinnedRowStopsAtVerticalBar()
                }

                if !tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) {
                            ForEach(tags) { tag in
                                RadioOrganizeChip(
                                    title: tag.name,
                                    systemImage: "tag",
                                    selectedSystemImage: "checkmark",
                                    count: tag.stationCount,
                                    isSelected: activeTags.contains(tag.name),
                                    tint: RadioTagPalette.color(for: tag.name),
                                    prominence: .tag
                                ) {
                                    if activeTags.contains(tag.name) {
                                        activeTags.remove(tag.name)
                                    } else {
                                        activeTags.insert(tag.name)
                                    }
                                }
                                .contextMenu { tagActions(tag.name) }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .pmPinnedRowStopsAtVerticalBar()
                }
            }
        }
    }

    private func isScopeSelected(_ scope: RadioStationFilter.FolderScope) -> Bool {
        switch (folderScope, scope) {
        case (.all, .all), (.ungrouped, .ungrouped):
            return true
        case (.folder(let lhs), .folder(let rhs)):
            return RadioStationOrganization.isSameName(lhs, rhs)
        default:
            return false
        }
    }
}

private struct RadioFilterRowDivider: View {
    var body: some View {
        Capsule(style: .continuous)
            .fill(Color.primary.opacity(0.14))
            .frame(width: 1, height: 16)
            .padding(.horizontal, 1)
            .accessibilityHidden(true)
    }
}

private struct RadioOrganizeChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .pmAnimation(.control, value: configuration.isPressed)
    }
}

private struct RadioOrganizeChip: View {
    enum Prominence {
        case scope
        case tag
    }

    let title: String
    let systemImage: String
    let selectedSystemImage: String
    let count: Int
    let isSelected: Bool
    let tint: Color
    var prominence: Prominence = .scope
    let action: () -> Void

    private var fillColor: Color {
        if isSelected { return tint.opacity(0.19) }
        return prominence == .tag ? tint.opacity(0.08) : Color.primary.opacity(0.055)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: prominence == .scope ? 5 : 4.5) {
                Image(systemName: isSelected ? selectedSystemImage : systemImage)
                    .font(prominence == .scope ? .caption.weight(.semibold) : .caption2.weight(.bold))
                    .foregroundStyle(isSelected || prominence == .tag ? tint : Color.secondary)
                    .accessibilityHidden(true)

                Text(title)
                    .font(
                        prominence == .scope
                            ? .footnote.weight(isSelected ? .semibold : .medium)
                            : .caption.weight(isSelected ? .semibold : .medium)
                    )
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                countBadge(count)
            }
            .padding(.leading, prominence == .scope ? 11 : 10)
            .padding(.trailing, prominence == .scope ? 7 : 10)
            .padding(.vertical, prominence == .scope ? 6.5 : 5.5)
            .frame(minHeight: prominence == .scope ? 34 : 30)
            .background(fillColor, in: Capsule(style: .continuous))
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(isSelected ? tint : .clear, lineWidth: 1.2)
            }
            #if os(iOS)
            .contentShape(.contextMenuPreview, Capsule(style: .continuous))
            #endif
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(RadioOrganizeChipButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .pmAnimation(.hover, value: isSelected)
    }

    @ViewBuilder
    private func countBadge(_ count: Int) -> some View {
        if prominence == .scope {
            Text(verbatim: "\(count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(
                    isSelected ? tint.opacity(0.15) : Color.primary.opacity(0.06),
                    in: Capsule(style: .continuous)
                )
        } else {
            Text(verbatim: "\(count)")
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
        }
    }
}

struct RadioFolderSectionHeader: View {
    let group: RadioStationFolderGroup

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: group.isUngrouped ? "tray" : "folder.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(group.isUngrouped ? Color.secondary : RadioSpacePalette.accent)
                .accessibilityHidden(true)
            Text(group.name ?? String(localized: "radio_folder_ungrouped"))
                .font(.subheadline.weight(.semibold))
            Text(verbatim: "\(group.stations.count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background)
    }
}

/// 筛选条上的一颗胶囊。选中态用 tint 填充，未选中态是一层淡底。
struct RadioFilterChip: View {
    let title: String
    let systemImage: String
    var count: Int? = nil
    let isSelected: Bool
    var tint: Color = .accentColor
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                if let count {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .opacity(0.7)
                }
            }
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                isSelected ? tint : Color.secondary.opacity(0.12),
                in: Capsule(style: .continuous)
            )
            .overlay {
                Capsule(style: .continuous)
                    .stroke(isSelected ? .clear : Color.secondary.opacity(0.18), lineWidth: 0.7)
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .pmAnimation(.hover, value: isSelected)
    }
}

/// 电台行/卡片上那一行「文件夹 + 标签」。都没有就整行不占位。播客节目页也用这一行。
struct RadioStationOrganizeLabels: View {
    private let folderName: String?
    private let tagNames: [String]
    private let maximumTags: Int

    init(station: RadioStation, maximumTags: Int = 2) {
        self.init(folderName: station.assignedFolderName, tagNames: station.assignedTagNames, maximumTags: maximumTags)
    }

    init(folderName: String?, tagNames: [String], maximumTags: Int = 2) {
        self.folderName = folderName
        self.tagNames = tagNames
        self.maximumTags = maximumTags
    }

    var body: some View {
        if folderName != nil || !tagNames.isEmpty {
            HStack(spacing: 5) {
                if let folderName {
                    Label(folderName, systemImage: "folder.fill")
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                ForEach(tagNames.prefix(maximumTags), id: \.self) { tag in
                    Text(tag)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RadioTagPalette.color(for: tag).opacity(0.16),
                            in: Capsule(style: .continuous)
                        )
                        .foregroundStyle(RadioTagPalette.color(for: tag))
                }

                if tagNames.count > maximumTags {
                    Text(verbatim: "+\(tagNames.count - maximumTags)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}
