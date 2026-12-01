import Foundation
import PrimuseKit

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
