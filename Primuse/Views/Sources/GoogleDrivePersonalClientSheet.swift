import SwiftUI
import PrimuseKit

/// 说明页填好的东西:客户端 ID、Mac 上桌面应用客户端的密钥、要不要写回 Google Drive。
struct GooglePersonalClientRequest: Equatable {
    var clientID: String
    var clientSecret: String?
    var allowsWriting: Bool
}

/// Google Drive「用自己的 Google Cloud 凭据」(#585):为什么要这样做、在 Google Cloud 控制台里怎么建客户端,
/// 填客户端(Mac 还要填密钥),选要不要写回。点了按钮只记下要做什么就收起,系统登录页等这一页完全收起再开
/// (见 `GooglePersonalClientFlowState`)。iPhone、iPad 用 iOS 类型的客户端;Mac 用桌面应用类型的,
/// 回跳到本机回环地址(见 `OAuthLoopbackReceiver`)。
struct GoogleDrivePersonalClientSheet: View {
    /// 预填存着的客户端用的那个源;手机替 Apple TV 登录时没有。
    let credentialsSourceID: String?
    /// 手机替 Apple TV 登录时预填的:电视二维码带来的客户端 ID,或这一页上次选好的。
    var suggestion: GooglePersonalClientRequest?
    let isUsingPersonalClient: Bool
    let onAction: (GooglePersonalClientFlowState.Action) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var allowsWriting = true

    private static let consoleURL = URL(string: "https://console.cloud.google.com/")!

    private static var isMac: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    private var request: GooglePersonalClientRequest? {
        guard let id = GoogleDrivePersonalClientPolicy.normalizedClientID(clientID) else { return nil }
        guard Self.isMac else { return .init(clientID: id, clientSecret: nil, allowsWriting: allowsWriting) }
        guard let secret = GoogleDrivePersonalClientPolicy.normalizedClientSecret(clientSecret) else { return nil }
        return .init(clientID: id, clientSecret: secret, allowsWriting: allowsWriting)
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            Text("gdrive_personal_title")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PMColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(height: 48)
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            form
                .formStyle(.grouped)
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            HStack {
                Spacer()
                Button("cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
        }
        .frame(width: 560, height: 640)
        .background(PMColor.bg)
        #else
        NavigationStack {
            form
                .navigationTitle(Text("gdrive_personal_title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("cancel") { dismiss() }
                    }
                }
        }
        #endif
    }

    private var form: some View {
        Form {
            Section {
                Text("gdrive_personal_intro")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                step(1, Text("gdrive_personal_step_project"))
                step(2, Text("gdrive_personal_step_branding"))
                step(3, Text("gdrive_personal_step_publish"))
                if Self.isMac {
                    step(4, Text("gdrive_personal_step_client_desktop"))
                    step(5, Text("gdrive_personal_step_paste_desktop"))
                } else {
                    step(4, Text(String(
                        format: String(localized: "gdrive_personal_step_client_format"),
                        GoogleDrivePersonalClientPolicy.iOSBundleID
                    )))
                    step(5, Text("gdrive_personal_step_paste"))
                }
            } header: {
                Link(destination: Self.consoleURL) {
                    Label {
                        Text(verbatim: "console.cloud.google.com")
                    } icon: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .textCase(nil)
                }
            }

            Section {
                credentialFields
            } header: {
                SettingsInfoHeader("gdrive_personal_client_id") {
                    Text("gdrive_personal_other_devices")
                }
            }

            Section {
                Toggle(isOn: $allowsWriting) {
                    SettingsInfoLabel("gdrive_personal_allow_writing") {
                        Text("gdrive_personal_allow_writing_footer")
                    }
                }
            }

            Section {
                Button {
                    guard let request else { return }
                    onAction(.connect(request))
                    dismiss()
                } label: {
                    Label("gdrive_personal_connect", systemImage: "folder.badge.person.crop")
                        .fontWeight(.semibold)
                }
                .disabled(request == nil)

                if isUsingPersonalClient {
                    Button {
                        onAction(.switchToStandard)
                        dismiss()
                    } label: {
                        Label("gdrive_personal_switch_to_standard", systemImage: "doc.badge.plus")
                    }
                }
            }
        }
        .task { await prefill() }
    }

    @ViewBuilder
    private var credentialFields: some View {
        #if os(iOS)
        TextField("gdrive_personal_client_id", text: $clientID, axis: .vertical)
            .font(.callout.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .lineLimit(1...3)
        #else
        TextField("gdrive_personal_client_id", text: $clientID)
            .font(.callout.monospaced())
            .autocorrectionDisabled()
        SecureField("gdrive_personal_client_secret", text: $clientSecret)
            .font(.callout.monospaced())
        #endif
        if !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           GoogleDrivePersonalClientPolicy.normalizedClientID(clientID) == nil {
            Text("gdrive_personal_invalid_client_id")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private func step(_ number: Int, _ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.textOnAccent)
                .frame(width: 20, height: 20)
                .background(Color.accentColor.gradient, in: Circle())
            text
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 已经在用自己的客户端的源,把这类设备能用的那个客户端填上、写回开关照上次授权的选,重新登录不用再去复制;
    /// 存着的是另一类设备的客户端(Mac 的桌面应用客户端到了 iPhone 上)就留空。替电视登录时用 `suggestion`。
    private func prefill() async {
        guard clientID.isEmpty else { return }
        if let credentialsSourceID {
            let manager = CloudTokenManager(sourceID: credentialsSourceID)
            if case .found(let credentials) = await manager.lookupAppCredentials(),
               GoogleDrivePersonalClientPolicy.isPersonalClient(
                   credentials.clientId,
                   builtInClientID: BuiltInCloudCredentials.credentials(for: .googleDrive)?.clientId
               ),
               GoogleDrivePersonalClientPolicy.canSignIn(withClientSecret: credentials.clientSecret, onMac: Self.isMac),
               clientID.isEmpty {
                clientID = credentials.clientId
                clientSecret = credentials.clientSecret ?? ""
            }
            if isUsingPersonalClient, case .found(let tokens) = await manager.lookupTokens() {
                allowsWriting = GoogleDrivePersonalClientPolicy.grantsWriting(tokenExtra: tokens.extra)
            }
        }
        if clientID.isEmpty, let suggestion {
            clientID = suggestion.clientID
            allowsWriting = suggestion.allowsWriting
        }
    }
}
