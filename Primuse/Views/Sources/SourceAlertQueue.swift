import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension View {
    /// 音乐源页面的警告框在 `AppAlertCoordinator` 里排号。`requestID` 换了就撤旧排新。
    ///
    /// 页面上盖着别的弹出页时先不排,等它收完:排上了却弹不出来,后面的证书、明文连接提示会全被堵住,登录页就一直转圈。
    /// 盖没盖着直接问系统,不逐个记「哪一页开着」:卡片和详情页里的说明、选择框也会自己弹,漏记一个就又堵住了。
    ///
    /// - Parameter waitsUntilUncovered: 只在页面露在最上面时排,页面走了就让出来,回来再排。
    func sourceAlertQueue(_ requestID: String?, waitsUntilUncovered: Bool = true) -> some View {
        background { SourceAlertQueue(requestID: requestID, waitsUntilUncovered: waitsUntilUncovered) }
    }
}

/// 音乐源页面的一张警告框:至多一个要做的事,再加一个收起。
struct SourceAlertContent {
    struct Action {
        let title: Text
        var isDestructive = false
        let perform: @MainActor () -> Void
    }

    let title: Text
    let message: Text
    var action: Action?
    var close = Text("cancel")
}

extension View {
    /// 旧式的 `alert(item:)` 只有用户点了按钮才收得起来:提示被撤回、换成下一条时旧的那张还留在屏幕上,后面的也弹不出来。
    /// 这里按状态开合,`item` 变成 nil 就收。
    ///
    /// 只有点了按钮才算用户收起了它:正在翻页时系统会弹不出来、自己把开合状态改回去,那时提示要留着,回来再弹。
    func sourceAlert<Item>(item: Binding<Item?>, content: (Item) -> SourceAlertContent) -> some View {
        let shown = item.wrappedValue.map(content)
        return alert(
            shown?.title ?? Text(verbatim: ""),
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { _ in }),
            presenting: shown
        ) { shown in
            if let action = shown.action {
                Button(role: action.isDestructive ? .destructive : nil) {
                    item.wrappedValue = nil
                    action.perform()
                } label: {
                    action.title
                }
            }
            Button(role: .cancel) { item.wrappedValue = nil } label: { shown.close }
        } message: { shown in
            shown.message
        }
    }
}

/// 垫在页面背后、什么都不画:页面本身的修饰链不因此加深,也借它知道页面在哪扇窗里。
private struct SourceAlertQueue: View {
    let requestID: String?
    let waitsUntilUncovered: Bool

    @State private var ticket = SourceAlertTicket()

    var body: some View {
        SourceAlertPageProbe(ticket: ticket)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: requestID, initial: true) { _, currentID in
                // 撤号不看页面还在不在:提示常常是和页面一起走的。
                guard currentID == nil || ticket.isOnScreen || !waitsUntilUncovered else { return }
                ticket.request(currentID, waitsUntilUncovered: waitsUntilUncovered)
            }
            .onAppear {
                ticket.isOnScreen = true
                ticket.request(requestID, waitsUntilUncovered: waitsUntilUncovered)
            }
            .onDisappear {
                ticket.isOnScreen = false
                if waitsUntilUncovered { ticket.request(nil, waitsUntilUncovered: false) }
            }
    }
}

@MainActor
private final class SourceAlertTicket {
    #if os(iOS)
    weak var page: UIView?
    #elseif os(macOS)
    weak var page: NSView?
    #endif
    var isOnScreen = false
    /// 排上的号。提示可能已经被来源页清掉,撤的时候认这一份,撤漏了后面的警告框都弹不出来。
    private var queuedID: String?
    private var waiting: Task<Void, Never>?

    func request(_ id: String?, waitsUntilUncovered: Bool) {
        waiting?.cancel()
        waiting = nil
        guard queuedID != id else { return }
        if let queuedID { AppAlertCoordinator.shared.cancel(.sourceOperation(queuedID)) }
        queuedID = nil
        guard let id else { return }
        guard waitsUntilUncovered, isCovered else {
            enqueue(id)
            return
        }
        waiting = Task { @MainActor [weak self] in
            repeat {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            } while self?.isCovered == true
            guard !Task.isCancelled else { return }
            self?.enqueue(id)
        }
    }

    private func enqueue(_ id: String) {
        AppAlertCoordinator.shared.enqueue(.sourceOperation(id))
        queuedID = id
    }

    /// 正在收起的也算盖着,收完才弹得出下一个。
    private var isCovered: Bool {
        #if os(iOS)
        guard let page, let window = page.window else { return false }
        var top = window.rootViewController
        var next = top?.presentedViewController
        while let presented = next {
            // 展开的搜索栏也是「弹出的控制器」,它自己不挡警告框。
            if !(presented is UISearchController) { top = presented }
            next = presented.presentedViewController
        }
        guard let topView = top?.viewIfLoaded else { return false }
        return !page.isDescendant(of: topView)
        #elseif os(macOS)
        return page?.window?.attachedSheet != nil
        #endif
    }
}

#if os(iOS)
private struct SourceAlertPageProbe: UIViewRepresentable {
    let ticket: SourceAlertTicket

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        ticket.page = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { ticket.page = view }
}
#elseif os(macOS)
private struct SourceAlertPageProbe: NSViewRepresentable {
    let ticket: SourceAlertTicket

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        ticket.page = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { ticket.page = view }
}
#endif
