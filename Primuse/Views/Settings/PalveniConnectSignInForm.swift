import PrimuseKit
import SwiftUI

/// 「Palveni Connect」设置页没登录时的登录表单,iPhone、iPad 和 Mac 各一份(给哪几种方式、哪种在前、账号密码
/// 收不收起来见 `PalveniConnectSignInOptions`),以及一键开启远程访问之前的同意页。
///
/// 每种方式一颗一眼认得出的按钮:主要的实底、次要的描边,停用时也还是按钮的样子。正在用哪种方式登录,就在那颗
/// 按钮里转圈、写「正在登录…」,其余按钮一起停用,不在列表里另插一行进度。
struct PalveniConnectSignInButton: View {
    enum Prominence {
        case primary
        case secondary
    }

    let title: LocalizedStringKey
    let systemImage: String
    var prominence: Prominence = .primary
    let isSigningIn: Bool
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        switch prominence {
        case .primary:
            button.buttonStyle(.borderedProminent).prominentLabelOnAccent()
        case .secondary:
            button.buttonStyle(.bordered)
        }
    }

    private var button: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isSigningIn {
                    ProgressView()
                        #if os(macOS)
                        .controlSize(.mini)
                        #else
                        .controlSize(.small)
                        #endif
                } else {
                    Image(systemName: systemImage)
                }
                Text(isSigningIn ? "palveni_connect_signing_in" : title)
            }
            #if os(iOS)
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
            #endif
        }
        #if os(iOS)
        .controlSize(.large)
        #endif
        .disabled(!isEnabled || isSigningIn)
    }
}

/// 两端共用的登录动作和输入状态。
private extension PalveniConnectSignInOptions {
    /// 出错时说明跟在哪一组下面:点的是账号密码,或者只有账号密码一种方式时,跟在账号密码下面。
    func showsErrorBelowPassword(lastMethod: Method?) -> Bool {
        lastMethod == .password || !offersOneTapSignIn
    }

    /// 「开启远程访问」按钮旁边的说明(这个版本拿不出购买凭证时)。
    var primuseAICaveatText: String? {
        primuseAICaveat.map { String(localized: String.LocalizationValue($0.localizationKey)) }
    }
}

// MARK: - 一键开启的同意

/// 一次「先问过再一键开启远程访问」:同意后接着做 `onAgree`(把刚才点的开启或关联做完)。
/// 已经同意过时弹出来的是说明页,可以撤回。Apple TV 有自己的一份(`TVPalveniConnectSettingsView`)。
struct PalveniConnectConsentRequest: Identifiable {
    let id = UUID()
    let onAgree: @MainActor () -> Void

    init(onAgree: @escaping @MainActor () -> Void = {}) {
        self.onAgree = onAgree
    }

    /// 一键开启、关联之前:同意过就当场做 `action`,返回 nil;没同意过返回要弹的同意页,点了同意再做。
    @MainActor
    static func afterConsent(_ action: @escaping @MainActor () -> Void) -> PalveniConnectConsentRequest? {
        guard !PalveniConnectService.shared.hasRemoteAccessConsent else {
            action()
            return nil
        }
        return PalveniConnectConsentRequest(onAgree: action)
    }
}

extension View {
    /// 挂在设置页上:`request` 有值时弹出一键开启远程访问的同意页。
    func palveniConnectConsentSheet(_ request: Binding<PalveniConnectConsentRequest?>) -> some View {
        sheet(item: request) { request in
            PalveniConnectConsentSheet(request: request)
        }
    }
}

/// 一键开启远程访问的同意页。还没同意时是「同意并开启 / 暂不开启」;已经同意过再打开是说明页,可以撤回
/// (撤回只是不再一键开启,已登录的设备不退出)。和内置 AI 的同意分开:内置 AI 关着、没同意也能开启。
/// 语气平实:先说为什么要问,再说发什么、做什么用、音乐走哪里、怎么删。
struct PalveniConnectConsentSheet: View {
    let request: PalveniConnectConsentRequest

    @Environment(\.dismiss) private var dismiss
    /// 打开时就定下来:点同意之后不要在关掉的动画里变成说明页。
    @State private var reviewing: Bool

    private var service: PalveniConnectService { .shared }

    init(request: PalveniConnectConsentRequest) {
        self.request = request
        _reviewing = State(initialValue: PalveniConnectService.shared.hasRemoteAccessConsent)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                header
                pointsCard
            }
            .padding(.horizontal, 22)
            .padding(.top, 28)
            .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .builtInAIConsentActionsBar { actions }
        #if os(macOS)
        .frame(width: 480, height: 600)
        #else
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #endif
        .accessibilityIdentifier("palveniConnect.consent")
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: reviewing ? "checkmark.shield" : PalveniConnectSourcesEntry.systemImage)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 64, height: 64)
                .background(Color.accentColor.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            Text("palveni_connect_consent_title")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("palveni_connect_consent_lead")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private var pointsCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(PalveniConnectSignInOptions.RemoteAccessConsent.points) { point in
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: point.systemImage)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                        .frame(width: 26)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(LocalizedStringKey(point.titleKey))
                            .font(.subheadline.weight(.semibold))
                        Text(LocalizedStringKey(point.detailKey))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(16)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var actions: some View {
        VStack(spacing: 10) {
            if reviewing {
                Button {
                    dismiss()
                } label: {
                    Text("done").frame(maxWidth: .infinity)
                }
                .builtInAIConsentPrimaryButton()
                .keyboardShortcut(.defaultAction)
                Button(role: .destructive, action: withdraw) {
                    Text("palveni_connect_consent_withdraw").frame(maxWidth: .infinity)
                }
                .builtInAIConsentSecondaryButton()
                .accessibilityIdentifier("palveniConnect.consent.withdraw")
            } else {
                Button(action: agree) {
                    Text("palveni_connect_consent_agree").frame(maxWidth: .infinity)
                }
                .builtInAIConsentPrimaryButton()
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("palveniConnect.consent.agree")
                Button {
                    dismiss()
                } label: {
                    Text("palveni_connect_consent_decline").frame(maxWidth: .infinity)
                }
                .builtInAIConsentSecondaryButton()
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("palveniConnect.consent.decline")
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 12)
        .padding(.bottom, 16)
    }

    private func agree() {
        service.recordRemoteAccessConsent()
        let onAgree = request.onAgree
        dismiss()
        onAgree()
    }

    private func withdraw() {
        service.withdrawRemoteAccessConsent()
        dismiss()
    }
}

// MARK: - iPhone、iPad

#if os(iOS)
/// iPhone、iPad 的登录表单。默认控制端:「开启远程访问」一颗主按钮在「账号」段里,下面一小行「已有账号?用账号和
/// 密码登录」,点开才显示输入框。自建控制端:只有账号密码。
struct PalveniConnectSignInSections: View {
    let options: PalveniConnectSignInOptions
    /// 「账号」段的脚注。
    let note: String
    /// 设置页上挂着的同意页(第一次一键开启时弹)。
    @Binding var consentRequest: PalveniConnectConsentRequest?

    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var username = ""
    @State private var password = ""
    @State private var showsPasswordSignIn = false
    /// 最近点的是哪种方式:出错时说明跟在它下面。
    @State private var lastMethod: PalveniConnectSignInOptions.Method?

    private var service: PalveniConnectService { .shared }

    var body: some View {
        let errorBelowPassword = options.showsErrorBelowPassword(lastMethod: lastMethod)
        if options.offersOneTapSignIn {
            Section {
                PalveniConnectSignInButton(
                    title: "palveni_connect_enable_remote_access",
                    systemImage: PalveniConnectSourcesEntry.systemImage,
                    isSigningIn: service.isSigningIn(with: .primuseAI),
                    isEnabled: !service.isBusy,
                    action: enableRemoteAccess
                )
                .signInFormButtonRow()
                if let caveat = options.primuseAICaveatText {
                    Text(verbatim: caveat)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 0, trailing: 4))
                        .listRowSeparator(.hidden)
                }
                if !errorBelowPassword { errorRow }
            } header: {
                SettingsInfoHeader("palveni_connect_account_section") {
                    Text(verbatim: note)
                }
            }
        }
        if options.collapsesPassword {
            Section {
                DisclosureGroup(isExpanded: $showsPasswordSignIn) {
                    passwordRows(showsError: errorBelowPassword)
                } label: {
                    Text("palveni_connect_sign_in_password_existing")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                if showsPasswordSignIn {
                    SettingsInfoHeader("palveni_connect_account_section") {
                        Text("palveni_connect_sign_in_password_footer")
                    }
                }
            }
        } else {
            Section {
                passwordRows(showsError: errorBelowPassword)
            } header: {
                SettingsInfoHeader("palveni_connect_account_section") {
                    Text(verbatim: note)
                }
            }
        }
    }

    @ViewBuilder
    private func passwordRows(showsError: Bool) -> some View {
        TextField("palveni_connect_username", text: $username)
            .textContentType(.username)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        RevealableSecureField(title: "palveni_connect_password", text: $password)
            .onSubmit(signIn)
        // 和两个输入框隔开一段,整行宽的实底按钮,不再像第三个输入框。
        PalveniConnectSignInButton(
            title: "palveni_connect_sign_in",
            systemImage: "person.badge.key",
            isSigningIn: service.isSigningIn(with: .password),
            isEnabled: canSubmitPassword,
            action: signIn
        )
        .signInFormButtonRow(top: 14)
        if showsError { errorRow }
    }

    @ViewBuilder
    private var errorRow: some View {
        if let error = service.lastError {
            Text(verbatim: error)
                .font(.footnote)
                .foregroundStyle(.red)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 0, trailing: 4))
                .listRowSeparator(.hidden)
        }
    }

    private var canSubmitPassword: Bool {
        !service.isBusy && !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
    }

    private func signIn() {
        guard canSubmitPassword else { return }
        lastMethod = .password
        let name = username
        let secret = password
        Task {
            if await service.signIn(username: name, password: secret) { password = "" }
        }
    }

    /// 第一次点(或撤回同意之后)先弹同意页,同意了再开启。
    private func enableRemoteAccess() {
        lastMethod = .primuseAI
        let relay = intelligence.primuseRelayClient
        consentRequest = PalveniConnectConsentRequest.afterConsent {
            Task { _ = await PalveniConnectService.shared.signInWithPrimuseAI(using: relay) }
        }
    }
}

private extension View {
    /// Form 里单独一行的整宽按钮:不要行底色和分隔线,看上去是一颗按钮,不是列表里的一行。
    func signInFormButtonRow(top: CGFloat = 0) -> some View {
        listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: top, leading: 0, bottom: 0, trailing: 0))
            .listRowSeparator(.hidden)
    }
}
#endif

// MARK: - Mac

#if os(macOS)
/// Mac 的登录表单,规则和 iPhone 一样:「开启远程访问」在「账号」组里,账号密码在下面一小行里,点开才显示;
/// 自建控制端只有账号密码。
struct MacPalveniConnectSignInSections: View {
    let options: PalveniConnectSignInOptions
    /// 「账号」组下面的说明。
    let note: String
    /// 设置页上挂着的同意页(第一次一键开启时弹)。
    @Binding var consentRequest: PalveniConnectConsentRequest?

    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var username = ""
    @State private var password = ""
    @State private var showsPasswordSignIn = false
    @State private var lastMethod: PalveniConnectSignInOptions.Method?

    private var service: PalveniConnectService { .shared }

    var body: some View {
        let errorBelowPassword = options.showsErrorBelowPassword(lastMethod: lastMethod)
        MacSTSection(String(localized: "palveni_connect_account_section"), help: note) {
            MacSTGroup {
                if options.offersOneTapSignIn {
                    MacSTRow(
                        String(localized: "palveni_connect_remote_access_title"),
                        hint: options.primuseAICaveatText,
                        hintLineLimit: 3,
                        divider: false
                    ) {
                        PalveniConnectSignInButton(
                            title: "palveni_connect_enable_remote_access",
                            systemImage: PalveniConnectSourcesEntry.systemImage,
                            isSigningIn: service.isSigningIn(with: .primuseAI),
                            isEnabled: !service.isBusy,
                            action: enableRemoteAccess
                        )
                    }
                    if !errorBelowPassword { errorNote }
                } else {
                    passwordRows(divider: false, showsError: errorBelowPassword)
                }
            }
        }
        if options.collapsesPassword {
            MacSTSection {
                MacSTGroup {
                    Button {
                        showsPasswordSignIn.toggle()
                    } label: {
                        HStack(spacing: 12) {
                            Text("palveni_connect_sign_in_password_existing")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(PMColor.text)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: showsPasswordSignIn ? "chevron.up" : "chevron.down")
                                .foregroundStyle(PMColor.textMuted)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showsPasswordSignIn { passwordRows(divider: true, showsError: errorBelowPassword) }
                }
            }
        }
    }

    @ViewBuilder
    private func passwordRows(divider: Bool, showsError: Bool) -> some View {
        MacSTRow(
            String(localized: "palveni_connect_username"),
            help: options.collapsesPassword ? String(localized: "palveni_connect_sign_in_password_footer") : nil,
            divider: divider
        ) {
            TextField("", text: $username)
                .textFieldStyle(.roundedBorder)
                .frame(width: MacPalveniConnectSettingsSheet.controlWidth)
        }
        MacSTRow(String(localized: "palveni_connect_password")) {
            SecureField("", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(width: MacPalveniConnectSettingsSheet.controlWidth)
                .onSubmit(signIn)
        }
        MacSTRow("") {
            PalveniConnectSignInButton(
                title: "palveni_connect_sign_in",
                systemImage: "person.badge.key",
                isSigningIn: service.isSigningIn(with: .password),
                isEnabled: canSubmitPassword,
                action: signIn
            )
        }
        if showsError { errorNote }
    }

    @ViewBuilder
    private var errorNote: some View {
        if let error = service.lastError {
            Text(verbatim: error)
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
    }

    private var canSubmitPassword: Bool {
        !service.isBusy && !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
    }

    private func signIn() {
        guard canSubmitPassword else { return }
        lastMethod = .password
        let name = username
        let secret = password
        Task {
            if await service.signIn(username: name, password: secret) { password = "" }
        }
    }

    /// 第一次点(或撤回同意之后)先弹同意页,同意了再开启。
    private func enableRemoteAccess() {
        lastMethod = .primuseAI
        let relay = intelligence.primuseRelayClient
        consentRequest = PalveniConnectConsentRequest.afterConsent {
            Task { _ = await PalveniConnectService.shared.signInWithPrimuseAI(using: relay) }
        }
    }
}
#endif
