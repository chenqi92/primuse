#if os(tvOS)
import PrimuseKit
import SwiftUI

// MARK: - 两步验证(6 格 OTP + 数字键盘)

struct TVOTPEntryView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let source: TVSource
    /// 验证通过后回调,给调用方接着做下一步(继续浏览目录、重试扫描)。
    var onVerified: () -> Void = {}
    var onCancel: () -> Void = {}
    var verify: ((String) async -> String?)?

    @State private var code = ""
    @State private var error: String?
    @State private var busy = false
    /// 验证失败后这个界面会自己把输入框清空,好让用户重新输一遍。那次清空不能
    /// 顺手把刚写上去的失败原因也清掉 —— 否则用户看到的就只是输入框莫名其妙
    /// 变空,既不知道码错了还是凭据缺了,也不知道为什么没往下走。
    @State private var keepsErrorOnNextChange = false
    @FocusState private var fieldFocused: Bool
    @FocusState private var focusedAction: String?

    private let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "⌫", "0", "✓"]

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.45)
            TVColor.bg.opacity(0.38).ignoresSafeArea()
            HStack(alignment: .center, spacing: 100) {
                leftPrompt
                    .focusSection()
                numberPad
                    .focusSection()
            }
            .padding(.horizontal, 120).padding(.vertical, 90)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { fieldFocused = true }
        .onExitCommand(perform: cancelEntry)
    }

    private var leftPrompt: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: "lock.shield.fill").font(.system(size: 30, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(LinearGradient(colors: [Color(hex: "#4d9a4d"), Color(hex: "#2a6a2a")],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.bottom, 24)
            TVEyebrow(text: PMString("ext.tv.otp.title", source.name)).padding(.bottom, 8)
            Text(PMString("ext.tv.otp.enterCode"))
                .tvFont(size: 44, weight: .bold, relativeTo: .title)
                .foregroundStyle(TVColor.text)
                .padding(.bottom, 16)
            Text(PMString("ext.tv.otp.body"))
                .tvFont(.meta).foregroundStyle(TVColor.textMuted)
                .frame(maxWidth: 520, alignment: .leading).lineSpacing(5).padding(.bottom, 28)

            // 真正的输入框而不是六个只读方格:聚焦时 Apple TV 会推送输入提示到
            // 已配对的 iPhone,在手机上打字比用遥控器点数字盘快得多。右侧数字盘
            // 保留给只有遥控器的场景。
            codeField.padding(.bottom, 18)

            if let error {
                Text(error).tvFont(.caption).foregroundStyle(TVColor.bad)
                    .frame(maxWidth: 560, alignment: .leading).lineSpacing(4)
            } else if busy {
                HStack(spacing: 12) {
                    ProgressView().tint(TVColor.brand)
                    Text(PMString("ext.tv.otp.verifying")).foregroundStyle(TVColor.textFaint)
                }
            } else {
                Text(PMString("ext.tv.otp.iphoneHint"))
                    .tvFont(.meta).foregroundStyle(TVColor.textGhost)
            }

            TVPillButton(
                title: String(localized: "cancel"),
                systemImage: "xmark",
                style: .glass,
                focusBinding: $focusedAction,
                focusID: "cancel",
                action: cancelEntry
            )
            .accessibilityIdentifier("tv.otp.cancel")
            .padding(.top, 24)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var codeField: some View {
        VStack(alignment: .leading, spacing: 10) {
            TVTextFieldBox(mono: true) {
                TextField("", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel(Text(PMString("ext.tv.otp.enterCode")))
                    .focused($fieldFocused)
                    .onExitCommand(perform: cancelEntry)
                    .onChange(of: code) { _, newValue in
                        let digits = TVOneTimeCodePolicy.sanitized(newValue)
                        if digits != newValue {
                            // 这次赋值会再触发一轮,错误留给那一轮处理。
                            code = digits
                            return
                        }
                        guard !keepsErrorOnNextChange else {
                            keepsErrorOnNextChange = false
                            return
                        }
                        error = nil
                    }
                    .onSubmit(submit)
            }
            .frame(maxWidth: 520, alignment: .leading)
        }
    }

    private var numberPad: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(100), spacing: 16), count: 3), spacing: 16) {
            ForEach(keys, id: \.self) { k in
                TVFocusButton(radius: 50, accent: k == "✓" ? TVColor.brand : TVColor.focusRing, scale: 1.12, lift: 6,
                              action: { tap(k) }) { focused in
                    Text(k)
                        .font(.system(size: k.count > 1 ? 30 : 40, weight: .semibold))
                        .foregroundStyle((focused || k == "✓") ? TVColor.onBrand : TVColor.text)
                        .frame(width: 100, height: 100)
                        .background((focused || k == "✓") ? TVColor.brand : TVColor.surface,
                                    in: Circle())
                }
                .disabled(k == "✓" && !TVOneTimeCodePolicy.isSubmittable(code))
            }
        }
        .frame(width: 332)
    }

    private func tap(_ k: String) {
        error = nil
        switch k {
        case "⌫": if !code.isEmpty { code.removeLast() }
        case "✓": submit()
        default: code = TVOneTimeCodePolicy.appending(k, to: code)
        }
    }

    private func cancelEntry() {
        fieldFocused = false
        focusedAction = nil
        onCancel()
        dismiss()
    }

    private func submit() {
        guard TVOneTimeCodePolicy.isSubmittable(code), !busy else { return }
        busy = true; error = nil
        Task {
            let err: String?
            if let verify { err = await verify(code) }
            else { err = await store.login2FA(sourceID: source.id, otp: code) }
            busy = false
            if let err {
                keepsErrorOnNextChange = !code.isEmpty
                code = ""
                error = err
                fieldFocused = true
            } else {
                onVerified()
                dismiss()
            }
        }
    }
}

/// 一次性验证码的输入规则。抽出来是因为遥控器数字盘与 iPhone 键盘是两条输入
/// 路径,长度与字符集必须由同一份规则约束,否则手机上能粘进字母或超长串。
enum TVOneTimeCodePolicy {
    static let maximumLength = 8
    static let minimumLength = 4

    static func sanitized(_ raw: String) -> String {
        String(raw.filter { $0.isASCII && $0.isNumber }.prefix(maximumLength))
    }

    static func appending(_ key: String, to code: String) -> String {
        sanitized(code + key)
    }

    static func isSubmittable(_ code: String) -> Bool {
        let digits = sanitized(code)
        return digits.count >= minimumLength && digits == code
    }
}
#endif
