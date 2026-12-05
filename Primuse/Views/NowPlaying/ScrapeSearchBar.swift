import SwiftUI

/// 刮削结果页顶部：胶囊输入框（放大镜、清除键、聚焦描边）加一颗实心的搜索键，搜索中换成转圈。
struct ScrapeSearchBar: View {
    @Binding var query: String
    let isSearching: Bool
    let isBusy: Bool
    /// 一项都没选或没有刮削源：键看得出不可用，但点了会说明原因。
    let isAvailable: Bool
    let onBlocked: () -> Void
    let onSearch: () -> Void

    @FocusState private var focused: Bool

    private var isDisabled: Bool {
        isBusy || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 10) {
            field
            searchButton
        }
        .animation(.easeOut(duration: 0.18), value: isSearching)
        .animation(.easeOut(duration: 0.18), value: query.isEmpty)
        .animation(.easeOut(duration: 0.18), value: focused)
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.medium))
                .foregroundStyle(focused ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            TextField("search_query", text: $query)
                .textFieldStyle(.plain)
                .focused($focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit(submit)
                .accessibilityIdentifier("scrape.review.query")
            if !query.isEmpty {
                Button {
                    query = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("clear"))
                .transition(.opacity)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, query.isEmpty ? 14 : 6)
        .frame(height: 46)
        .background(Capsule().fill(.fill.tertiary))
        .overlay {
            Capsule().strokeBorder(focused ? AnyShapeStyle(.tint.opacity(0.6)) : AnyShapeStyle(.clear), lineWidth: 1.5)
        }
        .contentShape(Capsule())
        .onTapGesture { focused = true }
    }

    private var searchButton: some View {
        Button(action: submit) {
            ZStack {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .opacity(isSearching ? 1 : 0)
                Text("search_title")
                    .font(.body.weight(.semibold))
                    .opacity(isSearching ? 0 : 1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .frame(height: 46)
            .background(Capsule().fill(.tint))
            .opacity((isDisabled || !isAvailable) && !isSearching ? 0.4 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityIdentifier("scrape.review.search")
    }

    private func submit() {
        guard !isDisabled else { return }
        focused = false
        if isAvailable { onSearch() } else { onBlocked() }
    }
}
