import SwiftUI
import PrimuseKit

struct PreparedFnConnectGatewaySave {
    let binding: FnConnectGatewayBinding
    let credential: FnConnectGatewayCredential?
}

struct PendingFnConnectGatewayTwoFactor: Identifiable {
    let id: UUID
    let challenge: FnConnectTwoFactorChallenge
    let gateway: FnConnectGatewayAddress
    let credential: FnConnectGatewayCredential
    let scope: FnConnectGatewayScope
    let reading: SourceAddressFormPolicy.FormReading
    let probing: Set<UUID>
    let submittedSignature: String
}

extension AddSourceView {
    static func persistFnConnectGatewayCredential(
        _ payload: PreparedFnConnectGatewaySave?,
        sourceID: String
    ) -> Bool {
        guard let payload else {
            return FnConnectGatewayCredentialStore.deleteDedicatedCredential(sourceID: sourceID)
        }
        guard let credential = payload.credential else {
            return true
        }
        switch payload.binding.scope {
        case .shared:
            guard FnConnectGatewayCredentialStore.saveSharedCredential(credential) else { return false }
            return FnConnectGatewayCredentialStore.deleteDedicatedCredential(sourceID: sourceID)
        case .dedicated:
            return FnConnectGatewayCredentialStore.saveDedicatedCredential(credential, sourceID: sourceID)
        }
    }
}

extension SourceDraftCredentials {
    @MainActor
    func persist(for source: MusicSource, gateway: PreparedFnConnectGatewaySave?, manager: SourceManager) -> Bool {
        guard source.authType != .none || gateway != nil || !headers.isEmpty else { return true }
        let id = source.id
        do {
            try manager.credentialsWillChange(for: id)
            let saved = secret.isEmpty ? KeychainService.deletePassword(for: id) : KeychainService.setPassword(secret, for: id)
            guard saved,
                  gateway == nil || AddSourceView.persistFnConnectGatewayCredential(gateway, sourceID: id),
                  headers.isEmpty || SourceCustomHeaderCredentialStore.save(headers, sourceID: id),
                  accessCode.map({ KeychainService.setPassword($0, for: FnMusicAPIProtocol.fnConnectAccessCodeAccount(sourceID: id)) }) ?? true
            else {
                manager.credentialsChangeOutcomeUncertain(for: id)
                return false
            }
            try manager.credentialsDidChange(for: id)
            if !headers.isEmpty { SourceCustomHeaders.register(source: source, headers: headers) }
            return true
        } catch {
            manager.credentialsChangeOutcomeUncertain(for: id)
            return false
        }
    }

    @MainActor
    func rollback(for source: MusicSource, gateway: PreparedFnConnectGatewaySave?, manager: SourceManager) -> Bool {
        let id = source.id
        _ = try? manager.credentialsWillChange(for: id)
        let removedGateway = gateway == nil || FnConnectGatewayCredentialStore.deleteDedicatedCredential(sourceID: id)
        let removedHeaders = headers.isEmpty || SourceCustomHeaderCredentialStore.delete(sourceID: id)
        let removedCode = accessCode == nil || KeychainService.deletePassword(for: FnMusicAPIProtocol.fnConnectAccessCodeAccount(sourceID: id))
        guard KeychainService.deletePassword(for: id), removedGateway, removedHeaders, removedCode,
              (try? manager.credentialsDidChange(for: id)) != nil else {
            manager.credentialsChangeOutcomeUncertain(for: id)
            return false
        }
        return true
    }
}

// MARK: - FN Connect Gateway 2FA Sheet

struct FnConnectGatewayTwoFactorSheet: View {
    let challenge: FnConnectTwoFactorChallenge
    let onSuccess: (FnConnectGatewayPersistedSession) -> Void
    let onCancel: () -> Void

    @State private var code = ""
    @State private var trustDevice = true
    @State private var isVerifying = false
    @State private var errorMessage: String?
    @FocusState private var isCodeFocused: Bool

    private var trimmedCode: String {
        code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            Form {
                Section {
                    TextField("fnconnect_gateway_2fa_code", text: $code)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .focused($isCodeFocused)
                        .submitLabel(.done)
                        .onSubmit { verify() }
                    Toggle("remember_device", isOn: $trustDevice)
                } header: {
                    Text(verbatim: "\(challenge.username) · \(challenge.fnID)")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .disabled(isVerifying)
            .navigationTitle(String(localized: "fnconnect_gateway_2fa_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { onCancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isVerifying {
                        ProgressView()
                    } else {
                        Button("fnconnect_gateway_2fa_verify") { verify() }
                            .disabled(trimmedCode.isEmpty)
                            .fontWeight(.semibold)
                    }
                }
            }
            .onAppear { isCodeFocused = true }
        }
        .interactiveDismissDisabled(isVerifying)
        #else
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("fnconnect_gateway_2fa_title")
                    .font(.headline)
                Text(verbatim: "\(challenge.username) · \(challenge.fnID)")
                    .font(.caption)
                    .foregroundStyle(PMColor.textFaint)
            }
            TextField("fnconnect_gateway_2fa_code", text: $code)
                .textFieldStyle(.roundedBorder)
                .focused($isCodeFocused)
                .onSubmit { verify() }
            Toggle("remember_device", isOn: $trustDevice)
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                if isVerifying { ProgressView().controlSize(.small) }
                Spacer()
                Button("cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("fnconnect_gateway_2fa_verify") { verify() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedCode.isEmpty || isVerifying)
            }
        }
        .padding(20)
        .frame(width: 340)
        .disabled(isVerifying)
        .onAppear { isCodeFocused = true }
        #endif
    }

    private func verify() {
        let otp = trimmedCode
        guard !otp.isEmpty, !isVerifying else { return }
        isVerifying = true
        errorMessage = nil
        Task { @MainActor in
            do {
                let session = try await FnConnectGatewaySessionStore.shared.verifyTwoFactor(
                    challenge: challenge,
                    code: otp,
                    trustDevice: trustDevice
                )
                isVerifying = false
                onSuccess(session)
            } catch {
                isVerifying = false
                if !OperationCancellationPolicy.isCancellation(error) {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
