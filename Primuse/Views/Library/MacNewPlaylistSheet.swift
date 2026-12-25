#if os(macOS)
import SwiftUI

enum MacNewPlaylistSheetPolicy {
    static func trimmedName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func canCreate(name: String) -> Bool {
        !trimmedName(name).isEmpty
    }
}

struct MacNewPlaylistSheet: View {
    @Binding var name: String
    @Binding var description: String
    var onCancel: () -> Void
    var onCreate: (String) -> Void

    @FocusState private var focusedField: Field?

    private enum Field {
        case name
        case description
    }

    private var canCreate: Bool {
        MacNewPlaylistSheetPolicy.canCreate(name: name)
    }

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("new_playlist"),
                systemImage: "music.note.list"
            ) {
                MacSheetCloseButton(handlesEscape: false, action: onCancel)
                    .accessibilityIdentifier("macNewPlaylist.close")
            }

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    MacSheetFieldLabel("smart_playlist_name")
                    TextField("", text: $name, prompt: Text("playlist_name_example"))
                        .focused($focusedField, equals: .name)
                        .macSheetField(isFocused: focusedField == .name)
                        .onSubmit(submitIfValid)
                        .accessibilityIdentifier("macNewPlaylist.name")
                }

                VStack(alignment: .leading, spacing: 5) {
                    MacSheetFieldLabel("playlist_description_optional")
                    TextEditor(text: $description)
                        .focused($focusedField, equals: .description)
                        .font(.system(size: 12.5))
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .frame(height: 82)
                        .background(
                            PMColor.bgElev,
                            in: .rect(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous)
                                .strokeBorder(
                                    focusedField == .description ? PMColor.brand.opacity(0.75) : PMColor.dividerStrong,
                                    lineWidth: focusedField == .description ? 1 : 0.5
                                )
                        }
                        .accessibilityIdentifier("macNewPlaylist.description")
                }
            }
            .padding(MacSheetMetrics.horizontalPadding)

            Spacer(minLength: 0)

            MacSheetFooter {
                Button("cancel", action: onCancel)
                    .buttonStyle(.macSheet)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("macNewPlaylist.cancel")

                Button("create", action: submitIfValid)
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreate)
                    .accessibilityIdentifier("macNewPlaylist.create")
            }
        }
        .frame(width: 420, height: 310)
        .background(PMColor.bg)
        .tint(PMColor.brand)
        .background {
            Button(action: submitIfValid) { EmptyView() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!canCreate)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .onAppear { focusedField = .name }
    }

    private func submitIfValid() {
        let trimmed = MacNewPlaylistSheetPolicy.trimmedName(name)
        guard !trimmed.isEmpty else { return }
        onCreate(trimmed)
    }
}
#endif
