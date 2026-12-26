import SwiftUI
import PrimuseKit
#if os(macOS)
import AppKit
#endif

/// 选目录时 OpenList 要用户补的东西:账号开了两步验证时的验证码,或者某个文件夹设的密码。
/// 输入的值不经过连接器(它可能被多线路代理包着):验证码交给 `OpenListSessionStore` 等下一次登录取走,
/// 文件夹密码存进钥匙串,再列一次目录就用上了。
struct OpenListCredentialPrompt: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case oneTimeCode
        case folderPassword(path: String)
    }

    let id = UUID()
    let sourceID: String
    let kind: Kind

    /// 这次失败补一样东西就能过时给出要问的那件事;不是 OpenList 源或是别的错误时为 nil。
    static func request(for error: Error, source: MusicSource) -> OpenListCredentialPrompt? {
        guard source.type == .openList else { return nil }
        if let unreadable = error as? RemoteLocationUnreadableError, unreadable.reason == .passwordRequired {
            return OpenListCredentialPrompt(sourceID: source.id, kind: .folderPassword(path: unreadable.path))
        }
        if OpenListSessionStore.needsOneTimeCode(sourceID: source.id) {
            return OpenListCredentialPrompt(sourceID: source.id, kind: .oneTimeCode)
        }
        return nil
    }

    var title: String {
        switch kind {
        case .oneTimeCode: String(localized: "openlist_otp_prompt_title")
        case .folderPassword: String(localized: "openlist_folder_password_title")
        }
    }

    var message: String {
        switch kind {
        case .oneTimeCode:
            return String(localized: "openlist_otp_prompt_message")
        case .folderPassword(let path):
            let name = OpenListAPIProtocol.lastComponent(of: path)
            return String(format: String(localized: "openlist_folder_password_message %@"), name.isEmpty ? path : name)
        }
    }

    var placeholder: String {
        switch kind {
        case .oneTimeCode: String(localized: "openlist_otp_placeholder")
        case .folderPassword: String(localized: "password")
        }
    }

    /// 记下用户的输入。空输入或存不进钥匙串时返回 false,调用方不必再列一次。
    func submit(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        switch kind {
        case .oneTimeCode:
            OpenListSessionStore.setOneTimeCode(trimmed, sourceID: sourceID)
            return true
        case .folderPassword(let path):
            // 密码按原样存(两端空格也可能是密码的一部分),只拿去掉空白的判断是不是空的。
            return OpenListSessionStore.saveFolderPassword(value, for: path, sourceID: sourceID)
        }
    }

    #if os(macOS)
    /// Mac 选目录页的列目录闭包外面包一层:失败若是要验证码或文件夹密码,弹窗问一次再列;
    /// 用户取消或连问三次还不行就把原来的错误抛出去,由选目录页照常显示。
    @MainActor
    static func retryingWithPrompts<T>(
        source: MusicSource,
        hostWindow: NSWindow? = nil,
        _ operation: () async throws -> T
    ) async throws -> T {
        var asked = 0
        while true {
            do {
                return try await operation()
            } catch {
                guard asked < 3, let prompt = Self.request(for: error, source: source),
                      let value = await prompt.askWithAlert(for: hostWindow), prompt.submit(value) else { throw error }
                asked += 1
            }
        }
    }

    @MainActor
    func askWithAlert(for explicitHostWindow: NSWindow? = nil) async -> String? {
        guard let host = explicitHostWindow
            ?? NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: \.isVisible) else { return nil }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field: NSTextField = kind == .oneTimeCode
            ? NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            : NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = placeholder
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "ok"))
        alert.addButton(withTitle: String(localized: "cancel"))
        alert.layout()
        let sheetWindow = alert.window
        sheetWindow.initialFirstResponder = field
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                alert.beginSheetModal(for: host) { response in
                    MainActor.assumeIsolated {
                        continuation.resume(returning: response == .alertFirstButtonReturn ? field.stringValue : nil)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                host.endSheet(sheetWindow, returnCode: .alertSecondButtonReturn)
            }
        }
    }
    #endif
}

extension View {
    /// iPhone / iPad 选目录页:有待问的事时弹带输入框的提示,确定后调 `onSubmit` 再列一次。
    func openListCredentialPrompt(_ prompt: Binding<OpenListCredentialPrompt?>, onSubmit: @escaping () -> Void) -> some View {
        modifier(OpenListCredentialPromptModifier(prompt: prompt, onSubmit: onSubmit))
    }
}

private struct OpenListCredentialPromptModifier: ViewModifier {
    @Binding var prompt: OpenListCredentialPrompt?
    let onSubmit: () -> Void
    @State private var value = ""

    func body(content: Content) -> some View {
        content.alert(
            prompt?.title ?? "",
            isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }),
            presenting: prompt
        ) { request in
            if request.kind == .oneTimeCode {
                TextField(request.placeholder, text: $value)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    #endif
            } else {
                SecureField(request.placeholder, text: $value)
            }
            Button("ok") {
                let entered = value
                value = ""
                prompt = nil
                if request.submit(entered) { onSubmit() }
            }
            Button("cancel", role: .cancel) {
                value = ""
                prompt = nil
            }
        } message: { request in
            Text(request.message)
        }
    }
}
