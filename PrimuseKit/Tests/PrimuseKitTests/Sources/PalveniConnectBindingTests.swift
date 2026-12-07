import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectBindingTests {
    private let binding = PalveniConnectBinding(
        controlURL: "https://connect.example.com",
        nodeID: "node-1",
        nodeName: "Home NAS",
        serviceID: "navidrome",
        serviceName: "Navidrome",
        scheme: "https",
        originalHost: "music.example.com"
    )

    @Test func roundTripsThroughJSON() throws {
        let data = try JSONEncoder().encode(binding)
        #expect(try JSONDecoder().decode(PalveniConnectBinding.self, from: data) == binding)
    }

    @Test func fieldsAddedByANewerBuildAreIgnored() throws {
        let json = """
        {"controlURL":"https://connect.example.com","nodeID":"node-1","nodeName":"Home NAS",
         "serviceID":"navidrome","serviceName":"Navidrome","scheme":"https",
         "originalHost":"music.example.com","preferred":true,"relay":{"mode":"never"},"port":4533}
        """
        #expect(try JSONDecoder().decode(PalveniConnectBinding.self, from: Data(json.utf8)) == binding)
    }

    @Test func aMissingOriginalHostIsLeftOutOfTheJSON() throws {
        var plain = binding
        plain.scheme = "http"
        plain.originalHost = nil
        let data = try JSONEncoder().encode(plain)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["originalHost"] == nil)
        #expect(try JSONDecoder().decode(PalveniConnectBinding.self, from: data) == plain)
    }

    @Test func validationNamesEachProblem() {
        #expect(binding.isUsable)
        #expect(binding.validationIssues.isEmpty)

        var broken = binding
        broken.nodeID = "  "
        broken.serviceID = ""
        broken.scheme = "ftp"
        #expect(!broken.isUsable)
        #expect(broken.validationIssues == [.missingNodeID, .missingServiceID, .unsupportedScheme])

        var padded = binding
        padded.scheme = " HTTPS "
        #expect(padded.isUsable)
        #expect(padded.normalizedScheme == "https")
        #expect(padded.usesTLS)

        var cleartext = binding
        cleartext.scheme = "http"
        #expect(cleartext.isUsable)
        #expect(!cleartext.usesTLS)
    }

    @Test func certificateHostnameIsNormalized() {
        var value = binding
        value.originalHost = "HTTPS://Music.Example.com:443"
        #expect(value.tlsValidationHostname == "music.example.com")
        value.originalHost = "music.example.com."
        #expect(value.tlsValidationHostname == "music.example.com")
        value.originalHost = "   "
        #expect(value.tlsValidationHostname == nil)
        value.originalHost = nil
        #expect(value.tlsValidationHostname == nil)
    }

    @Test func displayFallsBackToIdentifiers() {
        #expect(binding.displayDescription == "Home NAS/Navidrome")
        var unnamed = binding
        unnamed.nodeName = " "
        unnamed.serviceName = ""
        #expect(unnamed.displayDescription == "node-1/navidrome")
    }

    @Test func scopeIdentityIgnoresDisplayNamesOnly() {
        var renamed = binding
        renamed.nodeName = "Attic"
        renamed.serviceName = "Music"
        #expect(renamed.scopeIdentity == binding.scopeIdentity)

        var upperScheme = binding
        upperScheme.scheme = "HTTPS"
        #expect(upperScheme.scopeIdentity == binding.scopeIdentity)

        var otherNode = binding
        otherNode.nodeID = "node-2"
        #expect(otherNode.scopeIdentity != binding.scopeIdentity)

        var otherService = binding
        otherService.serviceID = "jellyfin"
        #expect(otherService.scopeIdentity != binding.scopeIdentity)

        var otherCertificate = binding
        otherCertificate.originalHost = "nas.example.com"
        #expect(otherCertificate.scopeIdentity != binding.scopeIdentity)
    }
}
