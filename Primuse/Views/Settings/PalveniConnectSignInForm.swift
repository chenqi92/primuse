import PrimuseKit
import SwiftUI

/// 「Palveni Connect」设置页没登录时的登录表单,iPhone、iPad 和 Mac 各一份(给哪几种方式、哪种在前、账号密码
/// 收不收起来见 `PalveniConnectSignInOptions`)。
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

    /// Primuse AI 的按钮:排在 Palveni 账号后面时是次要的描边按钮。
    var primuseAIProminence: PalveniConnectSignInButton.Prominence {
        primary == .primuseAI ? .primary : .secondary
    }

    /// Primuse AI 按钮旁边的说明(这个版本拿不出购买凭证时)。
    var primuseAICaveatText: String? {
        primuseAICaveat.map { String(localized: String.LocalizationValue($0.localizationKey)) }
    }
}

/// 打开 palveni.com 授权页的那一步(iPhone、iPad 是网页登录窗口,Mac 是系统浏览器)。
@MainActor
private func openPalveniAuthorizationPage(_ url: URL) async throws -> URL {
    try await PalveniAccountWebAuthorizer.shared.open(url)
}

#if os(iOS)
/// iPhone、iPad 的登录表单:一键登录的按钮(Palveni 账号在前,Primuse AI 在后)在「账号」段里,账号密码在下面
/// 一组(有一键登录时收起,点开才显示)。
struct PalveniConnectSignInSections: View {
    let options: PalveniConnectSignInOptions
    /// 「账号」段的脚注。
    let note: String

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
                if options.offersPalveniAccount {
                    PalveniConnectSignInButton(
                        title: "palveni_connect_sign_in_palveni",
                        systemImage: "person.crop.circle",
                        isSigningIn: service.isSigningIn(with: .palveniAccount),
                        isEnabled: !service.isBusy,
                        action: signInWithPalveniAccount
                    )
                    .signInFormButtonRow()
                }
                if options.offersPrimuseAI {
                    PalveniConnectSignInButton(
                        title: "palveni_connect_sign_in_primuse_ai",
                        systemImage: "sparkles",
                        prominence: options.primuseAIProminence,
                        isSigningIn: service.isSigningIn(with: .primuseAI),
                        isEnabled: !service.isBusy,
                        action: signInWithPrimuseAI
                    )
                    .signInFormButtonRow(top: options.offersPalveniAccount ? 10 : 0)
                    if let caveat = options.primuseAICaveatText {
                        Text(verbatim: caveat)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 0, trailing: 4))
                            .listRowSeparator(.hidden)
                    }
                }
                if !errorBelowPassword { errorRow }
            } header: {
                Text("palveni_connect_account_section")
            } footer: {
                Text(verbatim: note)
            }
        }
        if options.collapsesPassword {
            Section {
                DisclosureGroup(isExpanded: $showsPasswordSignIn) {
                    passwordRows(showsError: errorBelowPassword)
                } label: {
                    Text("palveni_connect_sign_in_password_choice")
                }
            } footer: {
                Text("palveni_connect_sign_in_password_footer")
            }
        } else {
            Section {
                passwordRows(showsError: errorBelowPassword)
            } header: {
                Text("palveni_connect_account_section")
            } footer: {
                Text(verbatim: note)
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

    private func signInWithPrimuseAI() {
        lastMethod = .primuseAI
        let relay = intelligence.primuseRelayClient
        Task { _ = await service.signInWithPrimuseAI(using: relay) }
    }

    private func signInWithPalveniAccount() {
        lastMethod = .palveniAccount
        Task { _ = await service.signInWithPalveniAccount(openAuthorizationPage: openPalveniAuthorizationPage) }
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

#if os(macOS)
/// Mac 的登录表单,规则和 iPhone 一样:一键登录在「账号」组里,账号密码在下面一组,有一键登录时收起。
/// Palveni 账号在系统浏览器里登录,等浏览器回来的时候旁边有「取消」。
struct MacPalveniConnectSignInSections: View {
    let options: PalveniConnectSignInOptions
    /// 「账号」组下面的说明。
    let note: String

    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var username = ""
    @State private var password = ""
    @State private var showsPasswordSignIn = false
    @State private var lastMethod: PalveniConnectSignInOptions.Method?

    private var service: PalveniConnectService { .shared }

    var body: some View {
        let errorBelowPassword = options.showsErrorBelowPassword(lastMethod: lastMethod)
        MacSTSection(String(localized: "palveni_connect_account_section"), hint: note) {
            MacSTGroup {
                if options.offersOneTapSignIn {
                    if options.offersPalveniAccount { palveniAccountRows }
                    if options.offersPrimuseAI {
                        MacSTRow(
                            String(localized: "palveni_connect_primuse_ai_title"),
                            hint: options.primuseAICaveatText,
                            hintLineLimit: 3,
                            divider: options.offersPalveniAccount
                        ) {
                            PalveniConnectSignInButton(
                                title: "palveni_connect_sign_in_primuse_ai",
                                systemImage: "sparkles",
                                prominence: options.primuseAIProminence,
                                isSigningIn: service.isSigningIn(with: .primuseAI),
                                isEnabled: !service.isBusy,
                                action: signInWithPrimuseAI
                            )
                        }
                    }
                    if !errorBelowPassword { errorNote }
                } else {
                    passwordRows(divider: false, showsError: errorBelowPassword)
                }
            }
        }
        if options.collapsesPassword {
            MacSTSection(hint: String(localized: "palveni_connect_sign_in_password_footer")) {
                MacSTGroup {
                    Button {
                        showsPasswordSignIn.toggle()
                    } label: {
                        MacSTRow(String(localized: "palveni_connect_sign_in_password_choice"), divider: false) {
                            Image(systemName: showsPasswordSignIn ? "chevron.up" : "chevron.down")
                                .foregroundStyle(PMColor.textMuted)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showsPasswordSignIn { passwordRows(divider: true, showsError: errorBelowPassword) }
                }
            }
        }
    }

    @ViewBuilder
    private var palveniAccountRows: some View {
        let waiting = service.isSigningIn(with: .palveniAccount)
        MacSTRow(String(localized: "palveni_connect_palveni_title"), divider: false) {
            HStack(spacing: 8) {
                if waiting {
                    Button("cancel") { PalveniAccountWebAuthorizer.shared.cancel() }
                }
                PalveniConnectSignInButton(
                    title: "palveni_connect_sign_in_palveni",
                    systemImage: "person.crop.circle",
                    isSigningIn: waiting,
                    isEnabled: !service.isBusy,
                    action: signInWithPalveniAccount
                )
            }
        }
        if waiting {
            Text("palveni_connect_palveni_waiting_browser")
                .font(.system(size: 11.5))
                .foregroundStyle(PMColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private func passwordRows(divider: Bool, showsError: Bool) -> some View {
        MacSTRow(String(localized: "palveni_connect_username"), divider: divider) {
            TextField("", text: $username)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
        }
        MacSTRow(String(localized: "palveni_connect_password")) {
            SecureField("", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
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

    private func signInWithPrimuseAI() {
        lastMethod = .primuseAI
        let relay = intelligence.primuseRelayClient
        Task { _ = await service.signInWithPrimuseAI(using: relay) }
    }

    private func signInWithPalveniAccount() {
        lastMethod = .palveniAccount
        Task { _ = await service.signInWithPalveniAccount(openAuthorizationPage: openPalveniAuthorizationPage) }
    }
}
#endif
