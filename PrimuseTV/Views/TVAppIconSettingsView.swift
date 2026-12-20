#if os(tvOS)
import SwiftUI

struct TVAppIconSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedID: String?
    @State private var showsError = false
    @State private var appearance = AppIconService.shared.currentTVAppearance
    private let service = AppIconService.shared
    var hiddenOnly = false

    private var options: [AppIconService.IconOption] {
        hiddenOnly ? service.hiddenOptions + [service.options[0]] : service.tvOptions(for: appearance)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 36) {
            HStack {
                Text("app_icon")
                    .tvFont(size: 44, weight: .bold, relativeTo: .title)
                Spacer()
                if !hiddenOnly {
                    Picker("app_icon", selection: $appearance) {
                        ForEach(AppIconService.TVIconAppearance.allCases, id: \.self) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 500)
                    .accessibilityIdentifier("appIcon.appearance")
                    Spacer()
                }
                Button("done") { dismiss() }
            }
            .focusSection()

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 40), count: hiddenOnly ? 2 : 4), spacing: 36) {
                ForEach(options) { option in
                    iconButton(option)
                }
            }
        }
        .padding(64)
        .frame(maxWidth: hiddenOnly ? 1100 : 1500)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TVColor.bg.ignoresSafeArea())
        .foregroundStyle(TVColor.text)
        .onAppear {
            focusedID = options.first { $0.id == service.currentIconID }?.id ?? options.first?.id
        }
        .onExitCommand { dismiss() }
        .alert(Text("app_icon"), isPresented: $showsError) {
            Button("ok", role: .cancel) { }
        } message: {
            Text(service.lastError ?? "")
        }
    }

    private func iconButton(_ option: AppIconService.IconOption) -> some View {
        let selected = service.currentIconID == option.id
        return VStack(spacing: 14) {
            Button {
                Task {
                    if !(await service.setIcon(option)), service.lastError != nil {
                        showsError = true
                    }
                }
            } label: {
                Image(option.tvPreviewAsset)
                    .resizable()
                    .aspectRatio(5.0 / 3.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        if selected {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(TVColor.brand, lineWidth: 3)
                        }
                    }
            }
            .buttonStyle(.card)
            .focused($focusedID, equals: option.id)
            .disabled(!service.supportsAlternateIcons || service.isChangingIcon)
            .accessibilityIdentifier("appIcon.\(option.id.isEmpty ? "default" : option.id)")
            .accessibilityLabel(option.displayName)
            .accessibilityValue(option.tvAppearance?.title ?? "")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)

            HStack {
                Text(option.displayName)
                    .tvFont(.body, weight: selected ? .bold : .medium)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer()
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(TVColor.brand)
                    .opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 4)
            .accessibilityHidden(true)
        }
    }
}
#endif
