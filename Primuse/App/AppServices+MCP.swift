import Foundation

extension AppServices {
    func startMCPServerIfEnabled() {
        #if os(macOS)
        MCPServerController.shared.startIfEnabled(services: self)
        #endif
    }
}
