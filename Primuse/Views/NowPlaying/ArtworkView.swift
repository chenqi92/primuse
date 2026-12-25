import SwiftUI

struct ArtworkView: View {
    let data: Data?
    var cornerRadius: CGFloat = 16
    var maximumPixels: Int = 768

    @State private var decodedState = CoverArtDecodedState()

    var body: some View {
        let currentKey = CoverArtDecodeKey(data: data, maximumPixels: maximumPixels)
        let image = decodedState.image(for: currentKey)
        Group {
            if let image {
                Image(platformImage: image)
                    .renderingMode(.original)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                #if os(macOS)
                MacDefaultArtwork()
                #else
                OptionalAppIconArtwork {
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .fill(.ultraThinMaterial)
                        Image(systemName: "music.note")
                            .font(.system(size: 60))
                            .foregroundStyle(.secondary)
                    }
                }
                #endif
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .shadow(radius: 10, y: 5)
        .aspectRatio(1, contentMode: .fit)
        .task(id: currentKey) {
            guard let data, !data.isEmpty else {
                decodedState.update(key: currentKey, image: nil)
                return
            }
            let decoded = await CoverArtDecodedCache.decode(data: data, maximumPixels: currentKey.maximumPixels)
            guard !Task.isCancelled else { return }
            decodedState.update(key: currentKey, image: decoded)
        }
    }
}

#Preview {
    ArtworkView(data: nil)
        .padding(40)
}
