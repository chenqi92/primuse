import SwiftUI
import PrimuseKit
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(iOS)
struct IOSLocalDocumentPicker: UIViewControllerRepresentable {
    let mode: LocalImportPickerMode
    let onCompletion: (Result<[URL], Error>) -> Void
    #if DEBUG
    /// 测试:每次弹出选择器时按哪种模式建的。
    @MainActor static var madeForTesting: ((LocalImportPickerMode) -> Void)?
    #endif

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        #if DEBUG
        Self.madeForTesting?(mode)
        #endif
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: mode.contentTypes,
            asCopy: mode.pickerImportsCopy
        )
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true
        picker.view.accessibilityIdentifier = "localImport.documentPicker"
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
