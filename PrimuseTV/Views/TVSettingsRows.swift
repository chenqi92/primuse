#if os(tvOS)
import SwiftUI
import PrimuseKit

// Building all section tuples in the parent exhausts the device's main stack.
// Store a deferred, type-erased builder so both value storage and metadata
// lookup stop at this boundary; content is built only in this view's body.
/// 一组设置行画在一块面板里。分类以后左栏已经写着这一类叫什么，组一般不再带标题；
/// 只有「罗马音」「存储管理」这种需要说明的组带。
struct TVSettingsSection: View {
    let title: String?
    private let content: () -> AnyView

    init<Content: View>(_ title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = { AnyView(content()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let title {
                Text(title).tvFont(.sectionTitle).foregroundStyle(TVColor.textMuted)
            }
            VStack(spacing: 0) { content() }.tvPanel(radius: 20)
        }
        .padding(.bottom, 34)
        .focusSection()
    }
}

struct TVSettingsIcon: View {
    let icon: String
    let focused: Bool

    var body: some View {
        Image(systemName: icon).font(.system(size: 20, weight: .semibold))
            .foregroundStyle(focused ? TVColor.onBrand : TVColor.text)
            .frame(width: 40, height: 40)
            .background(focused ? AnyShapeStyle(TVColor.brand) : AnyShapeStyle(TVColor.surface),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct TVSettingsNavigationRow: View {
    let icon: String
    let title: String
    let value: String
    let trailing: String
    let note: TVSettingsContextNote?
    let kind: TVSettingsContextKind
    let action: () -> Void
    @Environment(TVSettingsFocusContext.self) private var focusContext: TVSettingsFocusContext?

    private var contextEntry: TVSettingsContextEntry {
        TVSettingsContextEntry(icon: icon, title: title, value: value.isEmpty ? nil : value, note: note, kind: kind)
    }

    var body: some View {
        TVFocusButton(radius: 14, scale: 1.0, lift: 0, action: action, onFocusChanged: { focused in
            if focused { focusContext?.focus(contextEntry) }
        }) { focused in
            HStack(spacing: 18) {
                TVSettingsIcon(icon: icon, focused: focused)
                Text(title).tvFont(.cardTitle, weight: focused ? .bold : .medium).foregroundStyle(TVColor.text)
                    .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                Spacer(minLength: 0)
                Text(value).tvFont(.eyebrow, weight: .regular).foregroundStyle(TVColor.textMuted)
                    .multilineTextAlignment(.trailing).lineLimit(2)
                if !trailing.isEmpty {
                    Image(systemName: trailing).font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(focused ? TVColor.text : TVColor.textGhost)
                }
            }
            .padding(.leading, 22).padding(.trailing, 28).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(focused ? TVColor.surfaceStrong : .clear)
        }
        // 焦点还停在这一行时值变了(同步完成、换了一档),右栏跟着改。
        .onChange(of: contextEntry) { _, entry in focusContext?.refresh(entry) }
    }
}

struct TVSettingsToggleRow: View {
    let icon: String
    let title: String
    let detail: String?
    let note: TVSettingsContextNote?
    let kind: TVSettingsContextKind
    @Binding var isOn: Bool
    @Environment(TVSettingsFocusContext.self) private var focusContext: TVSettingsFocusContext?

    private var contextEntry: TVSettingsContextEntry {
        TVSettingsContextEntry(icon: icon, title: title, isOn: isOn, note: note, kind: kind)
    }

    var body: some View {
        TVFocusButton(radius: 14, scale: 1.0, lift: 0, action: { isOn.toggle() }, onFocusChanged: { focused in
            if focused { focusContext?.focus(contextEntry) }
        }) { focused in
            HStack(spacing: 18) {
                TVSettingsIcon(icon: icon, focused: focused)
                Text(title).tvFont(.cardTitle, weight: focused ? .bold : .medium).foregroundStyle(TVColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule().fill(isOn ? AnyShapeStyle(TVColor.brand)
                                           : AnyShapeStyle(TVColor.surfaceStrong))
                        .frame(width: 62, height: 34)
                    Circle().fill(.white).frame(width: 28, height: 28).padding(3)
                }
                .animation(.easeOut(duration: 0.18), value: isOn)
            }
            .padding(.leading, 22).padding(.trailing, 28).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(focused ? TVColor.surfaceStrong : .clear)
            .accessibilityValue(Text(isOn
                ? PMString("ext.tv.sources.status.enabled")
                : PMString("ext.tv.sources.status.disabled")))
        }
        .accessibilityHint(Text(detail ?? ""))
        .onChange(of: contextEntry) { _, entry in focusContext?.refresh(entry) }
    }
}

struct TVWordLyricsHelpButton: View {
    let contextEntry: TVSettingsContextEntry
    @State private var isPresented = false
    @Environment(TVSettingsFocusContext.self) private var focusContext: TVSettingsFocusContext?

    init(contextEntry: TVSettingsContextEntry) {
        self.contextEntry = contextEntry
    }

    var body: some View {
        TVFocusButton(radius: 14, scale: 1.0, lift: 0, action: {
            isPresented = true
        }, onFocusChanged: { focused in
            if focused { focusContext?.focus(contextEntry) }
        }) { focused in
            Image(systemName: "questionmark.circle")
                .font(.system(size: 24))
                .foregroundStyle(focused ? TVColor.text : TVColor.textMuted)
                .frame(width: 64, height: 64)
                .background(focused ? TVColor.surfaceStrong : .clear)
        }
        .accessibilityLabel(Text("settings_info_button"))
        .alert("explore_word_lyrics", isPresented: $isPresented) {
            Button("done", role: .cancel) {}
        } message: {
            Text("explore_word_lyrics_footer")
        }
        .onChange(of: contextEntry) { _, entry in focusContext?.refresh(entry) }
    }
}

/// 只读信息行。能停焦点、按下没有动作（同 tvOS 系统设置「关于」里的行），焦点停在上面时右栏讲它：
/// 不然一类里全是信息行时（比如搜索里 Apple Music、Siri 都授权过）右栏整栏按不进去。
struct TVSettingsInfoRow: View {
    let icon: String
    let title: String
    let value: String
    let note: TVSettingsContextNote?
    @Environment(TVSettingsFocusContext.self) private var focusContext: TVSettingsFocusContext?

    private var contextEntry: TVSettingsContextEntry {
        TVSettingsContextEntry(icon: icon, title: title, value: value.isEmpty ? nil : value, note: note)
    }

    var body: some View {
        TVFocusButton(radius: 14, scale: 1.0, lift: 0, action: {}, onFocusChanged: { focused in
            if focused { focusContext?.focus(contextEntry) }
        }) { focused in
            HStack(spacing: 18) {
                TVSettingsIcon(icon: icon, focused: focused)
                Text(title).tvFont(.cardTitle, weight: focused ? .bold : .medium).foregroundStyle(TVColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                Text(value).tvFont(.eyebrow, weight: .regular).foregroundStyle(TVColor.textMuted)
                        .multilineTextAlignment(.trailing).lineLimit(2)
            }
            .padding(.leading, 22).padding(.trailing, 28).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(focused ? TVColor.surfaceStrong : .clear)
        }
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isStaticText)
        .onChange(of: contextEntry) { _, entry in focusContext?.refresh(entry) }
    }
}

// MARK: - 各类共用的行构造

/// 各类设置共用的行构造，调用写法与拆分前的设置页一样（`navRow`、`toggleRow`、`infoRow`、
/// `settingDivider`、`Self.next(after:in:)`）。
@MainActor
protocol TVSettingsRowBuilding {}

extension TVSettingsRowBuilding {
    /// `note` 是右栏的说明(只存键,显示时才查表),`kind` 决定右栏有没有专门的展示。
    func navRow(_ icon: String, _ title: String, _ value: String,
                trailing: String = "chevron.right",
                note: TVSettingsContextNote? = nil,
                kind: TVSettingsContextKind = .general,
                action: @escaping () -> Void) -> TVSettingsNavigationRow {
        TVSettingsNavigationRow(
            icon: icon, title: title, value: value, trailing: trailing,
            note: note, kind: kind, action: action
        )
    }

    /// 没给 `note` 时右栏用行上的 `detail` 当说明。
    func toggleRow(_ icon: String, _ title: String, detail: String? = nil,
                   note: TVSettingsContextNote? = nil,
                   kind: TVSettingsContextKind = .general,
                   isOn: Binding<Bool>) -> TVSettingsToggleRow {
        var contextNote = note
        if contextNote == nil, let detail { contextNote = .text(detail) }
        return TVSettingsToggleRow(icon: icon, title: title, detail: detail, note: contextNote, kind: kind, isOn: isOn)
    }

    /// 只读信息行（能停焦点、按下没动作）。
    func infoRow(_ icon: String, _ title: String, _ value: String,
                 note: TVSettingsContextNote? = nil) -> TVSettingsInfoRow {
        TVSettingsInfoRow(icon: icon, title: title, value: value, note: note)
    }

    var settingDivider: some View {
        Rectangle()
            .fill(TVColor.divider)
            .frame(height: 1)
            .padding(.leading, 80)
    }

    static func next<Value: Equatable>(after value: Value, in values: [Value]) -> Value {
        guard let index = values.firstIndex(of: value), !values.isEmpty else { return values.first ?? value }
        return values[(index + 1) % values.count]
    }
}

// MARK: - 一行几颗互斥按钮

/// `TVSettingsSegmentedRow` 里的一颗按钮。
struct TVSettingsSegmentOption: Identifiable {
    let id: String
    let title: String
    let isSelected: Bool
    /// 看得出不可用（字色调淡），但照样能聚焦、能按：按了由 `action` 说明原因。
    var isDimmed = false
    let action: () -> Void
}

/// 一行里并排几颗互斥按钮（外观、氛围强度、导航样式），当前那颗用品牌色底，每颗得焦点都把整行报给右栏。
/// 标题和按钮在一行放不下时（中间一栏变窄后，德语、俄语这类长文案）按钮排到标题下面：
/// 量自然宽度后用 `AnyLayout` 换排法，按钮还是同一组，不用 `ViewThatFits`（它在后台线程量候选分支会触发 MainActor 断言）。
struct TVSettingsSegmentedRow: View {
    let icon: String
    let title: String
    let options: [TVSettingsSegmentOption]
    let contextEntry: TVSettingsContextEntry
    @Environment(TVSettingsFocusContext.self) private var focusContext: TVSettingsFocusContext?
    @State private var headerWidth: CGFloat = 0
    @State private var buttonsWidth: CGFloat = 0
    @State private var rowWidth: CGFloat = 0

    private static let spacing: CGFloat = 18
    private static let minimumGap: CGFloat = 12

    /// 还没量到宽度时先按一行排（和拆分前一样）。
    private var fitsOnOneLine: Bool {
        rowWidth == 0 || headerWidth + buttonsWidth + Self.spacing * 2 + Self.minimumGap <= rowWidth
    }

    var body: some View {
        let oneLine = fitsOnOneLine
        let layout = oneLine
            ? AnyLayout(HStackLayout(alignment: .center, spacing: Self.spacing))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
        layout {
            HStack(spacing: Self.spacing) {
                TVSettingsIcon(icon: icon, focused: false)
                Text(title)
                    .tvFont(.cardTitle, weight: .medium)
                    .foregroundStyle(TVColor.text)
            }
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerWidth = $0 }
            if oneLine {
                Spacer(minLength: Self.minimumGap)
            }
            buttons
                .fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { buttonsWidth = $0 }
        }
        .padding(.leading, 22)
        .padding(.trailing, 28)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width - 50 } action: { rowWidth = $0 }
        .onChange(of: contextEntry) { _, entry in focusContext?.refresh(entry) }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            ForEach(options) { option in
                TVFocusButton(radius: 10, scale: 1.04, lift: 0, action: option.action, onFocusChanged: { focused in
                    if focused { focusContext?.focus(contextEntry) }
                }) { focused in
                    Text(option.title)
                        .tvFont(.caption, weight: option.isSelected ? .bold : .semibold)
                        .foregroundStyle(option.isSelected
                            ? TVColor.onBrand
                            : (option.isDimmed ? TVColor.textGhost : TVColor.textMuted))
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        .frame(minWidth: 116)
                        .padding(.vertical, 11)
                        .background(option.isSelected ? TVColor.brand : TVColor.cardElev,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(TVColor.brand.opacity(focused || option.isSelected ? 0.9 : 0), lineWidth: 2)
                        }
                }
                .accessibilityAddTraits(option.isSelected ? .isSelected : [])
            }
        }
    }
}

#endif
