#if os(tvOS)
import SwiftUI
import PrimuseKit

// Building all section tuples in the parent exhausts the device's main stack.
// Store a deferred, type-erased builder so both value storage and metadata
// lookup stop at this boundary; content is built only in this view's body.
struct TVSettingsSection: View {
    let title: String
    private let content: () -> AnyView

    init<Content: View>(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = { AnyView(content()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).tvFont(.sectionTitle).foregroundStyle(TVColor.textMuted)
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
            .padding(.horizontal, 22).padding(.vertical, 16)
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
            .padding(.horizontal, 22).padding(.vertical, 16)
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

struct TVSettingsInfoRow: View {
    let icon: String
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 18) {
            TVSettingsIcon(icon: icon, focused: false)
            Text(title).tvFont(.cardTitle, weight: .medium).foregroundStyle(TVColor.text)
            Spacer(minLength: 0)
            Text(value).tvFont(.eyebrow, weight: .regular).foregroundStyle(TVColor.textMuted)
                    .multilineTextAlignment(.trailing).lineLimit(2)
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .background(Color.clear)
    }
}

#endif
