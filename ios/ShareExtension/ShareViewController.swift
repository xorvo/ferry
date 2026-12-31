import SwiftUI
import UIKit
import UniformTypeIdentifiers

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let host = UIHostingController(
            rootView: ShareExtensionView(
                extensionItems: items,
                onDismiss: { [weak self] in
                    self?.extensionContext?.completeRequest(returningItems: nil)
                }
            )
            .preferredColorScheme(.dark)
            .tint(Color(red: 0.76, green: 0.99, blue: 0.30))
        )
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
    }
}

private struct ShareExtensionView: View {
    let extensionItems: [NSExtensionItem]
    let onDismiss: () -> Void

    @StateObject private var store = FerryStore.shared
    @StateObject private var discovery = FerryDiscovery(store: FerryStore.shared)

    @State private var stagedFiles: [FerryUploadFile] = []
    @State private var sharedText: String?
    @State private var isPreparing = true
    @State private var isSending = false
    @State private var waitingForApprovalOn: String?
    @State private var progress: TransferProgress?
    @State private var destination: FerryDestination = .inbox
    @State private var statusText: String?
    @State private var errorText: String?

    private var onlinePeers: [FerryPeer] {
        discovery.peers.filter(\.online)
    }

    private var myDevices: [FerryPeer] {
        onlinePeers.filter(\.fleetVerified)
    }

    private var nearbyPeers: [FerryPeer] {
        onlinePeers.filter { !$0.fleetVerified }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Payload") {
                    if isPreparing {
                        HStack { ProgressView(); Text("Preparing shared items…") }
                    } else if !stagedFiles.isEmpty {
                        let total = stagedFiles.reduce(UInt64(0)) { $0 + $1.size }
                        Label(
                            stagedFiles.count == 1
                                ? "\(stagedFiles[0].filename) (\(FerryValidation.humanBytes(total)))"
                                : "\(stagedFiles.count) files (\(FerryValidation.humanBytes(total)))",
                            systemImage: "doc.fill"
                        )
                    } else if let text = sharedText {
                        Label(String(text.prefix(100)), systemImage: "text.bubble")
                    } else {
                        Text("No supported files or text found.")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Destination") {
                    Picker("Destination", selection: $destination) {
                        Text("Inbox").tag(FerryDestination.inbox)
                        ForEach(FerryLifetime.allCases) { lt in
                            Text(lt.label).tag(FerryDestination.temporary(lt))
                        }
                    }
                    .pickerStyle(.menu)
                }

                if let waiting = waitingForApprovalOn {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Waiting for \(waiting) to accept…")
                                .font(.subheadline)
                        }
                    }
                }

                if let prog = progress {
                    Section("Sending") {
                        ProgressView(value: prog.fraction)
                        Text("\(prog.currentFile) · \(Int(prog.fraction * 100))%")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let ok = statusText {
                    Section { Label(ok, systemImage: "checkmark.circle.fill") }
                }
                if let err = errorText {
                    Section { Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                }

                if onlinePeers.isEmpty {
                    Section("Send To") {
                        HStack {
                            if discovery.isScanning { ProgressView().controlSize(.small) }
                            Text(discovery.isScanning ? "Searching nearby Ferry devices…" : "No online Ferry devices")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    if !myDevices.isEmpty {
                        Section("My Devices") {
                            ForEach(myDevices) { peer in sharePeerRow(peer) }
                        }
                    }
                    if !nearbyPeers.isEmpty {
                        Section("Nearby") {
                            ForEach(nearbyPeers) { peer in sharePeerRow(peer) }
                        }
                    }
                }
            }
            .navigationTitle("Send with Ferry")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cleanup()
                        onDismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { discovery.refresh() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .task {
                store.reload()
                discovery.start()
                await prepareSharedItems()
            }
            .onDisappear {
                discovery.stop()
                cleanup()
            }
        }
    }

    private func prepareSharedItems() async {
        defer { isPreparing = false }
        var files: [FerryUploadFile] = []
        var textParts: [String] = []

        for item in extensionItems {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                   let url = await loadURL(provider, typeID: UTType.fileURL.identifier) {
                    if let f = copyToTemp(url: url) { files.append(f) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier),
                          let url = await loadFileRepresentation(provider, typeID: UTType.movie.identifier, fallbackExt: "mov") {
                    if let f = wrapTemp(url: url) { files.append(f) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                          let url = await loadFileRepresentation(provider, typeID: UTType.image.identifier, fallbackExt: "jpg") {
                    if let f = wrapTemp(url: url) { files.append(f) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                          let url = await loadURL(provider, typeID: UTType.url.identifier) {
                    if url.isFileURL {
                        if let f = copyToTemp(url: url) { files.append(f) }
                    } else {
                        textParts.append(url.absoluteString)
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          let txt = await loadString(provider) {
                    textParts.append(txt)
                }
            }
        }

        stagedFiles = files
        if files.isEmpty && !textParts.isEmpty {
            sharedText = textParts.joined(separator: "\n")
        }
    }

    @ViewBuilder
    private func sharePeerRow(_ peer: FerryPeer) -> some View {
        Button {
            Task { await send(to: peer) }
        } label: {
            HStack {
                Image(systemName: peer.platformIcon)
                    .foregroundStyle(peer.canSend ? .primary : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(peer.canSend ? .primary : .secondary)
                    Text("\(peer.accessState.label) · \(peer.via.label)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: peer.canSend ? "paperplane.fill" : "lock.fill")
                    .foregroundStyle(peer.canSend ? .accentColor : .orange)
            }
        }
        .disabled(!peer.canSend || isPreparing || isSending || (stagedFiles.isEmpty && sharedText == nil))
    }

    private func send(to peer: FerryPeer) async {
        isSending = true
        errorText = nil
        waitingForApprovalOn = nil
        defer {
            isSending = false
            waitingForApprovalOn = nil
        }
        do {
            let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 30)
            var receivedToken: String?
            if !stagedFiles.isEmpty {
                let res = try await client.sendFiles(
                    senderName: store.deviceName,
                    files: stagedFiles,
                    destination: destination,
                    onWaitingForApproval: {
                        Task { @MainActor in self.waitingForApprovalOn = peer.name }
                    },
                    onProgress: { prog in
                        Task { @MainActor in
                            self.waitingForApprovalOn = nil
                            self.progress = prog
                        }
                    }
                )
                receivedToken = res.receivedFleetToken
                statusText = "Sent \(res.saved.count) file(s) to \(peer.name)"
            } else if let text = sharedText {
                let res = try await client.sendText(senderName: store.deviceName, text: text, destination: destination) {
                    Task { @MainActor in self.waitingForApprovalOn = peer.name }
                }
                receivedToken = res.receivedFleetToken
                statusText = "Sent text to \(peer.name)"
            }
            if let tok = receivedToken, let fk = try? FleetKey.fromToken(tok) {
                store.setFleetKey(fk)
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            cleanup()
            onDismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func cleanup() {
        for f in stagedFiles {
            try? FileManager.default.removeItem(at: f.url)
        }
    }

    private func copyToTemp(url: URL) -> FerryUploadFile? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-share-\(UUID().uuidString)-\(name)")
        guard (try? FileManager.default.copyItem(at: url, to: dst)) != nil else { return nil }
        return wrapTemp(url: dst, overrideName: name)
    }

    private func wrapTemp(url: URL, overrideName: String? = nil) -> FerryUploadFile? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else { return nil }
        return FerryUploadFile(url: url, filename: overrideName ?? url.lastPathComponent, size: size)
    }

    private func loadURL(_ provider: NSItemProvider, typeID: String) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: typeID, options: nil) { item, _ in
                cont.resume(returning: item as? URL)
            }
        }
    }

    private func loadString(_ provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                cont.resume(returning: item as? String)
            }
        }
    }

    private func loadFileRepresentation(_ provider: NSItemProvider, typeID: String, fallbackExt: String) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, _ in
                guard let url else { cont.resume(returning: nil); return }
                let ext = url.pathExtension.isEmpty ? fallbackExt : url.pathExtension
                let name = url.lastPathComponent.isEmpty ? "Shared.\(ext)" : url.lastPathComponent
                let dst = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-share-\(UUID().uuidString)-\(name)")
                do {
                    try FileManager.default.copyItem(at: url, to: dst)
                    cont.resume(returning: dst)
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
    }
}
