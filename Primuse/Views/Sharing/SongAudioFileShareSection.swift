import Foundation
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import UniformTypeIdentifiers
#endif

/// 哪些歌能把原文件交出去,交出去叫什么名字(分享页的「音频文件」,#605)。
enum SongAudioFileSharePolicy {
    enum Availability: Equatable, Sendable {
        case available
        /// 整轨映像里的一段(CUE 分轨、SACD / ISO 里的一轨):原文件是整张专辑。
        case partOfImage
        /// 没有原文件可给:Apple Music、`.strm` 指向的流、源不在了或还没开放。
        case unavailable
    }

    static func availability(for song: Song, sourceType: MusicSourceType?) -> Availability {
        guard let sourceType,
              sourceType != .appleMusic, sourceType != .appleMusicLibrary,
              !sourceType.isAwaitingPublicAPI,
              !song.isStreamDescriptor else { return .unavailable }
        if song.isCueTrack || song.isDiscImageTrack { return .partOfImage }
        return .available
    }

    /// 「歌名 - 艺人.扩展名」,和导出的片段同一套清理规则。
    static func fileName(title: String, artist: String?, sourcePath: String, fetchedFile: URL?, format: AudioFormat) -> String {
        AudioClipExportPolicy.fileName(
            title: title,
            artist: artist,
            fileExtension: fileExtension(sourcePath: sourcePath, fetchedFile: fetchedFile, format: format)
        )
    }

    /// 先看音乐源里的原文件名,再看取到的那份文件(媒体服务器的路径常常只是个编号),都不像音频时按歌曲的格式写。
    static func fileExtension(sourcePath: String, fetchedFile: URL?, format: AudioFormat) -> String {
        for candidate in [(sourcePath as NSString).pathExtension, fetchedFile?.pathExtension ?? ""] {
            let lowered = candidate.lowercased()
            if let known = AudioFormat(rawValue: lowered), known != .alac, known != .sacdISO { return lowered }
        }
        return format == .alac ? "m4a" : format.rawValue
    }
}

/// 把一首歌的原文件写成一份带好名字的文件:不在这台设备上的先经音乐源取一份整首(和「铃声与导出」同一条路)。
enum SongAudioFileExporter {
    /// `destination` 为 nil 时写进导出用的临时目录(交给分享面板,一小时后清掉),否则写到那里。
    @MainActor
    static func export(
        song: Song,
        artist: String?,
        to destination: URL?,
        sourceManager: SourceManager,
        onPhase: @escaping @MainActor (AudioClipExporter.Phase) -> Void
    ) async throws -> URL {
        AudioClipExporter.removeStaleExports()
        onPhase(.fetchingAudio)
        let file = try await AudioClipExporter.wholeFile(for: song, sourceManager: sourceManager)
        defer { file.discard() }
        try Task.checkCancellation()
        onPhase(.writing)
        let target = destination ?? AudioClipExporter.exportDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(SongAudioFileSharePolicy.fileName(
                title: song.title, artist: artist, sourcePath: song.filePath, fetchedFile: file.url, format: song.fileFormat
            ))
        let source = file.url
        let moves = file.isTemporary
        // 整首可能上百兆,拷贝不放在主线程上。
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
            if moves {
                try manager.moveItem(at: source, to: target)
            } else {
                try manager.copyItem(at: source, to: target)
            }
        }.value
        return target
    }
}

/// 分享页里的「音频文件」一栏:iPhone、iPad 取到原文件后弹系统分享面板(「存储到“文件”」、微信、隔空投送……),
/// Mac 先选好存到哪儿再取。没有原文件可给的歌不显示;整轨里的一段指去导出片段。
struct SongAudioFileShareSection: View {
    let song: Song
    let sourceType: MusicSourceType?

    @Environment(SourceManager.self) private var sourceManager
    @Environment(MusicLibrary.self) private var library
    @State private var task: Task<Void, Never>?
    @State private var phase: AudioClipExporter.Phase?
    @State private var errorMessage: String?
    #if os(macOS)
    @State private var savedName: String?
    #else
    @State private var prepared: PreparedSongAudioFile?
    #endif

    var body: some View {
        let availability = SongAudioFileSharePolicy.availability(for: song, sourceType: sourceType)
        if availability != .unavailable {
            Section {
                rows(enabled: availability == .available)
            } header: {
                Text("share_audio_file_section")
            } footer: {
                Text(footer(for: availability))
            }
            #if os(iOS)
            .sheet(item: $prepared) { file in
                SongAudioActivitySheet(url: file.url) { message in
                    errorMessage = message
                }
                .presentationDetents([.medium, .large])
            }
            #endif
            .onDisappear { task?.cancel() }
        }
    }

    @ViewBuilder
    private func rows(enabled: Bool) -> some View {
        if let phase {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(phase == .fetchingAudio ? LocalizedStringKey("clip_export_phase_fetching") : "clip_export_phase_writing")
                Spacer(minLength: 8)
                Button("cancel", action: cancel)
            }
        } else {
            Button(action: start) {
                Label(actionTitle, systemImage: actionSymbol)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(!enabled)
        }
        if let errorMessage {
            Text(verbatim: errorMessage)
                .font(.footnote)
                .foregroundStyle(.red)
        }
        #if os(macOS)
        if let savedName {
            Label(String(format: String(localized: "clip_export_saved %@"), savedName), systemImage: "checkmark.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        #endif
    }

    private var actionTitle: LocalizedStringKey {
        #if os(macOS)
        "share_audio_file_save_mac"
        #else
        "share_audio_file_action"
        #endif
    }

    private var actionSymbol: String {
        #if os(macOS)
        "square.and.arrow.down"
        #else
        "square.and.arrow.up"
        #endif
    }

    private func footer(for availability: SongAudioFileSharePolicy.Availability) -> LocalizedStringKey {
        #if os(macOS)
        availability == .partOfImage ? "share_audio_file_footer_image_mac" : "share_audio_file_footer_mac"
        #else
        availability == .partOfImage ? "share_audio_file_footer_image" : "share_audio_file_footer"
        #endif
    }

    private func start() {
        let artist = library.artistDisplayName(for: song)
        #if os(macOS)
        savedName = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = SongAudioFileSharePolicy.fileName(
            title: song.title, artist: artist, sourcePath: song.filePath, fetchedFile: nil, format: song.fileFormat
        )
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        let target: URL? = chosen
        #else
        let target: URL? = nil
        #endif
        task?.cancel()
        errorMessage = nil
        phase = .fetchingAudio
        let song = song
        task = Task {
            defer {
                if !Task.isCancelled { phase = nil }
            }
            do {
                let url = try await SongAudioFileExporter.export(
                    song: song,
                    artist: artist,
                    to: target,
                    sourceManager: sourceManager,
                    onPhase: { phase = $0 }
                )
                guard !Task.isCancelled else { return }
                deliver(url)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func cancel() {
        task?.cancel()
        task = nil
        phase = nil
    }

    private func deliver(_ url: URL) {
        #if os(macOS)
        savedName = url.lastPathComponent
        #else
        prepared = PreparedSongAudioFile(url: url)
        #endif
    }
}

#if !os(macOS)
/// 准备好的原文件,交给分享面板。
private struct PreparedSongAudioFile: Identifiable {
    let url: URL
    var id: URL { url }
}
#endif

#if os(iOS)
struct SongAudioActivitySheet: UIViewControllerRepresentable {
    let url: URL
    let onFailure: @MainActor @Sendable (String) -> Void

    static func provider(for url: URL) -> NSItemProvider {
        // 有的扩展按音频类型取文件，有的只接收文件 URL。两种表示指向同一份导出副本。
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        let item = NSItemProvider(contentsOf: url, contentType: type, openInPlace: false, coordinated: false, visibility: .all)
        item.registerObject(url as NSURL, visibility: .all)
        item.suggestedName = url.lastPathComponent
        item.preferredPresentationStyle = .attachment
        return item
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let configuration = UIActivityItemsConfiguration(itemProviders: [Self.provider(for: url)])
        let controller = UIActivityViewController(activityItemsConfiguration: configuration)
        controller.completionWithItemsHandler = { _, _, _, error in
            if let error, (error as? CocoaError)?.code != .userCancelled {
                let message = error.localizedDescription
                Task { @MainActor in onFailure(message) }
            }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
