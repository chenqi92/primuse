#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

/// 歌单里的一行接住在这张歌单里拖来的歌(`SongDragPayload`):放在这一行上半截就放到它前面,下半截放到它后面;
/// 拖着经过时在要放下的那一边画一道线。放下后交给页面算新先后、写回。
struct MacPlaylistRowReorderDrop: ViewModifier {
    let isEnabled: Bool
    let onDrop: @MainActor ([String], _ after: Bool) -> Bool
    @State private var edge: VerticalEdge?
    @State private var rowHeight: CGFloat = 0

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeight = $0 }
                .overlay(alignment: edge == .bottom ? .bottom : .top) {
                    if edge != nil {
                        Capsule()
                            .fill(PMColor.brand)
                            .frame(height: 2)
                            .padding(.horizontal, 6)
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(of: [.utf8PlainText], delegate: RowDropDelegate(edge: $edge, rowHeight: rowHeight, onDrop: onDrop))
        } else {
            content
        }
    }
}

private struct RowDropDelegate: DropDelegate {
    @Binding var edge: VerticalEdge?
    let rowHeight: CGFloat
    let onDrop: @MainActor ([String], _ after: Bool) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.utf8PlainText])
    }

    func dropEntered(info: DropInfo) {
        edge = side(of: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        edge = side(of: info)
        // 拖动源(原生表格、SwiftUI 行)都只给「拷贝」;先后由页面自己改,这里不能提「移动」,否则会被拒。
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        edge = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        let after = side(of: info) == .bottom
        edge = nil
        guard let provider = info.itemProviders(for: [.utf8PlainText]).first else { return false }
        let onDrop = onDrop
        _ = provider.loadTransferable(type: String.self) { result in
            guard case .success(let text) = result, let ids = SongDragPayload.decode(text) else { return }
            Task { @MainActor in _ = onDrop(ids, after) }
        }
        return true
    }

    private func side(of info: DropInfo) -> VerticalEdge {
        info.location.y > rowHeight / 2 ? .bottom : .top
    }
}
#endif
