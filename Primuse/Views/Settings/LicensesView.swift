import SwiftUI
import PrimuseKit

struct LicensesView: View {
    #if os(macOS)
    var onClose: () -> Void = {}
    #endif

    var body: some View {
        List {
            Section("data_sources") {
                ForEach(PrimuseCredit.sources) { credit in
                    link(credit)
                }
            }

            Section("open_source") {
                ForEach(PrimuseCredit.components.prefix(4)) { credit in
                    link(credit)
                }
                NavigationLink {
                    List(PrimuseCredit.components) { credit in link(credit) }
                        .modifier(CreditPage(title: Text("open_source"), onClose: closePanel))
                } label: {
                    Text(verbatim: String(format: String(localized: "about_all_count"), PrimuseCredit.components.count))
                        .foregroundStyle(.tint)
                }
            }

            Section {
                Link(destination: IssueFeedbackLink.repositoryURL) {
                    HStack {
                        Label("github_repository", systemImage: "chevron.left.forwardslash.chevron.right")
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .settingsAnchor("about.repository")
                .accessibilityIdentifier("about.repository")
            }
        }
        #if os(iOS)
        .navigationTitle("licenses")
        .navigationBarTitleDisplayMode(.inline)
        #else
        .macSheetPage(title: Text("licenses"), systemImage: "doc.text", onClose: onClose)
        #endif
    }

    private func closePanel() {
        #if os(macOS)
        onClose()
        #endif
    }

    private func link(_ credit: PrimuseCredit) -> some View {
        NavigationLink {
            CreditDetail(credit: credit)
                .modifier(CreditPage(title: Text(verbatim: credit.name), onClose: closePanel))
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text(verbatim: credit.name).fontWeight(.medium).fixedSize()
                        Spacer()
                        Text(verbatim: credit.license).font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: credit.name).fontWeight(.medium)
                        Text(verbatim: credit.license).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: credit.use).font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
        }
    }
}

private struct CreditPage: ViewModifier {
    let title: Text
    let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        #if os(macOS)
        content.macSheetPage(title: title, onBack: { dismiss() }, onClose: onClose)
        #else
        content.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

private struct CreditDetail: View {
    let credit: PrimuseCredit

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: credit.name).font(.headline)
                Text(verbatim: credit.use).foregroundStyle(.secondary)
                Text(verbatim: credit.license).font(.subheadline.weight(.medium))
                if let url = credit.link {
                    Link(destination: url) {
                        Label { Text(verbatim: url.absoluteString) } icon: { Image(systemName: "arrow.up.right") }
                    }
                }
                if let text = credit.bundledLicense {
                    Divider()
                    Text(verbatim: text)
                        .font(.system(.footnote, design: .monospaced))
                        .lineSpacing(3)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }
}

private struct PrimuseCredit: Identifiable {
    var id: String { name }
    let name: String
    let license: String
    let use: String
    let link: URL?
    let resource: String?

    init(_ name: String, _ license: String, _ use: String, url: String, resource: String? = nil) {
        self.name = name
        self.license = license
        self.use = use
        self.link = URL(string: url)
        self.resource = resource
    }

    var bundledLicense: String? {
        guard let resource, let url = Bundle.main.url(forResource: resource, withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    static var sources: [Self] {
        [
            .init("AutoEq", "MIT", EQText("library"), url: "https://github.com/jaakkopasanen/AutoEq",
                  resource: "AutoEq-LICENSE"),
            .init("Male CNS v1.0 (Janelia FlyEM / Google)", "CC BY 4.0",
                  String(localized: "Fruit fly hearing circuit in the Neural Resonance effect"),
                  url: "https://creativecommons.org/licenses/by/4.0/")
        ]
    }

    static var components: [Self] {
        let decoding = String(localized: "Additional format decoding")
        return [
            .init("SFBAudioEngine", "MIT", String(localized: "Audio decoding engine"),
                  url: "https://github.com/sbooth/SFBAudioEngine"),
            .init("FFmpeg 8.1", "LGPL 2.1+", String(localized: "DTS / DTS-HD and additional format decoding"),
                  url: "https://ffmpeg.org", resource: "FFmpeg-LGPL-2.1"),
            .init("GRDB.swift", "MIT", "SQLite + FTS5", url: "https://github.com/groue/GRDB.swift"),
            .init("SwiftDraw", "zlib", "SVG", url: "https://github.com/swhitty/SwiftDraw"),
            .init("FLAC", "BSD", decoding, url: "https://github.com/sbooth/flac-binary-xcframework"),
            .init("mpg123", "LGPL 2.1", decoding, url: "https://github.com/sbooth/mpg123-binary-xcframework"),
            .init("libsndfile", "LGPL 2.1", decoding, url: "https://github.com/sbooth/sndfile-binary-xcframework"),
            .init("libogg", "BSD", decoding, url: "https://github.com/sbooth/ogg-binary-xcframework"),
            .init("libvorbis", "BSD", decoding, url: "https://github.com/sbooth/vorbis-binary-xcframework"),
            .init("libopus", "BSD", decoding, url: "https://github.com/sbooth/opus-binary-xcframework"),
            .init("WavPack", "BSD", decoding, url: "https://github.com/sbooth/wavpack-binary-xcframework"),
            .init("Monkey's Audio", "BSD", decoding, url: "https://github.com/sbooth/CXXMonkeysAudio"),
            .init("True Audio (libtta)", "LGPL 2.1", decoding, url: "https://github.com/sbooth/tta-cpp-binary-xcframework")
        ]
    }
}
