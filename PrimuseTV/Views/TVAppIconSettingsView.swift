#if os(tvOS)
import SwiftUI

struct TVAppIconSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedID: String?
    @State private var showsError = false
    private let service = AppIconService.shared
    var hiddenOnly = false

    private var options: [AppIconService.IconOption] {
        let regular = service.tvOptions(for: colorScheme)
        return hiddenOnly ? service.hiddenOptions + regular.prefix(1) : regular
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 36) {
            HStack {
                Text("app_icon")
                    .tvFont(size: 44, weight: .bold, relativeTo: .title)
                Spacer()
                Button("done") { dismiss() }
            }
            .focusSection()

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 40), count: hiddenOnly ? 2 : 4), spacing: 36) {
                ForEach(options, id: \.tvFocusID) { option in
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
            let current = service.availableOptions.first { $0.id == service.currentIconID }
            focusedID = options.first { $0.tvFocusID == current?.tvFocusID }?.tvFocusID ?? options.first?.tvFocusID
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
            .focused($focusedID, equals: option.tvFocusID)
            .disabled(!service.supportsAlternateIcons || service.isChangingIcon)
            .accessibilityIdentifier("appIcon.\(option.tvFocusID == "AppIcon" ? "default" : option.tvFocusID)")
            .accessibilityLabel(option.displayName)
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
