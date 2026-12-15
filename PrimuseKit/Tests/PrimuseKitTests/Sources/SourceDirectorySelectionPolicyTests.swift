import Testing
@testable import PrimuseKit

@Suite("Source directory selection")
struct SourceDirectorySelectionPolicyTests {
    @Test("Deleted folders remain removable alongside an unexpanded selection")
    func selectionsWithoutRows() {
        let saved = ["/Gone", "/Keep", "Missing/", "/Group/Nested", "/Gone/"]
        let unlisted = SourceDirectorySelectionPolicy.unlistedSelections(saved, listedPaths: ["Keep/", "/Group"])
        #expect(unlisted == ["/Gone", "Missing/", "/Group/Nested"])
        var draft = saved
        for path in unlisted.prefix(2) {
            draft = SourceDirectorySelectionPolicy.toggledSelection(draft, path: path)
        }
        #expect(draft == ["/Keep", "/Group/Nested"])
        #expect(SourceDirectorySelectionPolicy.unlistedSelections(draft, listedPaths: []) == draft)
    }

    @Test("An empty listing and opaque IDs never imply a deletion or a root scan")
    func unlistedIdentifiers() {
        let saved = ["id-A", "id-B"]
        #expect(SourceDirectorySelectionPolicy.unlistedSelections(saved, listedPaths: ["id-A2"]) == saved)
        let removed = saved.reduce(saved) { SourceDirectorySelectionPolicy.toggledSelection($0, path: $1) }
        #expect(SourceDirectorySelectionPolicy.normalizedSelections(removed, for: .oneDrive).isEmpty)
        #expect(SourceDirectorySelectionPolicy.unlistedSelections(["", "/"], listedPaths: []).isEmpty)
        #expect(SourceDirectorySelectionPolicy.unlistedSelections(["", "/"], listedPaths: [], currentPath: nil) == [""])
    }

    @Test("Creation continues only for directory-scoped sources")
    func creationDirectorySelectionPolicy() {
        let expected: Set<MusicSourceType> = [
            .synology, .qnap, .ugreen, .fnos,
            .webdav, .openList, .smb, .ftp, .sftp, .nfs, .upnp, .s3,
            .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox,
            .drime, .pan115, .pan123, .guangya, .pcloud, .infiniCloud,
        ]
        let actual = Set(MusicSourceType.allCases.filter(\.continuesToDirectorySelectionAfterCreation))

        #expect(actual == expected)
    }

    @Test("SMB and WebDAV creation waits for validated directory selection")
    func filesystemCreationWaitsForValidatedDirectorySelection() {
        #expect(SourceCreationPersistencePolicy.defersUntilValidatedDirectorySelection(for: .smb))
        #expect(SourceCreationPersistencePolicy.defersUntilValidatedDirectorySelection(for: .webdav))
        #expect(SourceCreationPersistencePolicy.defersUntilValidatedDirectorySelection(for: .openList))
        #expect(SourceDirectorySelectionPolicy.selectableRootPath(for: .openList, browserPath: "/") == "/")

        #expect(!SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: .smb,
            connectionValidated: false,
            selectedDirectories: ["/Music"]
        ))
        #expect(!SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: .smb,
            connectionValidated: true,
            selectedDirectories: []
        ))
        #expect(SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: .smb,
            connectionValidated: true,
            selectedDirectories: ["/Music"]
        ))
    }

    @Test("A new cloud drive stays a draft until it is signed in and has folders")
    func cloudDriveCreationWaitsForSignInAndFolders() {
        for type in MusicSourceType.allCases where type.requiresOAuth {
            #expect(SourceCreationPersistencePolicy.defersUntilValidatedDirectorySelection(for: type))
            #expect(!SourceCreationPersistencePolicy.canCommitDeferredCreation(
                for: type,
                connectionValidated: false,
                selectedDirectories: ["/Music"]
            ), "\(type.rawValue)")
            #expect(!SourceCreationPersistencePolicy.canCommitDeferredCreation(
                for: type,
                connectionValidated: true,
                selectedDirectories: []
            ), "\(type.rawValue)")
            #expect(SourceCreationPersistencePolicy.canCommitDeferredCreation(
                for: type,
                connectionValidated: true,
                selectedDirectories: ["/Music"]
            ), "\(type.rawValue)")
        }
        #expect(SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: .googleDrive,
            connectionValidated: true,
            selectedDirectories: [GoogleDrivePickerPolicy.authorizedFilesRootPath]
        ))
        #expect(SourceCreationPersistencePolicy.cancellationDisposition(
            wasPersistedBeforeFlow: false,
            wasCommittedDuringFlow: false
        ) == .discardUncommittedDraft)
    }

    @Test("Server libraries and Apple sources are still saved straight away")
    func nonDirectoryCreationIsNotDeferred() {
        for type: MusicSourceType in [.jellyfin, .navidrome, .plex, .audiobookshelf, .appleMusic, .local, .synologyAudioStation] {
            #expect(!SourceCreationPersistencePolicy.defersUntilValidatedDirectorySelection(for: type), "\(type.rawValue)")
        }
    }

    @Test("Cancelling the WebDAV HTTP risk prompt discards the new draft")
    func webDAVRiskPromptCancellationDiscardsDraft() {
        #expect(!SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: .webdav,
            connectionValidated: false,
            selectedDirectories: []
        ))
        #expect(SourceCreationPersistencePolicy.cancellationDisposition(
            wasPersistedBeforeFlow: false,
            wasCommittedDuringFlow: false
        ) == .discardUncommittedDraft)
    }

    @Test("Cancelling after WebDAV authentication failure discards the new draft")
    func webDAVAuthenticationFailureCancellationDiscardsDraft() {
        #expect(!SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: .webdav,
            connectionValidated: false,
            selectedDirectories: ["/Music"]
        ))
        #expect(SourceCreationPersistencePolicy.cancellationDisposition(
            wasPersistedBeforeFlow: false,
            wasCommittedDuringFlow: false
        ) == .discardUncommittedDraft)
    }

    @Test("Cancelling after SMB connection failure discards the new draft")
    func smbConnectionFailureCancellationDiscardsDraft() {
        #expect(!SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: .smb,
            connectionValidated: false,
            selectedDirectories: []
        ))
        #expect(SourceCreationPersistencePolicy.cancellationDisposition(
            wasPersistedBeforeFlow: false,
            wasCommittedDuringFlow: false
        ) == .discardUncommittedDraft)
    }

    @Test("A validated WebDAV source remains after successful save")
    func successfulWebDAVCreationRemainsPersisted() {
        #expect(SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: .webdav,
            connectionValidated: true,
            selectedDirectories: ["/"]
        ))
        #expect(SourceCreationPersistencePolicy.cancellationDisposition(
            wasPersistedBeforeFlow: false,
            wasCommittedDuringFlow: true
        ) == .preservePersistedSource)
    }

    @Test("Cancelling an existing WebDAV edit preserves the source")
    func existingWebDAVEditCancellationPreservesSource() {
        #expect(SourceCreationPersistencePolicy.cancellationDisposition(
            wasPersistedBeforeFlow: true,
            wasCommittedDuringFlow: false
        ) == .preservePersistedSource)
    }

    @Test("Cancelling an existing SMB edit preserves the source")
    func existingSMBEditCancellationPreservesSource() {
        #expect(SourceCreationPersistencePolicy.cancellationDisposition(
            wasPersistedBeforeFlow: true,
            wasCommittedDuringFlow: false
        ) == .preservePersistedSource)
    }

    @Test("S3 browser root maps to the bucket prefix")
    func mapsS3RootToEmptyPrefix() {
        #expect(SourceDirectorySelectionPolicy.connectorPath(
            for: .s3,
            browserPath: "/"
        ) == "")
        #expect(SourceDirectorySelectionPolicy.selectableRootPath(
            for: .s3,
            browserPath: "/"
        ) == "")
    }

    @Test("S3 child selections keep their object prefixes")
    func preservesS3ChildPaths() {
        let children = ["Music", "Albums/Live"]

        #expect(SourceDirectorySelectionPolicy.connectorPath(
            for: .s3,
            browserPath: "Music"
        ) == "Music")
        #expect(SourceDirectorySelectionPolicy.selectableRootPath(
            for: .s3,
            browserPath: "Music"
        ) == nil)
        #expect(SourceDirectorySelectionPolicy.normalizedSelections(
            children,
            for: .s3
        ) == children)
    }

    @Test("Selecting the S3 root removes redundant child scopes")
    func rootSelectionCoversChildren() {
        #expect(SourceDirectorySelectionPolicy.normalizedSelections(
            ["Music", ""],
            for: .s3
        ) == [""])
    }

    @Test("Drime root is a selectable scan scope")
    func selectsDrimeRoot() {
        #expect(SourceDirectorySelectionPolicy.connectorPath(
            for: .drime,
            browserPath: "/"
        ) == "/")
        #expect(SourceDirectorySelectionPolicy.selectableRootPath(
            for: .drime,
            browserPath: "/"
        ) == "/")
        #expect(SourceDirectorySelectionPolicy.normalizedSelections(
            ["4815", "/"],
            for: .drime
        ) == ["/"])
    }

    @Test("WebDAV root is selectable when files are mounted without subdirectories")
    func selectsWebDAVRoot() {
        #expect(SourceDirectorySelectionPolicy.connectorPath(
            for: .webdav,
            browserPath: "/"
        ) == "/")
        #expect(SourceDirectorySelectionPolicy.selectableRootPath(
            for: .webdav,
            browserPath: "/"
        ) == "/")
        #expect(SourceDirectorySelectionPolicy.normalizedSelections(
            ["/Albums", "/"],
            for: .webdav
        ) == ["/"])
    }

    @Test("SMB share root is selectable and covers child scopes")
    func selectsSMBRoot() {
        #expect(SourceDirectorySelectionPolicy.selectableCurrentPath(
            for: .smb,
            browserPath: "/"
        ) == "/")
        #expect(SourceDirectorySelectionPolicy.normalizedSelections(
            ["/Albums", "/"],
            for: .smb
        ) == ["/"])
    }

    @Test("Empty and file-only SMB leaf directories remain selectable")
    func selectsSMBLeafDirectoriesWithoutChildren() {
        let emptyDirectory = SourceDirectorySelectionPolicy.browserPresentation(
            for: .smb,
            browserPath: "/Music/Empty",
            itemDirectoryFlags: []
        )
        let fileOnlyDirectory = SourceDirectorySelectionPolicy.browserPresentation(
            for: .smb,
            browserPath: "/Music/Leaf",
            itemDirectoryFlags: [false, false]
        )

        #expect(emptyDirectory.selectableCurrentPath == "/Music/Empty")
        #expect(emptyDirectory.showsNoSubdirectories)
        #expect(fileOnlyDirectory.selectableCurrentPath == "/Music/Leaf")
        #expect(fileOnlyDirectory.showsNoSubdirectories)
    }

    @Test("Directories with children remain selectable for SMB and WebDAV")
    func selectsCurrentDirectoryAlongsideChildren() {
        let smbDirectory = SourceDirectorySelectionPolicy.browserPresentation(
            for: .smb,
            browserPath: "/Music",
            itemDirectoryFlags: [false, true]
        )
        let webDAVDirectory = SourceDirectorySelectionPolicy.browserPresentation(
            for: .webdav,
            browserPath: "/Library",
            itemDirectoryFlags: [true]
        )

        #expect(smbDirectory.selectableCurrentPath == "/Music")
        #expect(!smbDirectory.showsNoSubdirectories)
        #expect(webDAVDirectory.selectableCurrentPath == "/Library")
        #expect(!webDAVDirectory.showsNoSubdirectories)
    }

    @Test("Adjacent filesystem browsers preserve child path semantics")
    func preservesAdjacentFilesystemChildPaths() {
        #expect(SourceDirectorySelectionPolicy.selectableCurrentPath(
            for: .ftp,
            browserPath: "/Audio/Leaf"
        ) == "/Audio/Leaf")
        #expect(SourceDirectorySelectionPolicy.selectableCurrentPath(
            for: .sftp,
            browserPath: "/Archive"
        ) == "/Archive")
    }

    @Test("Directory navigation updates the current path and breadcrumb hierarchy")
    func navigatesNestedDirectories() {
        var state = DirectoryBrowserNavigationState(rootTitle: "Shared Folders")

        let enteredNested = state.enterDirectory(path: "/Nested", title: "Nested")
        let enteredDeep = state.enterDirectory(path: "/Nested/Deep", title: "Deep")

        #expect(enteredNested)
        #expect(enteredDeep)
        #expect(state.currentPath == "/Nested/Deep")
        #expect(state.segments.map(\.path) == ["/", "/Nested", "/Nested/Deep"])
    }

    @Test("Breadcrumb navigation returns through multiple directory levels")
    func returnsThroughBreadcrumbs() {
        var state = DirectoryBrowserNavigationState(rootTitle: "Shared Folders")
        state.enterDirectory(path: "/Nested", title: "Nested")
        state.enterDirectory(path: "/Nested/Deep", title: "Deep")

        let returnedToNested = state.navigateToBreadcrumb(at: 1)

        #expect(returnedToNested)
        #expect(state.currentPath == "/Nested")
        #expect(state.segments.map(\.title) == ["Shared Folders", "Nested"])
        let returnedToRoot = state.navigateToBreadcrumb(at: 0)

        #expect(returnedToRoot)
        #expect(state.currentPath == "/")
    }

    @Test("Current directory actions do not start duplicate requests")
    func ignoresRepeatedNavigation() {
        var state = DirectoryBrowserNavigationState(rootTitle: "Shared Folders")
        let rootRequest = state.beginRequest()

        let repeatedEntry = state.enterDirectory(path: "/", title: "Shared Folders")
        let repeatedBreadcrumb = state.navigateToBreadcrumb(at: 0)

        #expect(!repeatedEntry)
        #expect(!repeatedBreadcrumb)
        #expect(state.requestGeneration == rootRequest.generation)
        #expect(state.accepts(rootRequest))
    }

    @Test("Late directory responses cannot replace the latest navigation")
    func rejectsStaleDirectoryResponses() {
        var state = DirectoryBrowserNavigationState(rootTitle: "Shared Folders")
        let oldRootRequest = state.beginRequest()
        state.enterDirectory(path: "/Nested", title: "Nested")
        let childRequest = state.beginRequest()
        state.navigateToBreadcrumb(at: 0)
        let latestRootRequest = state.beginRequest()

        #expect(!state.accepts(oldRootRequest))
        #expect(!state.accepts(childRequest))
        #expect(state.accepts(latestRootRequest))
    }

    @Test("Selection toggles without changing directory navigation")
    func selectionDoesNotNavigate() {
        let state = DirectoryBrowserNavigationState(rootTitle: "Shared Folders")
        let selected = SourceDirectorySelectionPolicy.toggledSelection([], path: "/Nested")

        #expect(selected == ["/Nested"])
        #expect(state.currentPath == "/")
        #expect(state.segments.count == 1)
        #expect(state.requestGeneration == 0)
    }

    @Test("Other protocols keep root and selected paths unchanged")
    func preservesOtherProtocols() {
        let selected = ["/Music", "/Archive"]

        #expect(SourceDirectorySelectionPolicy.connectorPath(
            for: .smb,
            browserPath: "/"
        ) == "/")
        #expect(SourceDirectorySelectionPolicy.selectableRootPath(
            for: .smb,
            browserPath: "/"
        ) == "/")
        #expect(SourceDirectorySelectionPolicy.normalizedSelections(
            selected,
            for: .smb
        ) == selected)
    }

    @Test("S3 root selection persists with its region")
    func persistsS3RootSelection() {
        let regionConfig = MusicSource.encodeS3Region("us-east-1", into: nil)
        let encoded = MusicSource.encodeScannedDirectories(
            [""],
            into: regionConfig,
            type: .s3
        )

        #expect(MusicSource.decodeScannedDirectories(encoded, type: .s3) == [""])
        let source = MusicSource(name: "MinIO", type: .s3, extraConfig: encoded)
        #expect(source.s3Region == "us-east-1")
    }

    @Test("S3 folders saved with Backblaze indentation are repaired")
    func repairsIndentedS3DirectoryPrefixes() {
        let encoded = MusicSource.encodeScannedDirectories(
            ["2 live Crew/\n    ", "TEST/\n    ", "TEST/", "Live /", "", "Odd name "],
            into: MusicSource.encodeS3Region("eu-central-003", into: nil),
            type: .s3
        )

        #expect(MusicSource.decodeScannedDirectories(encoded, type: .s3) == [
            "2 live Crew/", "TEST/", "Live /", "", "Odd name ",
        ])
        #expect(MusicSource.decodeScannedDirectories(
            MusicSource.encodeScannedDirectories(["/Music/\n "], into: nil, type: .webdav),
            type: .webdav
        ) == ["/Music/\n "])
    }

    @Test("selectionsEqual ignores ordering, trailing slashes, and parent-covered duplicates")
    func selectionsEqualNormalizesEquivalents() {
        #expect(SourceDirectorySelectionPolicy.selectionsEqual(
            ["/15.音频"],
            ["/15.音频/"],
            for: .baiduPan
        ))
        #expect(SourceDirectorySelectionPolicy.selectionsEqual(
            ["/A", "/B"],
            ["/B", "/A"],
            for: .baiduPan
        ))
        #expect(SourceDirectorySelectionPolicy.selectionsEqual(
            ["/15.音频"],
            ["/15.音频", "/15.音频/故宫"],
            for: .baiduPan
        ))
        #expect(!SourceDirectorySelectionPolicy.selectionsEqual(
            ["/15.音频"],
            [],
            for: .baiduPan
        ))
        #expect(!SourceDirectorySelectionPolicy.selectionsEqual(
            ["/A"],
            ["/B"],
            for: .baiduPan
        ))
    }
}
