#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 自由排版编辑态顶部:「添加区块」「调整顺序」两颗按钮,下面一排「从曲库添加」的分类胶囊。
///
/// 胶囊按曲库里真实有的语种、流派、年代生成(`HomeFreeformLibrarySuggestionPolicy`),曲库里没有粤语歌就不会出现「粤语」;
/// 点一下按这一类的默认样式加一块。分不出类时整排不出现。
struct HomeFreeformEditorTopControls: View {
    var horizontalInset: CGFloat
    var canAddBlock: Bool
    var onAddBlock: () -> Void
    var onAddSuggestion: (HomeFreeformLibrarySuggestion) -> Void

    @Environment(MusicLibrary.self) private var library
    @Environment(\.homeArrangeRequest) private var arrangeRequest
    @State private var suggestions: [HomeFreeformLibrarySuggestion] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button(action: onAddBlock) {
                    Label(HomeFreeformText.string("home_freeform_add_block"), systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(!canAddBlock)
                .accessibilityIdentifier("home.freeform.addBlock")

                if let arrangeRequest {
                    Button {
                        arrangeRequest(nil)
                    } label: {
                        Label(HomeFreeformText.string("home_arrange_title"), systemImage: "arrow.up.arrow.down")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityIdentifier("home.freeform.arrange")
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, horizontalInset)

            if !suggestions.isEmpty {
                Text(HomeFreeformText.string("home_freeform_library_suggestions"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, horizontalInset)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(suggestions) { suggestion in
                            suggestionChip(suggestion)
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                }
            }
        }
        .task(id: library.searchRevision) {
            // 扫描时曲库版本一会儿一变,停稳一下再读,不为每一批入库都重新统计一遍。
            if !suggestions.isEmpty {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
            }
            let loaded = await HomeFreeformLibrarySuggestionLoader.load(library: library)
            guard !Task.isCancelled else { return }
            suggestions = loaded
        }
    }

    private func suggestionChip(_ suggestion: HomeFreeformLibrarySuggestion) -> some View {
        let tint = Color(freeformHex: suggestion.tintHex) ?? .accentColor
        return Button {
            onAddSuggestion(suggestion)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(tint)
                Text(suggestion.title)
                    .lineLimit(1)
                Text(suggestion.songCount.formatted())
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.caption.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .disabled(!canAddBlock)
        .accessibilityIdentifier("home.freeform.suggestion.\(suggestion.id)")
    }
}

/// 添加区块面板「曲库推荐」页里的一格:曲库里的一类,或一条常用筛选。
struct HomeFreeformSourceTile: Identifiable {
    let id: String
    let title: String
    let icon: String
    let tintHex: String
    let isSelected: Bool
    let action: () -> Void
}

struct HomeFreeformSourceTileGrid: View {
    let tiles: [HomeFreeformSourceTile]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 124), spacing: 8)], spacing: 8) {
            ForEach(tiles) { tile in
                let tint = Color(freeformHex: tile.tintHex) ?? .accentColor
                Button(action: tile.action) {
                    HStack(spacing: 7) {
                        Image(systemName: tile.icon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(tile.isSelected ? .white : tint)
                        Text(tile.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(tile.isSelected ? .white : .primary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(
                        tile.isSelected ? tint : tint.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.freeform.editorSheet.\(tile.id)")
            }
        }
        .padding(.vertical, 4)
    }
}
#endif
