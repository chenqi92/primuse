#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

struct MacHomeDashboardScroll<Content: View>: View {
    let usesSectionList: Bool
    let onScrollingChange: ((Bool) -> Void)?
    @ViewBuilder let content: Content

    init(
        usesSectionList: Bool = PMScrollingControls.recyclesDashboardSections,
        onScrollingChange: ((Bool) -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.usesSectionList = usesSectionList
        self.onScrollingChange = onScrollingChange
        self.content = content()
    }

    var body: some View {
        Group {
            if usesSectionList {
                // macOS 15 用 NSTableView 按行承载各区块,每块各自独立 NSHostingView,滚动时只平移外层
                // NSClipView 而不改块内 SwiftUI 坐标变换,避免整页卡片在同一视图图里触发二次方队列拷贝。
                List {
                    Color.clear
                        .frame(height: PMSpace.l24)
                        .modifier(MacHomeListRowChrome())
                        .accessibilityHidden(true)

                    content
                        .padding(.horizontal, PMSpace.xxxl)
                        .padding(.bottom, PMSpace.xxl)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(MacHomeListRowChrome())

                    Color.clear
                        .frame(height: 104 - PMSpace.xxl)
                        .modifier(MacHomeListRowChrome())
                        .accessibilityHidden(true)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, PMSpace.l24)
                .background(
                    MacHomeSectionListTableConfigurator(onScrollingChange: onScrollingChange)
                        .allowsHitTesting(false)
                        .frame(width: 0, height: 0)
                )
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    // 间距随实际内容一起出现，避免含空分支的区块在滚动后多算一份栈间距。
                    LazyVStack(alignment: .leading, spacing: 0) {
                        content
                            .padding(.bottom, PMSpace.xxl)
                    }
                    .padding(.horizontal, PMSpace.xxxl)
                    .padding(.top, PMSpace.l24)
                    .padding(.bottom, 104 - PMSpace.xxl)
                }
                .onScrollPhaseChange { _, phase in
                    onScrollingChange?(phase != .idle)
                }
            }
        }
        .environment(\.tracksArtworkScrollVisibility, false)
    }
}

private struct MacHomeListRowChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

private struct MacHomeSectionListTableConfigurator: NSViewRepresentable {
    let onScrollingChange: ((Bool) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(onScrollingChange: onScrollingChange) }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        context.coordinator.onScrollingChange = onScrollingChange
        nsView.coordinator = context.coordinator
        context.coordinator.attach(from: nsView)
    }

    final class ProbeView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.attach(from: self)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.coordinator?.attach(from: self)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onScrollingChange: ((Bool) -> Void)?
        weak var scrollView: NSScrollView?

        init(onScrollingChange: ((Bool) -> Void)?) {
            self.onScrollingChange = onScrollingChange
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc private func liveScrollStarted(_ notification: Notification) {
            onScrollingChange?(true)
        }

        @objc private func liveScrollEnded(_ notification: Notification) {
            onScrollingChange?(false)
        }

        func attach(from probe: NSView) {
            guard let sv = scrollView ?? Self.findSiblingScrollView(from: probe) else { return }
            let isFirstAttach = (scrollView == nil)
            scrollView = sv
            sv.drawsBackground = false
            sv.hasVerticalScroller = false
            sv.hasHorizontalScroller = false
            sv.verticalScroller?.isHidden = true
            sv.horizontalScroller?.isHidden = true
            sv.scrollerStyle = .overlay
            sv.autohidesScrollers = true
            sv.automaticallyAdjustsContentInsets = false
            sv.contentInsets = NSEdgeInsetsZero

            if let tableView = sv.documentView as? NSTableView {
                if tableView.style != .fullWidth { tableView.style = .fullWidth }
                if tableView.intercellSpacing != .zero { tableView.intercellSpacing = .zero }
                if tableView.selectionHighlightStyle != .none { tableView.selectionHighlightStyle = .none }
                if tableView.focusRingType != .none { tableView.focusRingType = .none }
                tableView.backgroundColor = .clear
                tableView.headerView = nil
                tableView.sizeLastColumnToFit()
            }

            if isFirstAttach {
                let center = NotificationCenter.default
                center.addObserver(self, selector: #selector(liveScrollStarted(_:)), name: NSScrollView.willStartLiveScrollNotification, object: sv)
                center.addObserver(self, selector: #selector(liveScrollEnded(_:)), name: NSScrollView.didEndLiveScrollNotification, object: sv)
            }
        }

        private static func findSiblingScrollView(from probe: NSView) -> NSScrollView? {
            var ancestor: NSView? = probe.superview
            var hops = 0
            while let a = ancestor, hops < 6 {
                if let found = firstScrollView(in: a, excluding: probe) { return found }
                ancestor = a.superview
                hops += 1
            }
            return probe.enclosingScrollView
        }

        private static func firstScrollView(in root: NSView, excluding probe: NSView) -> NSScrollView? {
            if let sv = root as? NSScrollView, !probe.isDescendant(of: sv) { return sv }
            for sub in root.subviews where sub !== probe {
                if let found = firstScrollView(in: sub, excluding: probe) { return found }
            }
            return nil
        }
    }
}
#endif
