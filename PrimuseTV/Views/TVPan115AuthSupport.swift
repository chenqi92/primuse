#if os(tvOS)
import Foundation
import PrimuseKit
import SwiftUI

/// Apple TV 上 115 网盘的登录输入状态(新增源表单与「重新登录」共用)。
struct TVPan115AuthState {
    var chosenMethod: TVPan115AuthFormPolicy.Method?
    var refreshToken = ""
    var isExchanging = false
    var errorMessage: String?
    /// 115 的 Refresh Token 单次有效:一旦向服务端换出新的一对就先记在这里,
    /// 本机后续保存重试时直接复用,绝不拿已经作废的原串再去换第二次。
    var exchangedPair: (input: String, tokens: CloudTokenManager.Tokens)?

    func effectiveMethod(isEditingSource: Bool, hasClientID: Bool) -> TVPan115AuthFormPolicy.Method {
        TVPan115AuthFormPolicy.preferredMethod(
            chosen: chosenMethod,
            isEditingSource: isEditingSource,
            hasClientID: hasClientID
        )
    }
}

/// 115 网盘在 Apple TV 上的连接字段:与手机端 `CloudDriveConnectionView.pan115SetupView` 对齐,
/// 分段切换「使用 Refresh Token」与「扫码登录」(扫码只需 App ID,不需要 Client Secret)。
struct TVPan115AuthFieldsView: View {
    @Binding var state: TVPan115AuthState
    @Binding var clientID: String
    let isEditing: Bool
    let hasBuiltInClient: Bool
    var autofocusFirstField = false

    private var methodBinding: Binding<TVPan115AuthFormPolicy.Method> {
        let hasClient = hasBuiltInClient
            || !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Binding(
            get: { state.effectiveMethod(isEditingSource: isEditing, hasClientID: hasClient) },
            set: {
                state.chosenMethod = $0
                state.errorMessage = nil
            }
        )
    }

    var body: some View {
        let method = methodBinding.wrappedValue
        VStack(alignment: .leading, spacing: 18) {
            Picker(String(localized: "auth_method"), selection: methodBinding) {
                Text(String(localized: "pan115_token_login"))
                    .tag(TVPan115AuthFormPolicy.Method.refreshToken)
                Text(String(localized: "pan115_qr_login"))
                    .tag(TVPan115AuthFormPolicy.Method.qrCode)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 720)

            if method == .refreshToken {
                TVFormField(
                    label: isEditing
                        ? "Refresh Token · \(PMString("ext.tv.sources.form.passwordKeep"))"
                        : "Refresh Token",
                    text: $state.refreshToken,
                    secure: true,
                    autofocus: autofocusFirstField
                )
                .onChange(of: state.refreshToken) { _, _ in
                    state.errorMessage = nil
                }
                Text(String(localized: "pan115_token_consumed_hint"))
                    .tvFont(.meta)
                    .foregroundStyle(TVColor.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 720, alignment: .leading)
            } else {
                if !hasBuiltInClient {
                    TVFormField(
                        label: String(localized: "pan115_app_id"),
                        text: $clientID,
                        mono: true,
                        autofocus: autofocusFirstField
                    )
                    Text(PMString("ext.tv.sources.form.cloudClientHint"))
                        .tvFont(.meta)
                        .foregroundStyle(TVColor.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 720, alignment: .leading)
                }
                HStack(spacing: 12) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 20))
                        .foregroundStyle(TVColor.brand)
                    Text(PMString("ext.tv.sources.form.cloudScanHint"))
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textFaint)
                }
                .padding(.top, 4)
            }

            if let errorMessage = state.errorMessage, !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .tvFont(.meta, weight: .semibold)
                    .foregroundStyle(TVColor.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 720, alignment: .leading)
            }
        }
    }
}

enum TVPan115AuthRunner {
    @MainActor
    static func exchangeAndPersist(
        sourceID: String,
        state: Binding<TVPan115AuthState>
    ) async -> Bool {
        let trimmed = state.wrappedValue.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !state.wrappedValue.isExchanging else { return false }
        state.wrappedValue.isExchanging = true
        state.wrappedValue.errorMessage = nil
        defer { state.wrappedValue.isExchanging = false }

        do {
            let tokens: CloudTokenManager.Tokens
            if let cached = state.wrappedValue.exchangedPair, cached.input == trimmed {
                tokens = cached.tokens
            } else {
                let fresh = try await U115Source(sourceID: sourceID).exchangeRefreshToken(trimmed)
                state.wrappedValue.exchangedPair = (trimmed, fresh)
                tokens = fresh
            }
            guard await TVCloudConnectorFactory.persistPan115RefreshTokenExchange(
                sourceID: sourceID,
                tokens: tokens
            ) else {
                state.wrappedValue.errorMessage = PMString("ext.tv.sources.saveFailedBody")
                return false
            }
            state.wrappedValue.exchangedPair = nil
            state.wrappedValue.refreshToken = ""
            return true
        } catch let error as CloudDriveError {
            switch error {
            case .tokenRefreshFailed(let reason) where !reason.isEmpty:
                state.wrappedValue.errorMessage = reason
            default:
                state.wrappedValue.errorMessage = TVSourceErrorText.message(error: error)
            }
            return false
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                state.wrappedValue.errorMessage = TVSourceErrorText.message(error: error)
            }
            return false
        }
    }
}

/// 编辑页里的「通过 iCloud 同步」开关,下面一行说明关掉之后会怎样。
struct TVSourceICloudSyncSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TVSwitchRow(icon: isOn ? "icloud" : "icloud.slash",
                        title: PMString("source_syncs_via_icloud"),
                        isOn: $isOn)
            Text(PMString("source_syncs_via_icloud_tv_info"))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 720, alignment: .leading)
        }
        .padding(.top, 8)
    }
}
#endif
