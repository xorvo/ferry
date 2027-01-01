import ImageIO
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
            .tint(FerryTheme.lime)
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var store = FerryStore.shared
    @StateObject private var discovery = FerryDiscovery(store: FerryStore.shared)

    @State private var stagedFiles: [FerryUploadFile] = []
    @State private var tempURLsToDelete: [URL] = []
    @State private var scopedURLsToRelease: [URL] = []
    @State private var sharedText: String?
    @State private var previewImage: UIImage?
    @State private var isPreparing = true
    @State private var isSending = false
    @State private var activeClient: FerryClient?
    @State private var activeTask: Task<Void, Never>?
    @State private var waitingForApprovalOn: String?
    @State private var progress: TransferProgress?
    @State private var selectedPeerID: String?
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

    private var selectedPeer: FerryPeer? {
        if let id = selectedPeerID, let found = onlinePeers.first(where: { $0.deviceID == id }) {
            return found
        }
        if let last = store.state.lastPeerID, let found = onlinePeers.first(where: { $0.deviceID == last && $0.canSend }) {
            return found
        }
        return onlinePeers.first(where: \.canSend) ?? onlinePeers.first
    }

    private var hasPayload: Bool {
        !stagedFiles.isEmpty || sharedText != nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    payloadCard

                    if let waiting = waitingForApprovalOn {
                        HStack(spacing: 10) {
                            ProgressView().tint(FerryTheme.cyan)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Waiting for \(waiting) to accept…")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(FerryTheme.ink)
                                Text("Tap Accept & Always Trust there once to auto-accept.")
                                    .font(.caption)
                                    .foregroundStyle(FerryTheme.sub)
                            }
                            Spacer()
                            Button("Cancel") { cancelActive() }
                                .font(.caption.weight(.bold))
                                .foregroundStyle(FerryTheme.amber)
                        }
                        .padding(14)
                        .background(FerryTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    if let prog = progress {
                        FerryProgressCard(
                            title: prog.totalItems > 1 ? "Sending \(prog.itemIndex + 1) of \(prog.totalItems)" : "Sending",
                            subtitle: prog.currentFile,
                            fraction: prog.fraction,
                            detailLeft: "\(FerryValidation.humanBytes(UInt64(max(0, prog.bytesSent)))) / \(FerryValidation.humanBytes(UInt64(max(0, prog.totalBytes))))",
                            detailRight: [prog.speedText, prog.etaText].compactMap { $0 }.joined(separator: " · "),
                            onCancel: cancelActive
                        )
                    }

                    if let ok = statusText {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(FerryTheme.lime)
                            Text(ok)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(FerryTheme.ink)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(FerryTheme.surfaceSelected, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FerryTheme.lime.opacity(0.4), lineWidth: 1))
                    }

                    if let err = errorText {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(FerryTheme.amber)
                            Text(err)
                                .font(.subheadline)
                                .foregroundStyle(FerryTheme.ink)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color(red: 0.20, green: 0.10, blue: 0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }

                    // Devices list
                    if onlinePeers.isEmpty {
                        HStack(spacing: 12) {
                            if discovery.isScanning { ProgressView().tint(FerryTheme.lime) }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(discovery.isScanning ? "Searching nearby Ferry devices…" : "No online Ferry devices")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(FerryTheme.ink)
                                Text("Open Ferry on your Mac or Linux computer on the same LAN or Tailscale.")
                                    .font(.caption)
                                    .foregroundStyle(FerryTheme.sub)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else {
                        if !myDevices.isEmpty {
                            sectionTitle("My Devices")
                            VStack(spacing: 8) {
                                ForEach(myDevices) { peer in sharePeerRow(peer) }
                            }
                        }
                        if !nearbyPeers.isEmpty {
                            sectionTitle("Nearby")
                            VStack(spacing: 8) {
                                ForEach(nearbyPeers) { peer in sharePeerRow(peer) }
                            }
                        }
                    }

                    // Live destination chips for the selected peer
                    if let peer = selectedPeer, peer.canSend {
                        sectionTitle("Destination on \(peer.name)")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(peer.options, id: \.self) { opt in
                                    let active = destination == opt
                                    Button {
                                        FerryHaptics.selection()
                                        destination = opt
                                        store.setPreferredDestination(opt, for: peer.deviceID)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: opt.isTemporary ? "clock" : (opt == .inbox ? "tray.fill" : "folder.fill"))
                                                .font(.caption2.weight(.semibold))
                                            Text(opt.chipLabel)
                                                .font(.caption.weight(.bold))
                                        }
                                        .foregroundStyle(active ? .black : FerryTheme.ink)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(active ? FerryTheme.lime : FerryTheme.surface, in: Capsule())
                                        .overlay(Capsule().stroke(active ? Color.clear : FerryTheme.hairline, lineWidth: 1))
                                    }
                                    .buttonStyle(FerryPressButtonStyle(pressedScale: 0.96))
                                }
                            }
                        }

                        Button {
                            FerryHaptics.medium()
                            activeTask = Task { await send(to: peer) }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "paperplane.fill")
                                Text("Send to \(peer.name) · \(destination.chipLabel)")
                                    .font(.body.weight(.bold))
                            }
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(FerryTheme.lime, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(FerryPressButtonStyle())
                        .disabled(isPreparing || isSending || !hasPayload)
                        .opacity((isPreparing || isSending || !hasPayload) ? 0.5 : 1.0)
                        .padding(.top, 4)
                    }
                }
                .padding(16)
                .animation(reduceMotion ? .easeOut(duration: 0.15) : FerryTheme.uiSpring, value: selectedPeer?.id)
            }
            .background(FerryTheme.canvas.ignoresSafeArea())
            .navigationTitle("Send with Ferry")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelActive()
                        cleanup()
                        onDismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        FerryHaptics.tap()
                        discovery.refresh()
                    } label: {
                        if discovery.isScanning {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
            }
            .onChange(of: selectedPeer?.id) { _, _ in
                guard let peer = selectedPeer else { return }
                let pref = store.preferredDestination(for: peer.deviceID)
                destination = peer.options.contains(pref) ? pref : .inbox
            }
            .task {
                store.reload()
                discovery.start()
                await prepareSharedItems()
            }
            .onDisappear {
                cancelActive()
                discovery.stop()
                cleanup()
            }
        }
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.6)
            .foregroundStyle(FerryTheme.sub)
            .padding(.horizontal, 4)
    }

    private var payloadCard: some View {
        HStack(spacing: 12) {
            if let img = previewImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(FerryTheme.lime.opacity(0.14))
                    .frame(width: 48, height: 48)
                    .overlay(
                        Image(systemName: !stagedFiles.isEmpty ? "doc.fill" : "text.bubble.fill")
                            .font(.title3)
                            .foregroundStyle(FerryTheme.lime)
                    )
            }

            VStack(alignment: .leading, spacing: 2) {
                if isPreparing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing shared items…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(FerryTheme.ink)
                    }
                } else if !stagedFiles.isEmpty {
                    let total = stagedFiles.reduce(UInt64(0)) { $0 + $1.size }
                    Text(stagedFiles.count == 1 ? stagedFiles[0].filename : "\(stagedFiles.count) files ready")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FerryTheme.ink)
                        .lineLimit(1)
                    Text(FerryValidation.humanBytes(total))
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                } else if let text = sharedText {
                    Text(String(text.prefix(90)))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FerryTheme.ink)
                        .lineLimit(2)
                    Text("Text · \(FerryValidation.humanBytes(UInt64(text.utf8.count)))")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                } else {
                    Text("No supported files or text found.")
                        .font(.subheadline)
                        .foregroundStyle(FerryTheme.sub)
                }
            }
            Spacer()
        }
        .padding(14)
        .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(FerryTheme.hairline, lineWidth: 1))
    }

    @ViewBuilder
    private func sharePeerRow(_ peer: FerryPeer) -> some View {
        let isSelected = selectedPeer?.id == peer.id
        Button {
            guard peer.canSend else {
                FerryHaptics.warning()
                errorText = "\(peer.name) requires pairing. Open the Ferry app to scan its QR or enter a PIN."
                return
            }
            FerryHaptics.selection()
            selectedPeerID = peer.deviceID
            store.setLastPeerID(peer.deviceID)
            let pref = store.preferredDestination(for: peer.deviceID)
            destination = peer.options.contains(pref) ? pref : .inbox
        } label: {
            HStack(spacing: 12) {
                FerryPeerAvatar(peer: peer, isSelected: isSelected)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(peer.canSend ? FerryTheme.ink : FerryTheme.sub)
                    Text("\(peer.accessState.label) · \(peer.via.label)")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                }
                Spacer()
                if !peer.canSend {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(FerryTheme.amber)
                } else if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(FerryTheme.lime)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(isSelected ? FerryTheme.surfaceSelected : FerryTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(isSelected ? FerryTheme.lime.opacity(0.55) : FerryTheme.hairline, lineWidth: isSelected ? 1.25 : 1)
            )
        }
        .buttonStyle(FerryPressButtonStyle())
    }

    private func cancelActive() {
        activeClient?.cancel()
        activeTask?.cancel()
        activeClient = nil
        waitingForApprovalOn = nil
        progress = nil
        isSending = false
    }

    private func prepareSharedItems() async {
        defer { isPreparing = false }
        var files: [FerryUploadFile] = []
        var textParts: [String] = []

        for item in extensionItems {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                   let url = await loadURL(provider, typeID: UTType.fileURL.identifier) {
                    if let f = await stageOrAccessFile(url: url) { files.append(f) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier),
                          let url = await loadFileRepresentation(provider, typeID: UTType.movie.identifier, fallbackExt: "mov") {
                    tempURLsToDelete.append(url)
                    if let f = wrapTemp(url: url) { files.append(f) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                          let url = await loadFileRepresentation(provider, typeID: UTType.image.identifier, fallbackExt: "jpg") {
                    tempURLsToDelete.append(url)
                    if let f = wrapTemp(url: url) { files.append(f) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                          let url = await loadURL(provider, typeID: UTType.url.identifier) {
                    if url.isFileURL {
                        if let f = await stageOrAccessFile(url: url) { files.append(f) }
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
        if let firstImg = files.first(where: { ["jpg", "jpeg", "png", "heic", "heif", "webp"].contains($0.url.pathExtension.lowercased()) }) {
            previewImage = makeThumbnail(url: firstImg.url)
        }
        if files.isEmpty && !textParts.isEmpty {
            sharedText = textParts.joined(separator: "\n")
        }
    }

    private func makeThumbnail(url: URL) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 144,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func send(to peer: FerryPeer) async {
        isSending = true
        errorText = nil
        waitingForApprovalOn = nil
        let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 120)
        activeClient = client
        defer {
            activeClient = nil
            isSending = false
            waitingForApprovalOn = nil
        }
        do {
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
                statusText = "Sent \(res.saved.count) file(s) → \(peer.name)"
            } else if let text = sharedText {
                let res = try await client.sendText(senderName: store.deviceName, text: text, destination: destination) {
                    Task { @MainActor in self.waitingForApprovalOn = peer.name }
                }
                receivedToken = res.receivedFleetToken
                statusText = "Sent text → \(peer.name)"
            }
            if let tok = receivedToken, let fk = try? FleetKey.fromToken(tok) {
                store.setFleetKey(fk)
            }
            FerryHaptics.success()
            try? await Task.sleep(nanoseconds: 650_000_000)
            cleanup()
            onDismiss()
        } catch let err as FerryClientError where err == .cancelled {
            errorText = nil
        } catch {
            FerryHaptics.error()
            errorText = error.localizedDescription
        }
    }

    private func cleanup() {
        for u in tempURLsToDelete {
            try? FileManager.default.removeItem(at: u)
        }
        tempURLsToDelete.removeAll()
        for u in scopedURLsToRelease {
            u.stopAccessingSecurityScopedResource()
        }
        scopedURLsToRelease.removeAll()
    }

    private func stageOrAccessFile(url: URL) async -> FerryUploadFile? {
        if url.startAccessingSecurityScopedResource() {
            scopedURLsToRelease.append(url)
        }
        let name = url.lastPathComponent
        let fd = open(url.path, O_RDONLY)
        if fd >= 0 {
            close(fd)
            return wrapTemp(url: url, overrideName: name)
        }
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-share-\(UUID().uuidString)-\(name)")
        let copied = await Task.detached(priority: .userInitiated) {
            (try? FileManager.default.copyItem(at: url, to: dst)) != nil
        }.value
        guard copied else { return nil }
        tempURLsToDelete.append(dst)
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

private extension FerryClientError {
    static func == (lhs: FerryClientError, rhs: FerryClientError) -> Bool {
        if case .cancelled = lhs, case .cancelled = rhs { return true }
        return false
    }
}
