import Foundation
import Testing
@testable import PrimuseKit

@Suite("SMBURLPolicy")
struct SMBURLPolicyTests {
    @Test("Default port 445 is omitted from smb:// server URL")
    func serverURLOmitsDefaultPort445() {
        #expect(SMBURLPolicy.serverURL(connectHost: "192.168.1.20", port: 445)?.absoluteString == "smb://192.168.1.20")
        #expect(SMBURLPolicy.serverURL(connectHost: "mac-mini.local", port: 445)?.absoluteString == "smb://mac-mini.local")
        #expect(SMBURLPolicy.serverURL(connectHost: "fe80::1", port: 445)?.absoluteString == "smb://[fe80::1]")
        #expect(SMBURLPolicy.serverURL(connectHost: "[2001:db8::8]", port: 445)?.absoluteString == "smb://[2001:db8::8]")
    }

    @Test("Custom non-445 port is preserved in smb:// server URL")
    func serverURLPreservesNonDefaultPort() {
        #expect(SMBURLPolicy.serverURL(connectHost: "192.168.1.20", port: 1445)?.absoluteString == "smb://192.168.1.20:1445")
        #expect(SMBURLPolicy.serverURL(connectHost: "mac-mini.local", port: 4450)?.absoluteString == "smb://mac-mini.local:4450")
        #expect(SMBURLPolicy.serverURL(connectHost: "2001:db8::8", port: 4450)?.absoluteString == "smb://[2001:db8::8]:4450")
    }

    @Test("Invalid host or port returns nil")
    func serverURLRejectsInvalidInput() {
        #expect(SMBURLPolicy.serverURL(connectHost: "   ", port: 445) == nil)
        #expect(SMBURLPolicy.serverURL(connectHost: "[]", port: 445) == nil)
        #expect(SMBURLPolicy.serverURL(connectHost: "192.168.1.20", port: 0) == nil)
        #expect(SMBURLPolicy.serverURL(connectHost: "192.168.1.20", port: 70_000) == nil)
    }

    @Test("Visible share filter retains macOS special home shares and hides $-shares")
    func visibleShareFilter() {
        #expect(SMBURLPolicy.isUserVisibleShare("chenqi"))
        #expect(SMBURLPolicy.isUserVisibleShare("Public"))
        #expect(SMBURLPolicy.isUserVisibleShare("Music"))
        #expect(!SMBURLPolicy.isUserVisibleShare("IPC$"))
        #expect(!SMBURLPolicy.isUserVisibleShare("ADMIN$"))
        #expect(!SMBURLPolicy.isUserVisibleShare("C$"))
        #expect(!SMBURLPolicy.isUserVisibleShare("print$"))
        #expect(!SMBURLPolicy.isUserVisibleShare("  "))
    }

    @Test("Address probe selection label uses real transport scheme instead of http:445")
    func probeSelectionLabelUsesRealScheme() {
        let smbCandidate = SourceConnectionCandidatePlanner.Candidate(
            useSsl: false, port: 445, origin: .fixedProtocolPort
        )
        #expect(SMBURLPolicy.probeSelectionLabel(sourceType: .smb, candidate: smbCandidate) == "smb:445")

        let sftpCandidate = SourceConnectionCandidatePlanner.Candidate(
            useSsl: false, port: 22, origin: .fixedProtocolPort
        )
        #expect(SMBURLPolicy.probeSelectionLabel(sourceType: .sftp, candidate: sftpCandidate) == "sftp:22")

        let nfsCandidate = SourceConnectionCandidatePlanner.Candidate(
            useSsl: false, port: 2049, origin: .fixedProtocolPort
        )
        #expect(SMBURLPolicy.probeSelectionLabel(sourceType: .nfs, candidate: nfsCandidate) == "nfs:2049")

        let ftpsCandidate = SourceConnectionCandidatePlanner.Candidate(
            useSsl: true, port: 990, origin: .manualOverride
        )
        #expect(SMBURLPolicy.probeSelectionLabel(sourceType: .ftp, candidate: ftpsCandidate) == "ftps:990")

        let httpsCandidate = SourceConnectionCandidatePlanner.Candidate(
            useSsl: true, port: 443, origin: .schemeDefaultPort
        )
        #expect(SMBURLPolicy.probeSelectionLabel(sourceType: .navidrome, candidate: httpsCandidate) == "https:443")
    }

    @Test("Path resolution and NSError domain+code chain formatting")
    func pathResolutionAndErrorSummary() {
        #expect(SMBURLPolicy.resolvePath("/", configuredShare: "") == .serverRoot)
        #expect(SMBURLPolicy.resolvePath("/Music/Jazz", configuredShare: "") == .share(name: "Music", relativePath: "/Jazz"))
        #expect(SMBURLPolicy.resolvePath("/Music/Jazz", configuredShare: "Music") == .share(name: "Music", relativePath: "/Jazz"))
        #expect(SMBURLPolicy.resolvePath("/Jazz", configuredShare: "Music") == .share(name: "Music", relativePath: "/Jazz"))

        let inner = NSError(domain: NSPOSIXErrorDomain, code: 13)
        let outer = NSError(domain: "com.primuse.smb", code: 2, userInfo: [NSUnderlyingErrorKey: inner])
        #expect(SMBURLPolicy.errorSummary(outer) == "com.primuse.smb(2)->\(NSPOSIXErrorDomain)(13)")
    }
}
