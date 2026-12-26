import SwiftUI
import PrimuseKit
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(iOS)
/// Files can deliver the delegate callback after SwiftUI has dismissed the sheet.
@MainActor
final class LocalPickerSession {
    private(set) var dismissed = false
    private var selection: [URL]?

    func picked(_ urls: [URL]) -> [URL]? {
        guard selection == nil else { return nil }
        selection = urls
        return dismissed ? urls : nil
    }

    func dismiss() -> [URL]? {
        guard !dismissed else { return nil }
        dismissed = true
        return selection
    }
}

struct IOSLocalDocumentPicker: UIViewControllerRepresentable {
    let mode: LocalImportPickerMode
    let onCompletion: (Result<[URL], Error>) -> Void
    #if DEBUG
    /// 测试:每次弹出选择器时按哪种模式建的。
    @MainActor static var madeForTesting: ((LocalImportPickerMode, UIDocumentPickerViewController) -> Void)?
    #endif

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Keep provider URLs live until the user chooses how to add them.
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: mode.contentTypes,
            asCopy: false
        )
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true
        picker.view.accessibilityIdentifier = "localImport.documentPicker"
        #if DEBUG
        Self.madeForTesting?(mode, picker)
        #endif
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onCompletion: onCompletion)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onCompletion: (Result<[URL], Error>) -> Void

        init(onCompletion: @escaping (Result<[URL], Error>) -> Void) {
            self.onCompletion = onCompletion
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onCompletion(.success(urls))
        }
    }
}
#endif

enum LocalImportPickerMode: Identifiable {
    case items
    case referenceFiles
    case referenceFolder

    var id: Self { self }

    var contentTypes: [UTType] {
        switch self {
        case .items: Self.fileTypes + [.folder]
        case .referenceFiles: Self.fileTypes
        case .referenceFolder: [.folder]
        }
    }

    static var fileTypes: [UTType] {
        var set: Set<UTType> = [.audio, .mp3, .wav, .aiff, .mpeg4Audio]
        for ext in PrimuseConstants.supportedAudioExtensions {
            if let type = UTType(filenameExtension: ext) { set.insert(type) }
        }
        for ext in PrimuseConstants.supportedStreamDescriptorExtensions {
            set.insert(UTType(filenameExtension: ext) ?? UTType(exportedAs: "com.welape.primuse.\(ext)", conformingTo: .plainText))
        }
        for ext in PrimuseConstants.supportedCueSheetExtensions {
            set.insert(UTType(filenameExtension: ext) ?? .plainText)
        }
        return Array(set)
    }
}

struct LocalMediaPicker: ViewModifier {
    @Binding var mode: LocalImportPickerMode?
    let onCopy: ([URL]) -> Void
    var onReference: ((String, LocalFileSelection) throws -> Void)?

    #if os(iOS)
    @State private var session = LocalPickerSession()
    #endif
    @State private var choice: LocalFileSelection?
    @State private var referenceFailed = false
    @State private var errorMessage: String?
    @State private var work: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .disabled(work != nil)
            .overlay { if work != nil { ProgressView() } }
            #if os(iOS)
            .sheet(item: $mode, onDismiss: { [session] in
                self.session = LocalPickerSession()
                if let urls = session.dismiss() { inspect(urls) }
            }) { [session] presentation in
                IOSLocalDocumentPicker(mode: presentation) { result in
                    if !session.dismissed { mode = nil }
                    if let urls = session.picked((try? result.get()) ?? []), mode == nil {
                        inspect(urls)
                    }
                }
            }
            #elseif os(macOS)
            .onChange(of: mode) { _, presentation in
                guard let presentation else { return }
                let panel = NSOpenPanel()
                panel.canChooseDirectories = presentation != .referenceFiles
                panel.canChooseFiles = presentation != .referenceFolder
                panel.allowsMultipleSelection = true
                panel.allowedContentTypes = presentation.contentTypes.filter { $0 != .folder }
                let completion: (NSApplication.ModalResponse) -> Void = { response in
                    mode = nil
                    if response == .OK { inspect(panel.urls) }
                }
                if let window = NSApp.keyWindow {
                    panel.beginSheetModal(for: window, completionHandler: completion)
                } else {
                    panel.begin(completionHandler: completion)
                }
            }
            #endif
            .alert(
                referenceFailed ? LocalizedStringKey("local_add_cannot_reference") : "local_add_title",
                isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }),
                presenting: choice
            ) { selection in
                if onReference != nil && !referenceFailed {
                    Button(referenceTitle(selection)) { reference(selection) }
                }
                Button("local_import_copy_title") { onCopy(Self.copyableURLs(from: selection)) }
                Button("cancel", role: .cancel) {}
            } message: { selection in
                Text(verbatim: selection.items.count == 1
                     ? selection.items[0].url.lastPathComponent
                     : String(format: String(localized: "local_add_count"), selection.items.count))
            }
            .alert("local_import_err_title", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            ), presenting: errorMessage) { _ in
                Button("ok", role: .cancel) {}
            } message: { message in
                Text(verbatim: message)
            }
            .onDisappear {
                work?.cancel()
                work = nil
            }
    }

    private func referenceTitle(_ selection: LocalFileSelection) -> LocalizedStringKey {
        if !selection.containsDirectory { return "local_import_files_title" }
        return selection.items.allSatisfy(\.isDirectory) ? "local_import_folder_title" : "local_add_reference"
    }

    nonisolated static func isEligiblePickedItem(_ item: LocalFileSelection.Item) -> Bool {
        if item.isDirectory { return true }
        if LocalImportService.isImportableMediaDescriptor(item.url) { return true }
        return PrimuseConstants.supportedCueSheetExtensions.contains(item.url.pathExtension.lowercased())
    }

    nonisolated static func copyableURLs(from selection: LocalFileSelection) -> [URL] {
        let primary = selection.items.filter {
            $0.isDirectory || LocalImportService.isImportableMediaDescriptor($0.url)
        }.map(\.url)
        return primary.isEmpty ? selection.urls : primary
    }

    private func inspect(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        work = Task {
            defer { if !Task.isCancelled { work = nil } }
            do {
                let selection = try await Task.detached(priority: .userInitiated) {
                    let raw = try LocalFileSelection(urls)
                    let eligible = raw.items.filter(Self.isEligiblePickedItem).map(\.url)
                    return eligible.count == raw.items.count ? raw : try LocalFileSelection(eligible)
                }.value
                guard !Task.isCancelled else { return }
                guard !selection.items.isEmpty,
                      selection.items.contains(where: { $0.isDirectory || LocalImportService.isImportableMediaDescriptor($0.url) })
                        || (onReference != nil && selection.items.contains(where: Self.isEligiblePickedItem)) else {
                    errorMessage = String(localized: "local_import_none_added")
                    return
                }
                if onReference == nil && !selection.containsDirectory {
                    let copyURLs = Self.copyableURLs(from: selection)
                    guard copyURLs.contains(where: { LocalImportService.isImportableMediaDescriptor($0) }) else {
                        errorMessage = String(localized: "local_import_none_added")
                        return
                    }
                    onCopy(copyURLs)
                } else {
                    referenceFailed = false
                    choice = selection
                }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func reference(_ selection: LocalFileSelection) {
        guard let onReference else { return }
        work = Task {
            defer { if !Task.isCancelled { work = nil } }
            let id = UUID().uuidString
            do {
                try await Task.detached(priority: .userInitiated) {
                    try LocalBookmarkStore.saveReferences(sourceID: id, selection: selection)
                }.value
            } catch {
                guard !Task.isCancelled else { return }
                referenceFailed = true
                choice = selection
                return
            }
            do {
                try Task.checkCancellation()
                try onReference(id, selection)
            } catch {
                LocalBookmarkStore.remove(sourceID: id)
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }
}
