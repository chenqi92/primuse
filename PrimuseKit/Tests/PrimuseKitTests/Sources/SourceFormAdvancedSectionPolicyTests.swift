import Testing
@testable import PrimuseKit

@Suite("Source form advanced section")
struct SourceFormAdvancedSectionPolicyTests {
    @Test("A new source with nothing advanced to set shows no advanced section")
    func newSourcesWithoutAdvancedRowsHideTheSection() {
        let types: [MusicSourceType] = [
            .smb, .ftp, .sftp, .nfs, .webdav, .openList, .s3, .upnp,
            .jellyfin, .navidrome, .audiobookshelf, .fnMusic, .infiniCloud, .baiduPan, .local,
        ]
        for type in types {
            #expect(!SourceFormAdvancedSectionPolicy.isVisible(
                for: type,
                usesVendorRemoteAccess: false,
                showsICloudSync: false
            ), "\(type.rawValue)")
        }
    }

    @Test("Sources that can remember this device keep the section when added")
    func twoFactorSourcesKeepTheSection() {
        for type in MusicSourceType.allCases where type.supports2FA {
            #expect(SourceFormAdvancedSectionPolicy.showsRememberDevice(for: type))
            #expect(SourceFormAdvancedSectionPolicy.isVisible(
                for: type,
                usesVendorRemoteAccess: false,
                showsICloudSync: false
            ), "\(type.rawValue)")
        }
        #expect(SourceFormAdvancedSectionPolicy.isVisible(
            for: .synology,
            usesVendorRemoteAccess: true,
            showsICloudSync: false
        ))
    }

    @Test("Editing a source that syncs through iCloud always shows the section")
    func iCloudSyncRowKeepsTheSection() {
        for type in MusicSourceType.allCases {
            for usesVendor in [false, true] {
                #expect(SourceFormAdvancedSectionPolicy.isVisible(
                    for: type,
                    usesVendorRemoteAccess: usesVendor,
                    showsICloudSync: true
                ), "\(type.rawValue)")
            }
        }
    }

    @Test("The section is visible exactly when one of its rows is")
    func visibilityFollowsTheRows() {
        for type in MusicSourceType.allCases {
            for usesVendor in [false, true] {
                let hasRow = SourceFormAdvancedSectionPolicy.showsServerBasePath(
                    for: type,
                    usesVendorRemoteAccess: usesVendor
                ) || SourceFormAdvancedSectionPolicy.showsRememberDevice(for: type)
                #expect(SourceFormAdvancedSectionPolicy.isVisible(
                    for: type,
                    usesVendorRemoteAccess: usesVendor,
                    showsICloudSync: false
                ) == hasRow, "\(type.rawValue)")
            }
        }
    }

    @Test("Paths written in the address never get a separate base path row")
    func basePathRowOnlyForServerLibrariesWithoutAddressPaths() {
        for type in MusicSourceType.allCases {
            let shows = SourceFormAdvancedSectionPolicy.showsServerBasePath(
                for: type,
                usesVendorRemoteAccess: false
            )
            if !type.isServerLibrary || type.supportsEndpointSpecificPath {
                #expect(!shows, "\(type.rawValue)")
            }
        }
        #expect(!SourceFormAdvancedSectionPolicy.showsServerBasePath(
            for: .fnMusic,
            usesVendorRemoteAccess: true
        ))
    }
}
