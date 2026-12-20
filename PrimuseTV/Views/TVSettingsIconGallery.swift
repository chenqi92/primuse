import SwiftUI

/// 彩蛋图标只在正用着它时才列出来。
struct TVSettingsIconGallery: View {
    @Environment(\.colorScheme) private var colorScheme
    private var service: AppIconService { .shared }

    var body: some View {
        let current = service.currentIconID
        let options = service.tvOptions(for: colorScheme) + service.hiddenOptions.filter { $0.id == current }
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4),
            alignment: .leading,
            spacing: 12
        ) {
            ForEach(options) { option in
                TVSettingsIconThumbnail(option: option, isCurrent: option.id == current)
            }
        }
    }
}

struct TVSettingsIconThumbnail: View {
    let option: AppIconService.IconOption
    let isCurrent: Bool

    var body: some View {
        Image(option.tvPreviewAsset)
            .resizable()
            .aspectRatio(5.0 / 3.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isCurrent ? TVColor.brand : TVColor.cardBorder, lineWidth: isCurrent ? 3 : 1)
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20, weight: .bold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(TVColor.onBrand, TVColor.brand)
                    .padding(4)
                    .opacity(isCurrent ? 1 : 0)
            }
            .opacity(isCurrent ? 1 : 0.72)
            .accessibilityLabel(Text(option.displayName))
    }
}
