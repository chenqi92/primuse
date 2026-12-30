import PrimuseKit
import SwiftUI

/// MV 页的两颗筛选菜单:「曲风」「地区」。每一项后面写着有几支;一支都归不进去的那颗不出现。
struct MusicVideoFilterBar: View {
    @Binding var filter: MusicVideoFilter
    /// 归类还没算好时为 nil:两颗先占着位置、不能点,算好了下面的卡片不会往下跳一截。
    let options: MusicVideoFilterOptions?

    var body: some View {
        #if os(macOS)
        HStack(spacing: 8) {
            menus
            Spacer(minLength: 0)
        }
        .macControlTier(.toolbar)
        #else
        // 大字号、长译名放不下时横着滑。
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) { menus }
        }
        .scrollClipDisabled()
        #endif
    }

    @ViewBuilder
    private var menus: some View {
        if options?.offersStyles ?? true {
            MusicVideoFilterMenu(options: options?.styles ?? [], selection: $filter.style,
                                 identifier: "library.musicVideos.style")
        }
        if options?.offersRegions ?? true {
            MusicVideoFilterMenu(options: options?.regions ?? [], selection: $filter.region,
                                 identifier: "library.musicVideos.region")
        }
    }
}

private struct MusicVideoFilterMenu<Value: MusicVideoFilterValue>: View {
    let options: [MusicVideoFilterOptions.Option<Value>]
    @Binding var selection: MusicVideoFilter.Choice<Value>
    let identifier: String

    private static func text(_ key: String) -> String { String(localized: String.LocalizationValue(key)) }

    private var isActive: Bool { selection != .any }
    /// 不筛时写菜单的名字,选了之后写选的那一档。
    private var title: String { Self.text(isActive ? selection.titleKey : Value.menuTitleKey) }

    var body: some View {
        HStack(spacing: 2) {
            menu.accessibilityIdentifier(identifier)
            if isActive {
                let active = selection
                let label = [Self.text("radio_filter_clear"), Self.text(Value.menuTitleKey)].joined(separator: " ")
                Button {
                    guard selection == active, active != .any else { return }
                    selection = .any
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(options.isEmpty)
                .accessibilityLabel(Text(verbatim: label))
                .accessibilityIdentifier(identifier + ".clear")
                #if os(macOS)
                .help(Text(verbatim: label))
                #endif
            }
        }
    }

    private var menu: some View {
        Menu {
            Picker(Self.text(Value.menuTitleKey), selection: $selection) {
                ForEach(options, id: \.choice) { option in
                    Text(verbatim: "\(Self.text(option.choice.titleKey)) (\(option.count.formatted()))").tag(option.choice)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            #if os(macOS)
            MacControlMenuLabel(verbatim: title, style: isActive ? .selected : .glass)
            #else
            HStack(spacing: 5) {
                Text(verbatim: title)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .opacity(0.7)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isActive ? Color.accentColor : Color.primary)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(isActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07), in: Capsule())
            .contentShape(Capsule())
            #endif
        }
        .disabled(options.isEmpty)
        #if os(macOS)
        .macControlMenuStyle()
        .help(Text(verbatim: Self.text(Value.menuTitleKey)))
        #endif
        .accessibilityLabel(Text(verbatim: Self.text(Value.menuTitleKey)))
        .accessibilityValue(Text(verbatim: Self.text(selection.titleKey)))
    }
}

/// 筛选之后一支都不剩(归类变了、源停用了):说清楚是筛没的,给一颗清除。
struct MusicVideoFilterEmptyView: View {
    let clear: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("library_music_videos_title", systemImage: "line.3.horizontal.decrease.circle")
        } description: {
            Text("music_videos_filter_empty")
        } actions: {
            Button("radio_filter_clear", action: clear)
                .accessibilityIdentifier("library.musicVideos.clearFilter")
        }
    }
}
