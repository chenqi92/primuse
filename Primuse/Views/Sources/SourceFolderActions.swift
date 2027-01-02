import SwiftUI
import PrimuseKit

// MARK: - 执行

/// 文件页上对一个目录的改名与删除。先动音乐源上的目录,再让曲库、扫描索引、播放队列、
/// 本机缓存跟上:改名后歌曲 ID 不变(播放记录、歌单都还在),删除后这些歌从曲库移除。
@MainActor
struct SourceFolderOperations {
    let sourceManager: SourceManager
    let scanService: ScanService
    let library: MusicLibrary
    let sourcesStore: SourcesStore
    let player: AudioPlayerService

    /// 改名,返回新路径。
    func rename(folder path: String, in source: MusicSource, to rawName: String) async throws -> String {
        guard let name = SourceFolderRelocationPolicy.validatedFolderName(rawName) else {
            throw SourceFolderMutationError.invalidName
        }
        guard !SourceFolderRelocationPolicy.touchesScanRoots(
            path, selections: source.scannedDirectories, sourceType: source.type
        ) else {
            throw SourceFolderMutationError.containsScanRoots
        }
        let newPath = SourceFolderRelocationPolicy.siblingPath(of: path, named: name)
        guard SourceFolderRelocationPolicy.relocatedPath(newPath, from: path, to: path) == nil else {
            return path
        }
        return try await relocate(folder: path, to: newPath, in: source) { connector in
            try await connector.renameDirectory(at: path, to: newPath)
        }
    }

    /// 把目录挪进 `destination`(名字不变),返回新路径。
    func move(folder path: String, in source: MusicSource, into destination: String) async throws -> String {
        let destination = try await moveDestination(destination, in: source)
        guard SourceFileMovePlan.canMoveFolder(path, into: destination) else {
            throw SourceFolderMutationError.invalidDestination
        }
        guard !SourceFolderRelocationPolicy.touchesScanRoots(
            path, selections: source.scannedDirectories, sourceType: source.type
        ) else {
            throw SourceFolderMutationError.containsScanRoots
        }
        let name = (path.hasSuffix("/") ? String(path.dropLast()) : path) as NSString
        let newPath = SourceFolderRelocationPolicy.siblingPath(
            of: (destination as NSString).appendingPathComponent("_"), named: name.lastPathComponent
        )
        return try await relocate(folder: path, to: newPath, in: source) { connector in
            try await connector.moveItem(at: path, to: newPath, isDirectory: true)
        }
    }

    /// 改名、移动共用:动音乐源上的目录,再让曲库、扫描索引、播放队列、目录标签跟上。
    private func relocate(
        folder path: String,
        to newPath: String,
        in source: MusicSource,
        perform: (any MusicSourceConnector) async throws -> Void
    ) async throws -> String {
        guard !SourceWriteProtectionPolicy.isBlocked(source) else { throw SourceFileMutationError.readOnly }
        let connector = sourceManager.connector(for: source)
        guard await connector.canMutateDirectories() else { throw SourceFolderMutationError.unsupported }
        // 曲库此刻改不了行就先不动音乐源:那边改好了、这边的歌还记着旧路径,就都放不出来了。
        guard library.canRelocateFolders else { throw SourceFolderActionHoldError.libraryNotReady }

        // 正在放的就在这个目录里:先停在原处,改完接着放新路径上的同一首。
        var resumePlayback: ((Song) -> Void)?
        var playing: Song?
        if let current = player.currentSong, current.sourceID == source.id,
           SourceFolderRelocationPolicy.relocatedPath(current.filePath, from: path, to: newPath) != nil {
            do {
                resumePlayback = try player.prepareForSourceFileRename(current)
            } catch {
                throw SourceFolderMutationError.playbackBusy
            }
            playing = current
        }

        do {
            try await scanService.prepareForFileRename(sourceID: source.id)
            try await perform(connector)
        } catch {
            if let playing { resumePlayback?(playing) }
            throw error
        }
        plog("📁 Folder relocated on source=\(source.id.prefix(8))…")
        let moved: [Song]
        do {
            moved = try await scanService.recordFolderRelocation(
                sourceID: source.id, from: path, to: newPath, in: library
            )
        } catch {
            // 音乐源上已经改好了,曲库没跟上:下次扫描会按新路径重新认。
            plog("⚠️ Folder relocation not recorded: \(error.localizedDescription)")
            if let playing { resumePlayback?(playing) }
            throw error
        }
        player.applySourceFolderRelocation(moved)
        if let playing {
            resumePlayback?(moved.first { $0.id == playing.id } ?? playing)
        }
        SpokenWordStore.shared.relocateFolderTags(sourceID: source.id, from: path, to: newPath)
        return newPath
    }

    /// 把一个文件(连同同名的歌词、封面)挪进 `destination`,返回它的新路径。
    /// `songs` 是这个文件在曲库里的歌;一个文件好几首(CUE 整轨)的不挪。
    func move(
        file path: String, songs: [Song], in source: MusicSource, into destination: String
    ) async throws -> String {
        guard !SourceWriteProtectionPolicy.isBlocked(source) else { throw SourceFileMutationError.readOnly }
        let destination = try await moveDestination(destination, in: source)
        let connector = sourceManager.connector(for: source)
        guard await connector.canMutateDirectories() else { throw SourceFolderMutationError.unsupported }
        guard library.lookupOutsideTheModel != nil else { throw SourceFolderActionHoldError.libraryNotReady }
        guard songs.count <= 1, songs.first?.isCueTrack != true else { throw SourceFolderMutationError.cueAudioMove }
        let parent = (path as NSString).deletingLastPathComponent
        guard SourceDirectorySelectionPolicy.isSamePath(parent.isEmpty ? "/" : parent, destination) == false else {
            throw SourceFolderMutationError.invalidDestination
        }
        func listing(_ directory: String) async throws -> [RemoteFileItem] {
            try await connector.listFiles(at: SourceDirectorySelectionPolicy.connectorPath(
                for: source.type, browserPath: directory.isEmpty ? "/" : directory
            ))
        }
        let sourceEntries = try await listing(parent).map {
            SourceFileBrowserPolicy.Entry(name: $0.name, path: $0.path, isDirectory: $0.isDirectory,
                                          size: $0.size, modifiedDate: $0.modifiedDate)
        }
        var cueReferences: [String: [String]] = [:]
        for entry in sourceEntries where !entry.isDirectory && (entry.name as NSString).pathExtension.lowercased() == "cue" {
            guard entry.size <= CueSheetScanCache.maximumSheetBytes else { throw SourceFolderMutationError.cueAudioMove }
            let length = entry.size > 0 ? entry.size : Int64(CueSheetScanCache.maximumSheetBytes)
            let data = try await connector.fetchMetadataRange(path: entry.path, offset: 0, length: length)
            guard data.count < length || entry.size == length,
                  entry.size <= 0 || Int64(data.count) == entry.size else { throw SourceFolderMutationError.cueAudioMove }
            cueReferences[entry.path] = CueSheetParser.referencedFileNames(data: data)
        }
        let moves: [SourceFileMovePlan.Move]
        do {
            moves = try SourceFileMovePlan.moves(
                audioPath: path,
                sourceEntries: sourceEntries,
                destinationDirectory: destination,
                destinationNames: try await listing(destination).map(\.name),
                cueReferences: cueReferences, sourceType: source.type
            )
        } catch SourceFileMovePlan.Failure.collision {
            throw SourceFolderMutationError.destinationExists
        } catch SourceFileMovePlan.Failure.cue {
            throw SourceFolderMutationError.cueAudioMove
        } catch SourceFileMovePlan.Failure.missingFile {
            throw SourceError.fileNotFound(path)
        }

        var resumePlayback: ((Song) -> Void)?
        var playing: Song?
        if let song = songs.first, player.currentSong?.id == song.id {
            do {
                resumePlayback = try player.prepareForSourceFileRename(song)
            } catch {
                throw SourceFolderMutationError.playbackBusy
            }
            playing = song
        }
        // Transfer sidecars first. The audio's old path stays playable if a companion can't be transferred.
        let audio = moves[0]
        let newPath = audio.to
        var completed: [SourceFileMovePlan.Move] = []
        var inFlight: SourceFileMovePlan.Move?
        func songLocation(after steps: [SourceFileMovePlan.Move]) -> Song? {
            guard var relocated = songs.first else { return nil }
            let paths = Dictionary(steps.map { ($0.from, $0.to) }, uniquingKeysWith: { first, _ in first })
            relocated.filePath = paths[path] ?? path
            relocated.lyricsFileName = relocated.lyricsFileName.map { paths[$0] ?? $0 }
            relocated.coverArtFileName = relocated.coverArtFileName.map { paths[$0] ?? $0 }
            relocated.mvPath = relocated.mvPath.map { paths[$0] ?? $0 }
            return relocated
        }
        let updated = songLocation(after: moves)
        do {
            try await scanService.prepareForFileRename(sourceID: source.id)
            for step in Array(moves.dropFirst()) + [audio] {
                try Task.checkCancellation()
                inFlight = step
                if step.keepsOriginal {
                    try await connector.copyFileWithoutReplacing(at: step.from, to: step.to)
                } else {
                    try await connector.moveItem(at: step.from, to: step.to, isDirectory: false)
                }
                completed.append(step)
                inFlight = nil
            }
            if let original = songs.first, let updated {
                try await scanService.recordMetadataFileReplacement(original: original, updated: updated, in: library)
                player.applySourceFolderRelocation([updated])
            }
        } catch {
            let applied = completed
            let unconfirmed = inFlight
            // A cancellation of the original transfer must not cancel its rollback.
            let remaining = await Task {
                var rollback = applied
                // A lost MOVE reply can arrive after the server has already renamed the file.
                if let step = unconfirmed, !step.keepsOriginal,
                   let original = sourceEntries.first(where: { $0.path.utf8.elementsEqual(step.from.utf8) }),
                   let mtime = original.modifiedDate,
                   let sourceListing = try? await listing(parent),
                   !sourceListing.contains(where: { $0.path.utf8.elementsEqual(step.from.utf8) }),
                   let target = try? await listing(destination).first(where: { $0.path.utf8.elementsEqual(step.to.utf8) }),
                   target.size == original.size, target.modifiedDate == mtime {
                    rollback.append(step)
                }
                var leftOnTarget: [SourceFileMovePlan.Move] = []
                for step in rollback.reversed() {
                    do {
                        if step.keepsOriginal {
                            try await connector.deleteFile(at: step.to)
                        } else {
                            try await connector.moveItem(at: step.to, to: step.from, isDirectory: false)
                        }
                    } catch {
                        // The reverse MOVE can also succeed without its acknowledgement.
                        if !step.keepsOriginal,
                           let originals = try? await listing(parent), originals.contains(where: { $0.path.utf8.elementsEqual(step.from.utf8) }),
                           let targets = try? await listing(destination), !targets.contains(where: { $0.path.utf8.elementsEqual(step.to.utf8) }) {
                            continue
                        }
                        leftOnTarget.append(step)
                        plog("⚠️ File move rollback failed: \(error.localizedDescription)")
                    }
                }
                return leftOnTarget
            }.value
            // Shared sidecars always still exist in the old folder. Only point the song at their
            // copy if its audio also remains in the destination.
            let audibleMoves = remaining.contains(audio) ? remaining : remaining.filter { !$0.keepsOriginal }
            if let original = songs.first, let recovered = songLocation(after: audibleMoves) {
                let stored = library.storedSong(id: original.id) ?? original
                try? await scanService.recordMetadataFileReplacement(original: stored, updated: recovered, in: library)
                player.applySourceFolderRelocation([recovered])
                if playing != nil { resumePlayback?(recovered) }
            }
            throw error
        }
        if let playing, let updated { resumePlayback?(playing.id == updated.id ? updated : playing) }
        plog("📁 File moved source=\(source.id.prefix(8))… with \(moves.count - 1) sidecar(s)")
        return newPath
    }

    private func moveDestination(_ path: String, in source: MusicSource) async throws -> String {
        guard path.isEmpty || path == "/" else { return path }
        return try await sourceManager.connector(for: source).fileMutationRootPath() ?? "/"
    }

    /// 删除整个目录,返回从曲库移除了几首。
    func delete(folder path: String, in source: MusicSource) async throws -> Int {
        guard !SourceWriteProtectionPolicy.isBlocked(source) else { throw SourceFileMutationError.readOnly }
        let connector = sourceManager.connector(for: source)
        guard await connector.canMutateDirectories() else { throw SourceFolderMutationError.unsupported }
        // 读不出里面有哪些歌就不删:文件没了,这些歌却还留在曲库里。
        let songs = try await catalogSongs(under: path, in: source)
        if let current = player.currentSong, songs.contains(where: { $0.id == current.id }) {
            await player.next()
        }
        try await scanService.prepareForFileRename(sourceID: source.id)
        try await connector.deleteDirectory(at: path)
        plog("📁 Folder deleted source=\(source.id.prefix(8))… songs=\(songs.count)")
        if !songs.isEmpty {
            let remaining = library.deleteSongs(songs, sourceFileDeleted: true)
            for (sourceID, count) in remaining {
                sourcesStore.updateLocal(sourceID) { $0.songCount = count }
            }
        }
        // 删的就是扫描目录(或者里面有):从勾选里拿掉,免得下次扫描找不到它。
        if let current = sourcesStore.source(id: source.id) {
            let selections = current.scannedDirectories
            let kept = selections.filter { !SourceDirectorySelectionPolicy.covers(path, $0, for: current.type) }
            if kept.count != selections.count {
                sourcesStore.update(current.id) {
                    $0.extraConfig = MusicSource.encodeScannedDirectories(kept, into: $0.extraConfig, type: $0.type)
                }
            }
        }
        return songs.count
    }

    /// 删除前给用户看的影响。曲库此刻读不了时抛错,不给一份「0 首」。
    func deletionImpact(folder path: String, in source: MusicSource) async throws -> SourceFolderDeletionImpact {
        let songs = try await catalogSongs(under: path, in: source)
        let ids = Set(songs.map(\.id))
        let offline = songs.filter {
            sourceManager.offlineAudioSnapshotEntry(for: $0).state == .pinned
        }.count
        let playlists = ids.isEmpty ? 0 : library.playlists.filter { playlist in
            !playlist.isDeleted && library.songIDs(forPlaylist: playlist.id).contains(where: ids.contains)
        }.count
        return SourceFolderDeletionImpact(
            songCount: songs.count,
            offlineCount: offline,
            playlistCount: playlists,
            isScanRoot: SourceFolderRelocationPolicy.touchesScanRoots(
                path, selections: source.scannedDirectories, sourceType: source.type
            )
        )
    }

    /// 删掉一个页面上看着没入库的文件。曲库里确实没有才直接删;其实有歌(页面打开时没读到)就不动文件、把歌交回,
    /// 由调用方按入库的歌删,曲库条目跟着走;曲库此刻读不了时抛 `libraryNotReady`,文件不动。
    func deleteUnlisted(file path: String, in source: MusicSource) async throws -> [Song] {
        guard !SourceWriteProtectionPolicy.isBlocked(source) else { throw SourceFileMutationError.readOnly }
        let songs = try await catalogSongs(atFile: path, in: source)
        if songs.isEmpty { try await sourceManager.connector(for: source).deleteFile(at: path) }
        return songs
    }

    /// 一个文件在曲库里的歌,CUE 整轨有好几首。空数组只表示它没入库,读不了时抛 `libraryNotReady`。
    func catalogSongs(atFile path: String, in source: MusicSource) async throws -> [Song] {
        guard let lookup = library.lookupOutsideTheModel else { throw SourceFolderActionHoldError.libraryNotReady }
        let sourceID = source.id
        let found: [Song]?
        do {
            found = try await Task.detached(priority: .userInitiated) {
                try lookup.identityCandidates(titles: [], paths: [path])?.songs.filter { $0.sourceID == sourceID }
            }.value
        } catch {
            plog("⚠️ Songs of a file could not be read source=\(sourceID.prefix(8))…: \(error.localizedDescription)")
            throw SourceFolderActionHoldError.libraryNotReady
        }
        guard let found else { throw SourceFolderActionHoldError.libraryNotReady }
        let tracks = zip(library.admittingStoredSongs(found), found).map { $0 ?? $1 }
        guard tracks.allSatisfy({ $0.sourceID == sourceID && $0.filePath.utf8.elementsEqual(path.utf8) }) else {
            throw SourceFolderActionHoldError.libraryNotReady
        }
        return tracks
    }

    /// 这个目录下的歌。整个源走一遍,在主线程外做;排队还没写进目录的改动算在内,不用等写完。
    /// 空数组只表示里面确实没有歌;曲库此刻读不了、读到一半出错都抛 `libraryNotReady`,调用方接着要拿它删东西。
    func catalogSongs(under path: String, in source: MusicSource) async throws -> [Song] {
        guard let lookup = library.lookupOutsideTheModel else { throw SourceFolderActionHoldError.libraryNotReady }
        let sourceID = source.id
        let found: [Song]
        do {
            found = try await Task.detached(priority: .userInitiated) { () throws -> [Song] in
                var matched: [Song] = []
                try lookup.forEachSong(inSourceID: sourceID) { song in
                    if SourceFolderRelocationPolicy.relocatedPath(song.filePath, from: path, to: path) != nil {
                        matched.append(song)
                    }
                }
                return matched
            }.value
        } catch {
            plog("⚠️ Folder songs could not be read source=\(sourceID.prefix(8))…: \(error.localizedDescription)")
            throw SourceFolderActionHoldError.libraryNotReady
        }
        return zip(library.admittingStoredSongs(found), found).map { $0 ?? $1 }
    }
}

struct SourceFolderDeletionImpact: Equatable {
    var songCount: Int
    var offlineCount: Int
    var playlistCount: Int
    var isScanRoot: Bool
}

extension AudioPlayerService {
    /// 目录改名后,队列里这个目录的歌换成新路径;正在放的那首由改名前后的暂停与续播处理。
    func applySourceFolderRelocation(_ relocated: [Song]) {
        guard !relocated.isEmpty else { return }
        let byID = Dictionary(relocated.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in queueEntries.indices {
            guard let updated = byID[queueEntries[index].song.id] else { continue }
            queueEntries[index].song.filePath = updated.filePath
            queueEntries[index].song.lyricsFileName = updated.lyricsFileName
            queueEntries[index].song.coverArtFileName = updated.coverArtFileName
            queueEntries[index].song.mvPath = updated.mvPath
            queueEntries[index].song.cueSheetPath = updated.cueSheetPath
        }
    }
}

@MainActor
enum SourceFolderActionHold {
    static func run<T>(_ library: MusicLibrary, _ body: () async throws -> T) async throws -> T {
        if let host = library.catalogHost, await !host.catchUpWithQueuedWrites() {
            throw SourceFolderActionHoldError.libraryNotReady
        }
        guard library.isUsable else { throw SourceFolderActionHoldError.libraryNotReady }
        return try await body()
    }
}

enum SourceFolderActionHoldError: LocalizedError {
    case libraryNotReady

    var errorDescription: String? { String(localized: "Primuse is still loading your library. Try again in a moment.") }
}

// MARK: - 界面

enum SourceFolderAction: Equatable {
    case rename(SourceFolderLocation)
    case move(SourceFolderLocation)
    case delete(SourceFolderLocation)
}

/// 文件页上目录的改名框、删除确认,以及做完之后的提示。
struct SourceFolderActionsModifier: ViewModifier {
    let source: MusicSource
    @Binding var action: SourceFolderAction?
    /// 做完了:页面重新列目录、重建入库索引,并说一句结果。
    let onFinished: (String) -> Void

    @Environment(SourceManager.self) private var sourceManager
    @Environment(ScanService.self) private var scanService
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(AudioPlayerService.self) private var player

    @State private var renameTarget: SourceFolderLocation?
    @State private var renameText = ""
    @State private var deleteTarget: SourceFolderLocation?
    @State private var moveTarget: SourceFolderLocation?
    @State private var errorMessage: String?

    private var operations: SourceFolderOperations {
        SourceFolderOperations(
            sourceManager: sourceManager,
            scanService: scanService,
            library: library,
            sourcesStore: sourcesStore,
            player: player
        )
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: action) { _, newValue in
                guard let newValue else { return }
                switch newValue {
                case .rename(let folder):
                    renameText = folder.title
                    renameTarget = folder
                case .move(let folder):
                    moveTarget = folder
                case .delete(let folder):
                    deleteTarget = folder
                }
                action = nil
            }
            .alert(
                "source_folder_rename_title",
                isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
            ) {
                TextField("source_file_rename_placeholder", text: $renameText)
                Button("cancel", role: .cancel) { renameTarget = nil }
                Button("playlist_rename") { rename() }
                    .disabled(SourceFolderRelocationPolicy.validatedFolderName(renameText) == nil)
            } message: {
                Text("source_folder_rename_message")
            }
            .sheet(item: $deleteTarget) { folder in
                SourceFolderDeleteSheet(
                    source: source,
                    folder: folder,
                    impact: { try await operations.deletionImpact(folder: folder.path, in: currentSource) },
                    perform: {
                        try await SourceFolderActionHold.run(library) {
                            try await operations.delete(folder: folder.path, in: currentSource)
                        }
                    },
                    onDeleted: {
                        onFinished(String(format: String(localized: "source_file_deleted_format"), folder.title))
                    }
                )
            }
            .sheet(item: $moveTarget) { folder in
                SourceFolderPickerSheet(
                    source: currentSource,
                    itemName: folder.title,
                    canPick: { SourceFileMovePlan.canMoveFolder(folder.path, into: $0.path) },
                    onPick: { destination in move(folder, into: destination) }
                )
            }
            .alert(
                "source_file_action_failed",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("ok", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
    }

    private func move(_ folder: SourceFolderLocation, into destination: SourceFolderLocation) {
        moveTarget = nil
        Task { @MainActor in
            do {
                _ = try await SourceFolderActionHold.run(library) {
                    try await operations.move(folder: folder.path, in: currentSource, into: destination.path)
                }
                onFinished(String(format: String(localized: "source_moved_format"), destination.title))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private var currentSource: MusicSource {
        sourcesStore.source(id: source.id) ?? source
    }

    private func rename() {
        guard let folder = renameTarget else { return }
        let name = renameText
        renameTarget = nil
        Task { @MainActor in
            do {
                _ = try await SourceFolderActionHold.run(library) {
                    try await operations.rename(folder: folder.path, in: currentSource, to: name)
                }
                onFinished(String(localized: "source_folder_renamed"))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

extension View {
    func sourceFolderActions(
        source: MusicSource,
        action: Binding<SourceFolderAction?>,
        onFinished: @escaping (String) -> Void
    ) -> some View {
        modifier(SourceFolderActionsModifier(source: source, action: action, onFinished: onFinished))
    }
}

/// 删除目录前的确认页:列出会发生什么,再要求把文件夹名照着输一遍。
private struct SourceFolderDeleteSheet: View {
    let source: MusicSource
    let folder: SourceFolderLocation
    /// 页面出来之后算一次,算好才能删(输文件夹名时不再每个字重算)。曲库读不了时说明原因、可以重试,算出来之前删不了。
    let impact: () async throws -> SourceFolderDeletionImpact
    let perform: () async throws -> Int
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var typedName = ""
    @State private var isDeleting = false
    @State private var errorMessage: String?
    @State private var foundImpact: SourceFolderDeletionImpact?
    @State private var impactError: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "trash")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.red)
                            .frame(width: 56, height: 56)
                            .background(Color.red.opacity(0.12), in: Circle())
                            .accessibilityHidden(true)
                        Text(String(format: String(localized: "source_folder_delete_title_format"), folder.title))
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text(String(format: String(localized: "source_folder_delete_message_format"), source.name))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .listRowSeparator(.hidden)

                Section {
                    SourceFolderImpactRows(impact: foundImpact, error: impactError) {
                        Task { await loadImpact() }
                    }
                }

                Section {
                    TextField(folder.title, text: $typedName)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                } header: {
                    Text(String(format: String(localized: "source_folder_delete_prompt_format"), folder.title))
                        .textCase(nil)
                } footer: {
                    if let errorMessage {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }

                Section {
                    Button(role: .destructive) {
                        delete()
                    } label: {
                        HStack {
                            Spacer()
                            if isDeleting {
                                ProgressView()
                            } else {
                                Text("source_folder_delete_action").fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(!canDelete)
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                        .disabled(isDeleting)
                }
            }
        }
        .interactiveDismissDisabled(isDeleting)
        .task { await loadImpact() }
    }

    private func loadImpact() async {
        impactError = nil
        do {
            foundImpact = try await impact()
        } catch {
            impactError = error.localizedDescription
        }
    }

    private var canDelete: Bool {
        !isDeleting && foundImpact != nil && typedName.trimmingCharacters(in: .whitespacesAndNewlines) == folder.title
    }

    private func delete() {
        guard canDelete else { return }
        isDeleting = true
        errorMessage = nil
        Task { @MainActor in
            do {
                _ = try await perform()
                onDeleted()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isDeleting = false
            }
        }
    }
}

private struct SourceFolderImpactRows: View {
    /// nil:还在算,或者没算出来(`error` 说原因)。
    let impact: SourceFolderDeletionImpact?
    let error: String?
    let retry: () -> Void

    var body: some View {
        if let impact {
            SourceFolderImpactRow(
                systemImage: "music.note.list",
                text: String(format: String(localized: "source_folder_delete_impact_songs_format"), impact.songCount)
            )
            if impact.offlineCount > 0 {
                SourceFolderImpactRow(
                    systemImage: "arrow.down.circle",
                    text: String(format: String(localized: "source_folder_delete_impact_offline_format"), impact.offlineCount)
                )
            }
            if impact.playlistCount > 0 {
                SourceFolderImpactRow(
                    systemImage: "text.badge.minus",
                    text: String(format: String(localized: "source_folder_delete_impact_playlists_format"), impact.playlistCount)
                )
            }
            if impact.isScanRoot {
                SourceFolderImpactRow(
                    systemImage: "scope",
                    text: String(localized: "source_folder_delete_impact_scan_root")
                )
            }
        } else if let error {
            SourceFolderImpactRow(systemImage: "exclamationmark.triangle", text: error)
            Button("retry", action: retry)
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }
}

private struct SourceFolderImpactRow: View {
    let systemImage: String
    let text: String

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(.secondary)
        }
    }
}

// MARK: - 选目标文件夹

/// 移动时选目标:从源的根一层层点进去,在想要的那一层点「移到这里」。
struct SourceFolderPickerSheet: View {
    let source: MusicSource
    let itemName: String
    let canPick: (SourceFolderLocation) -> Bool
    let onPick: (SourceFolderLocation) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SourceFolderPickerPage(
                source: source,
                location: .root(for: source),
                itemName: itemName,
                canPick: canPick,
                onPick: { destination in
                    dismiss()
                    onPick(destination)
                }
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 560)
        #endif
    }
}

private struct SourceFolderPickerPage: View {
    let source: MusicSource
    let location: SourceFolderLocation
    let itemName: String
    let canPick: (SourceFolderLocation) -> Bool
    let onPick: (SourceFolderLocation) -> Void

    @Environment(SourceManager.self) private var sourceManager
    @State private var folders: [SourceFileBrowserPolicy.Entry]?
    @State private var loadError: String?
    @State private var opened: SourceFolderLocation?

    var body: some View {
        let scope = SourceFolderScope.resolve(path: location.path, ancestors: location.ancestors, source: source)
        List {
            Section {
                if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.secondary)
                } else if let folders {
                    if folders.isEmpty {
                        Text("source_move_no_subfolders").foregroundStyle(.secondary)
                    }
                    ForEach(folders, id: \.path) { folder in
                        Button {
                            opened = location.child(path: folder.path, title: folder.name)
                        } label: {
                            HStack(spacing: 12) {
                                DirectoryFolderTile(icon: "folder.fill", tint: .blue)
                                Text(folder.name).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                }
            } footer: {
                if !scope.isScanned {
                    Text("source_move_outside_scope")
                }
            }

            Section {
                Button {
                    onPick(location)
                } label: {
                    HStack {
                        Spacer()
                        Text("source_move_here").fontWeight(.semibold)
                        Spacer()
                    }
                }
                .disabled(!canPick(location))
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle(location.title)
        .navigationDestination(item: $opened) { child in
            SourceFolderPickerPage(
                source: source, location: child, itemName: itemName, canPick: canPick, onPick: onPick
            )
        }
        .safeAreaInset(edge: .top) {
            Text(String(format: String(localized: "source_move_title_format"), itemName))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: location.path) { await load() }
    }

    private func load() async {
        do {
            let connector = await sourceManager.connectorForDirectoryBrowsing(fallback: source).connector
            try await connector.connect()
            let items = try await connector.listFiles(at: SourceDirectorySelectionPolicy.connectorPath(
                for: source.type, browserPath: location.path
            ))
            folders = SourceFileBrowserPolicy.listing(of: items.map {
                SourceFileBrowserPolicy.Entry(name: $0.name, path: $0.path, isDirectory: $0.isDirectory,
                                              size: $0.size, modifiedDate: $0.modifiedDate)
            }).folders
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }
}

