import SwiftUI
import CoreImage.CIFilterBuiltins
import PalveniConnect
import PrimuseKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct PalveniFamilyButton: View {
    let official: Bool
    let session: @MainActor () async throws -> PalveniFamilySession
    let refresh: @MainActor () async -> Void
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label("palveni.family.title", systemImage: "link")
        }
        #if os(tvOS)
        .fullScreenCover(isPresented: $presented) {
            panel.onExitCommand { presented = false }
        }
        #else
        .sheet(isPresented: $presented) {
            panel
                #if os(macOS)
                .frame(minWidth: 480, idealWidth: 560, minHeight: 500, idealHeight: 640)
                #endif
        }
        #endif
    }

    private var panel: some View {
        PalveniFamilyView(official: official, makeSession: session)
            .onDisappear { Task { await refresh() } }
    }
}

private struct PalveniFamilyView: View {
    typealias API = PalveniFamilyAPI
    let official: Bool
    let makeSession: @MainActor () async throws -> PalveniFamilySession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var session: PalveniFamilySession?
    @State private var snapshot: API.Snapshot?
    @State private var code = ""
    @State private var pairing: API.PairingCode?
    @State private var copied = false
    @State private var qrCode: CGImage?
    @State private var claim: API.ClaimReceipt?
    @State private var isBusy = false
    @State private var error: LocalizedStringKey?

    private var shouldPoll: Bool {
        phase == .active && (claim?.status == .pending || claim?.status == .approved || pairing != nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("palveni.family.title").font(.headline)
                Spacer()
                if isBusy { ProgressView() }
                Button { run { try await reload() } } label: {
                    Label("refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }.disabled(isBusy)
                Button("done") { dismiss() }
            }
            .padding()
            if let error { Text(error).foregroundStyle(.red).padding(.horizontal) }
            List {
                if let snapshot {
                    claimSection
                    if official { websiteSection(snapshot) }
                }
            }
            .disabled(isBusy)
            #if os(macOS)
            .listStyle(.inset)
            #endif
        }
        .task(id: phase) {
            if phase == .active || snapshot == nil { await perform { try await reload() } }
        }
        .task(id: shouldPoll) {
            guard shouldPoll else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                guard !isBusy, phase == .active else { continue }
                await perform { try await reload() }
            }
        }
    }

    private var claimSection: some View {
        Section {
            TextField("palveni.family.code", text: $code)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
            Button("palveni.family.join") {
                run {
                    guard let session else { throw API.Failure.expired }
                    claim = try await session.api.claim(code)
                    code = ""
                    try await reload()
                }
            }
            .disabled(API.normalizedCode(code) == nil)
            if claim?.status == .pending {
                Text("palveni.family.waiting").foregroundStyle(.secondary)
                if let key = session?.client.devicePublicKey(), let fingerprint = try? lockKeyFingerprint(publicKey: key) {
                    Text(verbatim: fingerprint).font(.body.monospaced())
                }
            } else if claim?.status == .approved {
                Label("palveni.family.approved", systemImage: "checkmark.circle")
            }
        }
    }

    @ViewBuilder private func pairingCode(_ result: API.PairingCode) -> some View {
        VStack(spacing: 12) {
            if let qrCode {
                Image(decorative: qrCode, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 168, height: 168)
                    .padding(28)
                    .background(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            Text(verbatim: result.code)
                .font(.title3.monospaced().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity)
        .task(id: result.code) {
            qrCode = nil
            let image = await Self.qrImage(for: result.code)
            if !Task.isCancelled { qrCode = image }
        }
        .onDisappear { qrCode = nil }
        expiry(result.expiresAt)
        #if !os(tvOS)
        Button {
            #if os(iOS)
            UIPasteboard.general.setItems([["public.utf8-plain-text": result.code]], options: [
                .localOnly: true, .expirationDate: Date(timeIntervalSince1970: TimeInterval(result.expiresAt))
            ])
            #elseif os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(result.code, forType: .string)
            #endif
            copied = true
        } label: {
            Label(copied ? "palveni_connect_enroll_key_copied" : "copy_action", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        #endif
    }

    private nonisolated static func qrImage(for code: String) async -> CGImage? {
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(code.utf8)
        generator.correctionLevel = "M"
        guard let output = generator.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    private func websiteSection(_ state: API.Snapshot) -> some View {
        Section {
            if state.webLinked {
                Label("palveni.family.linked", systemImage: "checkmark.circle")
            } else if let pairing {
                switch pairing.status(in: state) {
                case .waiting:
                    pairingCode(pairing)
                    #if os(tvOS)
                    Text(verbatim: "palveni.com/account?tab=connect")
                    #else
                    if let url = URL(string: "https://palveni.com/account?tab=connect") {
                        Link("palveni.family.website", destination: url)
                    }
                    #endif
                case .confirm(let account):
                    Text(verbatim: account).font(.headline)
                    Text("palveni.family.webScope").font(.footnote).foregroundStyle(.secondary)
                    Button("palveni.family.confirmPairing") {
                        run {
                            guard let session else { throw API.Failure.expired }
                            try await session.api.confirmPairing(pairing, in: state)
                            self.pairing = nil
                            try await reload()
                        }
                    }
                case .ended:
                    EmptyView()
                }
                Button("cancel", role: .cancel) {
                    run {
                        guard let session else { throw API.Failure.expired }
                        try await session.api.cancelPairing(pairing, in: state)
                        self.pairing = nil
                        try await reload()
                    }
                }
            } else {
                Button {
                    run {
                        guard let session else { throw API.Failure.expired }
                        pairing = try await session.api.createPairingCode()
                        copied = false
                        try await reload()
                    }
                } label: {
                    Label("palveni.family.web", systemImage: "link")
                }
            }
        }
    }

    private func expiry(_ seconds: UInt64) -> some View {
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        return Text(verbatim: String(format: String(localized: "palveni.family.expires"), date.formatted(date: .abbreviated, time: .shortened)))
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func reload() async throws {
        let current = try await makeSession()
        let state = try await current.snapshot()
        try Task.checkCancellation()
        claim?.update(from: state)
        snapshot = state
        session = current
        if pairing?.status(in: state) == .ended { pairing = nil }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { await perform(operation) }
    }

    private func perform(_ operation: @MainActor () async throws -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            try await operation()
        } catch is CancellationError {
        } catch let failure as API.Failure {
            switch failure {
            case .unavailable: error = "palveni.family.unavailable"
            case .invalid, .conflict: error = "palveni.family.invalid"
            case .expired, .request: error = "palveni.family.failed"
            }
        } catch {
            self.error = "palveni.family.failed"
        }
    }
}
