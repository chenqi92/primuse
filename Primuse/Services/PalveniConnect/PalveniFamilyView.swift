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
    @State private var access: API.Access?
    @State private var issued: API.AccessReply?
    @State private var receivedID: String?
    @State private var ownerAlready = false
    @State private var guestNodeID: String?
    @State private var selectedServices = Set<String>()
    @State private var days = 7
    @State private var confirmRequest: API.Access.Request?
    @State private var withdrawing: API.Access.Grant?
    #if !os(tvOS)
    @State private var scanning = false
    #endif

    private var awaitingApproval: Bool {
        access?.outgoing.isEmpty == false || access?.incoming.isEmpty == false ||
            snapshot?.lockedRequests.isEmpty == false ||
            (receivedID.map { snapshot?.accessStatus($0) == .pending } ?? false)
    }

    private func verification(_ digits: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("palveni.access.check").font(.caption)
            Text(verbatim: String(digits.prefix(3)) + " " + String(digits.suffix(3)))
                .font(.title2.monospacedDigit().bold())
        }
    }

    private func join(_ input: String) {
        run {
            guard let session else { throw API.Failure.expired }
            if let normalized = API.accessCode(input) {
                guard access != nil else { throw API.Failure.unavailable }
                let receipt = try await session.api.claimAccess(normalized)
                ownerAlready = receipt.alreadyOwner
                receivedID = ownerAlready ? nil : receipt.id
                claim = nil
            } else {
                claim = try await session.api.claim(input)
                receivedID = nil
                ownerAlready = false
            }
            code = ""
            try await reload()
        }
    }

    @ViewBuilder private var accessReceipt: some View {
        if ownerAlready {
            Label("palveni.access.already", systemImage: "checkmark.circle")
        }
        if let access {
            ForEach(access.incoming) { check in
                Text(check.personal ? "palveni.access.personal" : "palveni.access.guest")
                    .font(.headline)
                verification(check.comparison)
                Text("palveni.family.waiting").foregroundStyle(.secondary)
                expiry(check.expiresAt)
            }
            if let receivedID, !access.incoming.contains(where: { $0.id == receivedID }),
               let status = snapshot?.accessStatus(receivedID) {
                switch status {
                case .approved:
                    Label("palveni.family.approved", systemImage: "checkmark.circle")
                case .pending:
                    Text("palveni.access.locked")
                case .ended:
                    Text("palveni.family.invalid").foregroundStyle(.secondary)
                }
            }
            if !access.incoming.isEmpty || receivedID.flatMap({ snapshot?.accessStatus($0) }) == .pending {
                fingerprint(session?.client.devicePublicKey())
            }
        }
    }

    @ViewBuilder private func fingerprint(_ key: String?) -> some View {
        if let key, let value = try? lockKeyFingerprint(publicKey: key) {
            Text(verbatim: value).font(.footnote.monospaced())
        }
    }

    #if !os(tvOS)
    private func issue(_ node: API.Access.Node?) {
        run {
            guard let session else { throw API.Failure.expired }
            let key = try session.presencePublicKey()
            if let node {
                issued = try await session.api.guestCode(presenceKey: key, node: node.id, services: selectedServices, days: days)
                guestNodeID = nil
                selectedServices = []
            } else {
                issued = try await session.api.personalCode(presenceKey: key)
            }
            copied = false
            try await reload()
        }
    }

    @ViewBuilder private func createSection(_ data: API.Access) -> some View {
        if !data.nodes.isEmpty && issued == nil && pairing == nil {
            Section {
                Button { issue(nil) } label: {
                    Label("palveni.access.personal", systemImage: "person.crop.circle.badge.plus")
                }
                .disabled(data.nodes.contains { $0.locked == nil })
                Text("palveni.access.scope").font(.footnote).foregroundStyle(.secondary)
                if data.nodes.contains(where: { $0.locked == nil }) {
                    Text("palveni.access.sync").font(.footnote)
                }
            }
            Section {
                ForEach(data.nodes) { node in
                    Button {
                        selectedServices = []
                        guestNodeID = node.id == guestNodeID ? nil : node.id
                    } label: {
                        Label(node.name, systemImage: node.id == guestNodeID ? "chevron.down" : "chevron.forward")
                    }
                    .disabled(node.locked == nil)
                    if guestNodeID == node.id {
                        ForEach(node.services) { service in
                            Toggle(isOn: Binding(snapshot: selectedServices.contains(service.id), set: { enabled in
                                if enabled { selectedServices.insert(service.id) }
                                else { selectedServices.remove(service.id) }
                            })) {
                                Text(verbatim: service.name + " · " + service.kind)
                            }
                        }
                        Picker("palveni.access.duration", selection: $days) {
                            ForEach([1, 7, 30], id: \.self) { value in
                                Text(Duration.seconds(value * 86400).formatted(.units(allowed: [.days], width: .wide))).tag(value)
                            }
                            Text("palveni.access.unlimited").tag(0)
                        }
                        Button("palveni.access.create") { issue(node) }
                            .disabled(selectedServices.isEmpty || node.locked == nil)
                    }
                }
            } header: { Text("palveni.access.guest") }
        }
    }

    private func summary(_ request: API.Access.Request) -> String {
        var fields = [request.app, request.deviceName, request.account].compactMap { $0 }
        fields += request.targets.map { $0.name + " · " + $0.services.map(\.name).joined(separator: ", ") }
        fields.append(request.accessUntil.map { Date(timeIntervalSince1970: Double($0)).formatted() }
                      ?? String(localized: "palveni.access.unlimited"))
        return fields.joined(separator: "\n")
    }

    @ViewBuilder private func outgoingSection(_ request: API.Access.Request) -> some View {
        Section {
            if let digits = request.comparison {
                verification(digits)
                fingerprint(request.deviceKey)
            } else if issued?.id == request.id, let accessCode = issued?.code {
                displayCode(accessCode, expiresAt: request.expiresAt)
            }
            Text(verbatim: summary(request))
            if request.targets.contains(where: { $0.locked == true }) { Text("palveni.access.locked") }
            if request.comparison != nil {
                expiry(request.expiresAt)
                Button("palveni.access.verify") { confirmRequest = request }
            } else if issued?.id != request.id {
                expiry(request.expiresAt)
            }
            Button("cancel", role: .destructive) {
                run {
                    guard let session else { throw API.Failure.expired }
                    try await session.api.cancelAccess(request.id)
                    try await reload()
                }
            }
        } header: {
            Text(request.personal ? "palveni.access.personal" : "palveni.access.guest")
        }
    }
    #endif

    @ViewBuilder private func accessSections(_ data: API.Access, _ state: API.Snapshot) -> some View {
        #if !os(tvOS)
        ForEach(data.outgoing) { request in outgoingSection(request) }
        createSection(data)
        #endif
        ForEach(state.lockedRequests, id: \.self) { id in
            Section {
                Text("palveni.access.locked")
                Text(verbatim: id).font(.caption.monospaced())
                Button("cancel", role: .destructive) {
                    run {
                        guard let session else { throw API.Failure.expired }
                        try await session.api.cancelNodeRequest(id)
                        try await reload()
                    }
                }
            }
        }
        if !data.grants.isEmpty {
            Section {
                ForEach(data.grants) { grant in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: [grant.app, grant.deviceName, grant.account].compactMap { $0 }.joined(separator: " · "))
                        Text(verbatim: grant.node + " · " + grant.services.joined(separator: ", ")).font(.footnote)
                        if let until = grant.accessUntil { expiry(until) }
                        else { Text("palveni.access.unlimited").font(.footnote) }
                        Button("palveni.access.revoke", role: .destructive) { withdrawing = grant }
                    }
                }
            } header: { Text("palveni.access.devices") }
        }
    }

    private var shouldPoll: Bool {
        phase == .active && (awaitingApproval || claim?.status == .pending || claim?.status == .approved || pairing != nil)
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
                    if let access { accessSections(access, snapshot) }
                    if official { websiteSection(snapshot) }
                }
            }
            .disabled(isBusy)
            #if os(macOS)
            .listStyle(.inset)
            #endif
        }

        .confirmationDialog("palveni.access.revoke", isPresented: Binding(
            get: { withdrawing != nil }, set: { if !$0 { withdrawing = nil } }
        ), titleVisibility: .visible, presenting: withdrawing) { grant in
            Button("palveni.access.revoke", role: .destructive) {
                run {
                    guard let session else { throw API.Failure.expired }
                    try await session.api.revokeAccess(grant.id)
                    try await reload()
                }
            }
            Button("cancel", role: .cancel) {}
        } message: { grant in Text(verbatim: grant.deviceName + " · " + grant.node + " · " + grant.account) }
        #if !os(tvOS)
        .sheet(isPresented: $scanning) {
            AccessScanner { value in
                scanning = false
                if let value { code = value }
            }
        }
        .confirmationDialog("palveni.access.check", isPresented: Binding(
            get: { confirmRequest != nil }, set: { if !$0 { confirmRequest = nil } }
        ), titleVisibility: .visible, presenting: confirmRequest) { request in
            Button(request.personal ? "palveni.access.personal" : "palveni.access.guest") {
                run {
                    guard let session else { throw API.Failure.expired }
                    try await session.confirmAccess(request)
                    try await reload()
                }
            }
            Button("cancel", role: .cancel) {}
        } message: { request in
            Text(verbatim: (request.comparison ?? "") + "\n" + summary(request))
        }
        #endif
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
            TextField("palveni.access.code", text: $code)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
            #if !os(tvOS)
            Button { scanning = true } label: {
                Label("palveni.access.scan", systemImage: "qrcode.viewfinder")
            }
            #endif
            Button("palveni.family.join") { join(code) }
                .disabled(API.normalizedCode(code) == nil && API.accessCode(code) == nil)
            accessReceipt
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

    @ViewBuilder private func displayCode(_ text: String, expiresAt: UInt64) -> some View {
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
            Text(verbatim: text)
                .font(.title3.monospaced().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity)
        .task(id: text) {
            qrCode = nil
            let image = await Self.qrImage(for: text)
            if !Task.isCancelled { qrCode = image }
        }
        .onDisappear { qrCode = nil } // crash-pattern: allow image-cleared-on-disappear 邀请页上单独一张二维码,不在列表里
        expiry(expiresAt)
        #if !os(tvOS)
        Button {
            #if os(iOS)
            UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [
                .localOnly: true, .expirationDate: Date(timeIntervalSince1970: TimeInterval(expiresAt))
            ])
            #elseif os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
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
            } else if let pairing, issued == nil {
                switch pairing.status(in: state) {
                case .waiting:
                    displayCode(pairing.code, expiresAt: pairing.expiresAt)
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
                }.disabled(issued != nil)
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
        let latest: API.Access?
        do {
            latest = try await current.api.access()
        } catch API.Failure.unavailable {
            latest = nil
        } catch API.Failure.expired {
            // A session restored from an older server may not have a device binding yet.
            latest = nil
        }
        // Approval moves a request into the family snapshot. Read it last to avoid missing the transition.
        let state = try await current.snapshot()
        try Task.checkCancellation()
        if let issued, latest?.outgoing.contains(where: { $0.id == issued.id && $0.comparison == nil }) != true {
            self.issued = nil
        }
        if receivedID == nil, let check = latest?.incoming.first { receivedID = check.id }
        access = latest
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
            #if os(tvOS)
            self.error = "palveni.family.failed"
            #else
            self.error = error is PalveniFamilySession.PresenceError ? "palveni.access.authFailed" : "palveni.family.failed"
            #endif
        }
    }
}

#if os(iOS) || os(macOS)
@preconcurrency import AVFoundation
import Vision

private struct AccessScanner: View {
    let finish: @MainActor (String?) -> Void
    @State private var camera = AccessCamera()
    @State private var failed = false
    @State private var completed = false

    var body: some View {
        VStack(spacing: 16) {
            Text("palveni.access.scan").font(.headline)
            if failed {
                Text("palveni.access.noCamera")
                    .multilineTextAlignment(.center)
                    .frame(maxHeight: .infinity)
            } else {
                CameraPreview(session: camera.capture)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .accessibilityHidden(true)
            }
            Button("cancel") { completed = true; finish(nil) }
        }
        .padding()
        #if os(macOS)
        .frame(width: 460, height: 420)
        #endif
        .task {
            guard await AVCaptureDevice.requestAccess(for: .video) else { failed = true; return }
            guard !Task.isCancelled, !completed else { return }
            camera.start { result in
                guard !completed else { return }
                guard let result else { failed = true; return }
                completed = true
                finish(result)
            }
        }
        .onDisappear { completed = true; camera.stop() }
    }
}

// Session configuration, frame inspection and shutdown are serialized on the capture queue.
private final class AccessCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let capture = AVCaptureSession()
    private let queue = DispatchQueue(label: "connect.access.qr")
    private var deliver: (@MainActor @Sendable (String?) -> Void)?
    private var lastFrame = -Double.infinity

    func start(_ deliver: @escaping @MainActor @Sendable (String?) -> Void) {
        queue.async { [self] in
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera), capture.canAddInput(input) else {
                Task { @MainActor in deliver(nil) }
                return
            }
            if capture.canSetSessionPreset(.medium) { capture.sessionPreset = .medium }
            capture.addInput(input)
            guard capture.canAddOutput(output) else {
                capture.removeInput(input)
                Task { @MainActor in deliver(nil) }
                return
            }
            capture.addOutput(output)
            output.setSampleBufferDelegate(self, queue: queue)
            self.deliver = deliver
            capture.startRunning()
            if !capture.isRunning {
                self.deliver = nil
                Task { @MainActor in deliver(nil) }
            }
        }
    }

    func stop() {
        queue.async { [self] in
            deliver = nil
            capture.stopRunning()
            for output in capture.outputs { capture.removeOutput(output) }
            for input in capture.inputs { capture.removeInput(input) }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        guard let deliver, time - lastFrame > 0.2, let frame = CMSampleBufferGetImageBuffer(buffer) else { return }
        lastFrame = time
        let detector = VNDetectBarcodesRequest()
        detector.symbologies = [.qr]
        do { try VNImageRequestHandler(cvPixelBuffer: frame).perform([detector]) } catch { return }
        guard let results = detector.results, results.count == 1,
              let raw = results.first?.payloadStringValue, raw.utf8.count <= 64,
              let code = PalveniFamilyAPI.accessCode(raw) ?? PalveniFamilyAPI.normalizedCode(raw) else { return }
        self.deliver = nil
        Task { @MainActor in deliver(code) }
    }
}

#if os(iOS)
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        let layer = view.layer as? AVCaptureVideoPreviewLayer
        layer?.videoGravity = .resizeAspectFill
        layer?.session = session
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {}
}
#else
private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        view.layer = preview
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
#endif
#endif
