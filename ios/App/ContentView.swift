import Photos
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

private let ferryCanvas = Color(red: 0.03, green: 0.035, blue: 0.03)
private let ferryCard = Color(red: 0.09, green: 0.11, blue: 0.085)
private let ferryLime = Color(red: 0.76, green: 0.99, blue: 0.30)

private struct ToastBanner: Equatable {
    enum Kind { case success, info, error }
    let id = UUID()
    let kind: Kind
    let message: String
    let actionLabel: String?
    let onAction: (() -> Void)?

    static func == (lhs: ToastBanner, rhs: ToastBanner) -> Bool {
        lhs.id == rhs.id
    }
}

struct ContentView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer
    @Binding var incomingJoinBanner: String?

    @State private var selectedTab = 0
    @State private var showScannerFromSend = false
    @State private var showPinFromSend = false

    private var activePendingOffer: PendingIncomingOffer? {
        server.pendingOffers.first
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            SendTabView(
                store: store,
                discovery: discovery,
                server: server,
                onOpenPairQR: { showScannerFromSend = true },
                onOpenPairPIN: { showPinFromSend = true },
                onOpenDevices: { selectedTab = 2 }
            )
            .tabItem { Label("Send", systemImage: "paperplane.fill") }
            .tag(0)

            ReceiveTabView(store: store, server: server)
                .tabItem { Label("Receive", systemImage: "tray.and.arrow.down.fill") }
                .badge(server.pendingOffers.count)
                .tag(1)

            DevicesTabView(store: store, discovery: discovery, server: server)
                .tabItem { Label("Devices", systemImage: "laptopcomputer.and.iphone") }
                .tag(2)
        }
        .overlay(alignment: .top) {
            if let banner = incomingJoinBanner {
                Text(banner)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(ferryLime, in: Capsule())
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    .padding(.top, 8)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            incomingJoinBanner = nil
                        }
                    }
            }
        }
        .sheet(item: Binding(
            get: { activePendingOffer },
            set: { newVal in
                if newVal == nil, let cur = activePendingOffer {
                    server.respondToOffer(id: cur.id, decision: .decline)
                }
            }
        )) { offer in
            IncomingOfferSheet(offer: offer) { decision in
                server.respondToOffer(id: offer.id, decision: decision)
                if decision == .acceptAndTrust {
                    discovery.refresh()
                }
            }
            .presentationDetents([.medium])
            .interactiveDismissDisabled()
        }
        .sheet(isPresented: $showScannerFromSend) {
            QRScannerView { code in
                if let key = try? FleetKey.fromToken(code) {
                    store.setFleetKey(key)
                    server.refreshBonjour()
                    discovery.refresh()
                    incomingJoinBanner = "Paired with My Devices"
                }
            }
        }
        .sheet(isPresented: $showPinFromSend) {
            PinJoinSheet(store: store, discovery: discovery, server: server) { msg in
                incomingJoinBanner = msg
            }
        }
    }
}

// MARK: - Incoming Transfer Approval Sheet (Ask Mode)

private struct IncomingOfferSheet: View {
    let offer: PendingIncomingOffer
    let onDecide: (OfferDecision) -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: iconName)
                    .font(.system(size: 42))
                    .foregroundStyle(ferryLime)
                    .padding(.top, 8)

                VStack(spacing: 6) {
                    Text("\(offer.senderName) wants to send")
                        .font(.headline)
                    Text(offer.summary)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    Text("Destination: \(offer.destinationLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)

                VStack(spacing: 10) {
                    Button {
                        onDecide(.acceptAndTrust)
                    } label: {
                        Text("Accept & Always Trust")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ferryLime)
                    .foregroundStyle(.black)

                    Button {
                        onDecide(.accept)
                    } label: {
                        Text("Accept Once")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive) {
                        onDecide(.decline)
                    } label: {
                        Text("Decline")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
                .padding(.horizontal)

                Text("“Always Trust” pairs your devices once so future transfers send automatically without asking.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .padding(.bottom, 16)
            .navigationTitle("Incoming Transfer")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var iconName: String {
        switch offer.kind {
        case .files: return "doc.badge.arrow.up"
        case .folder: return "folder.badge.plus"
        case .text: return "text.bubble.fill"
        }
    }
}

// MARK: - Send Tab

struct SendTabView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer
    let onOpenPairQR: () -> Void
    let onOpenPairPIN: () -> Void
    let onOpenDevices: () -> Void

    @State private var selectedPeerID: String?
    @State private var destination: FerryDestination = .inbox
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var showTextSheet = false
    @State private var showAddHost = false
    @State private var textDraft = ""
    @State private var manualHostDraft = ""

    @State private var isSending = false
    @State private var waitingForApprovalOn: String?
    @State private var progress: TransferProgress?
    @State private var toast: ToastBanner?

    private var myDevices: [FerryPeer] {
        discovery.peers.filter(\.fleetVerified)
    }

    private var nearbyPeers: [FerryPeer] {
        discovery.peers.filter { !$0.fleetVerified && $0.online }
    }

    private var onlinePeers: [FerryPeer] {
        discovery.peers.filter(\.online)
    }

    private var selectedPeer: FerryPeer? {
        if let id = selectedPeerID, let found = onlinePeers.first(where: { $0.deviceID == id }) {
            return found
        }
        return onlinePeers.first(where: \.canSend) ?? onlinePeers.first
    }

    var body: some View {
        NavigationStack {
            List {
                if let waiting = waitingForApprovalOn {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Waiting for \(waiting) to accept…")
                                    .font(.subheadline.weight(.semibold))
                                Text("Tap “Accept & Trust” there once to auto-accept future sends.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if let prog = progress {
                    Section("Transferring") {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(prog.currentFile).lineLimit(1)
                                Spacer()
                                Text("\(Int(prog.fraction * 100))%").monospacedDigit()
                            }
                            .font(.caption)
                            ProgressView(value: prog.fraction)
                            Text("\(FerryValidation.humanBytes(UInt64(max(0, prog.bytesSent)))) / \(FerryValidation.humanBytes(UInt64(max(0, prog.totalBytes))))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if discovery.peers.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                if discovery.isScanning { ProgressView().controlSize(.small) }
                                Text(discovery.isScanning ? "Scanning LAN & Tailscale…" : "No Ferry devices found")
                                    .foregroundStyle(.secondary)
                            }
                            Text("Make sure Ferry is running on your Mac or Linux computer, or add its Tailscale IP.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    } header: {
                        devicesHeader("Devices")
                    }
                } else {
                    if !myDevices.isEmpty {
                        Section {
                            ForEach(myDevices) { peer in
                                peerRow(peer)
                            }
                        } header: {
                            devicesHeader("My Devices")
                        }
                    }

                    if !nearbyPeers.isEmpty {
                        Section {
                            ForEach(nearbyPeers) { peer in
                                peerRow(peer)
                            }
                        } header: {
                            if myDevices.isEmpty {
                                devicesHeader("Nearby")
                            } else {
                                Text("Nearby")
                            }
                        } footer: {
                            if myDevices.isEmpty {
                                Text("Nearby devices aren’t paired with this iPhone yet. Sending to an Ask device lets you pair with one tap.")
                            }
                        }
                    }
                }

                if let peer = selectedPeer {
                    if peer.accessState == .locked {
                        Section("Pairing Required") {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("\(peer.name) only accepts paired devices", systemImage: "lock.fill")
                                    .font(.subheadline.weight(.semibold))
                                Text("Open Ferry on \(peer.name) to show a QR code or 6-digit PIN, or switch its receive policy to Ask.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 10) {
                                    Button {
                                        onOpenPairQR()
                                    } label: {
                                        Label("Scan QR", systemImage: "qrcode.viewfinder")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(ferryLime)
                                    .foregroundStyle(.black)

                                    Button {
                                        onOpenPairPIN()
                                    } label: {
                                        Label("Enter PIN", systemImage: "number.square")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    .buttonStyle(.bordered)
                                }
                                .padding(.top, 2)
                            }
                            .padding(.vertical, 4)
                        }
                    } else {
                        Section("Destination on \(peer.name)") {
                            Picker("Destination", selection: $destination) {
                                ForEach(peer.options, id: \.self) { opt in
                                    Text(opt.label).tag(opt)
                                }
                            }
                            .pickerStyle(.menu)
                        }

                        Section {
                            PhotosPicker(
                                selection: $photoItems,
                                maxSelectionCount: 50,
                                matching: .any(of: [.images, .videos])
                            ) {
                                Label("Photos & Videos", systemImage: "photo.on.rectangle.angled")
                            }
                            .disabled(isSending)

                            Button { showFileImporter = true } label: {
                                Label("Files", systemImage: "folder.fill")
                            }
                            .disabled(isSending)

                            Button { sendClipboard(to: peer) } label: {
                                Label("Send Clipboard", systemImage: "doc.on.clipboard")
                            }
                            .disabled(isSending)

                            Button { showTextSheet = true } label: {
                                Label("Text or Link", systemImage: "text.bubble")
                            }
                            .disabled(isSending)
                        } header: {
                            Text("Send to \(peer.name)")
                        } footer: {
                            if peer.accessState == .askRequired {
                                Text("\(peer.name) will ask to accept. Choose “Accept & Trust” there once to auto-accept future transfers.")
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ferryCanvas)
            .overlay(alignment: .top) {
                if let toast {
                    ToastBannerView(toast: toast) {
                        self.toast = nil
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: toast)
            .navigationTitle("Ferry")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        discovery.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .refreshable {
                discovery.refresh()
            }
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty, let peer = selectedPeer else { return }
                Task { await sendSelectedPhotos(items, to: peer) }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                guard let peer = selectedPeer else { return }
                switch result {
                case .success(let urls):
                    Task { await sendImportedFiles(urls, to: peer) }
                case .failure(let err):
                    showError(err.localizedDescription)
                }
            }
            .sheet(isPresented: $showTextSheet) {
                NavigationStack {
                    Form {
                        TextEditor(text: $textDraft)
                            .frame(minHeight: 160)
                    }
                    .navigationTitle("Send Text / URL")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showTextSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Send") {
                                let text = textDraft
                                showTextSheet = false
                                textDraft = ""
                                if let peer = selectedPeer {
                                    Task { await sendTextPayload(text, to: peer) }
                                }
                            }
                            .disabled(textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }
            .alert("Add LAN or Tailscale Host", isPresented: $showAddHost) {
                TextField("e.g. 100.65.53.24 or 192.168.50.117", text: $manualHostDraft)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Add") {
                    store.addManualHost(manualHostDraft)
                    manualHostDraft = ""
                    discovery.refresh()
                }
                Button("Cancel", role: .cancel) { manualHostDraft = "" }
            } message: {
                Text("Enter an IP address (port 7337 is assumed unless specified).")
            }
        }
    }

    @ViewBuilder
    private func devicesHeader(_ title: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button("Add IP") { showAddHost = true }
                .font(.caption.weight(.semibold))
        }
    }

    @ViewBuilder
    private func peerRow(_ peer: FerryPeer) -> some View {
        Button {
            guard peer.online else { return }
            selectedPeerID = peer.deviceID
            if !peer.options.contains(destination) {
                destination = .inbox
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: peer.platformIcon)
                    .font(.title3)
                    .foregroundStyle(peerIconColor(peer))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(peer.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(peer.online ? .primary : .secondary)
                        if peer.inviting {
                            Text("PIN OPEN")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(ferryLime.opacity(0.2), in: Capsule())
                                .foregroundStyle(ferryLime)
                        }
                    }
                    HStack(spacing: 5) {
                        Circle()
                            .fill(peerDotColor(peer))
                            .frame(width: 7, height: 7)
                        Text(peerSubtitle(peer))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if peer.online {
                    if peer.accessState == .locked {
                        Image(systemName: "lock.fill")
                            .font(.subheadline)
                            .foregroundStyle(selectedPeer?.id == peer.id ? .orange : .secondary)
                    } else if selectedPeer?.id == peer.id {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(ferryLime)
                    }
                }
            }
        }
        .disabled(!peer.online)
    }

    private func peerIconColor(_ peer: FerryPeer) -> Color {
        guard peer.online else { return .secondary }
        if selectedPeer?.id == peer.id {
            return peer.accessState == .locked ? .orange : ferryLime
        }
        return .primary
    }

    private func peerDotColor(_ peer: FerryPeer) -> Color {
        guard peer.online else { return .gray }
        switch peer.accessState {
        case .trusted: return ferryLime
        case .askRequired, .open: return .cyan
        case .locked: return .orange
        }
    }

    private func peerSubtitle(_ peer: FerryPeer) -> String {
        guard peer.online else { return "Offline · \(peer.host)" }
        return "\(peer.accessState.label) · \(peer.via.label) · \(peer.host)"
    }

    private func showSuccess(_ msg: String) {
        let banner = ToastBanner(kind: .success, message: msg, actionLabel: nil, onAction: nil)
        toast = banner
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
            if toast?.id == banner.id { toast = nil }
        }
    }

    private func showError(_ msg: String, pairAction: Bool = false) {
        toast = ToastBanner(
            kind: .error,
            message: msg,
            actionLabel: pairAction ? "Pair" : nil,
            onAction: pairAction ? onOpenPairQR : nil
        )
    }

    private func adoptTrustedFleetIfPresent(_ token: String?, peerName: String) -> Bool {
        guard let token, let fk = try? FleetKey.fromToken(token) else { return false }
        store.setFleetKey(fk)
        server.refreshBonjour()
        discovery.refresh()
        return true
    }

    private func sendClipboard(to peer: FerryPeer) {
        guard let str = UIPasteboard.general.string, !str.isEmpty else {
            showError("Clipboard is empty")
            return
        }
        Task { await sendTextPayload(str, to: peer) }
    }

    private func sendTextPayload(_ text: String, to peer: FerryPeer) async {
        isSending = true
        toast = nil
        waitingForApprovalOn = nil
        defer {
            isSending = false
            waitingForApprovalOn = nil
        }
        do {
            let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 15)
            let res = try await client.sendText(senderName: store.deviceName, text: text, destination: destination) {
                Task { @MainActor in self.waitingForApprovalOn = peer.name }
            }
            let trusted = adoptTrustedFleetIfPresent(res.receivedFleetToken, peerName: peer.name)
            let base: String
            if res.clipboard {
                base = "Copied to \(peer.name) clipboard"
            } else if let s = res.savedAs {
                base = "Saved to \(peer.name) as \(s)"
            } else {
                base = "Sent text to \(peer.name)"
            }
            showSuccess(trusted ? "\(base) · Added to My Devices" : base)
        } catch let err as FerryClientError {
            if case .pairingRequired = err {
                showError(err.localizedDescription, pairAction: true)
            } else {
                showError(err.localizedDescription)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func sendImportedFiles(_ urls: [URL], to peer: FerryPeer) async {
        isSending = true
        toast = nil
        progress = nil
        waitingForApprovalOn = nil
        defer {
            isSending = false
            progress = nil
            waitingForApprovalOn = nil
        }

        var tempCopies: [URL] = []
        defer {
            for u in tempCopies { try? FileManager.default.removeItem(at: u) }
        }

        do {
            var uploads: [FerryUploadFile] = []
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let name = url.lastPathComponent
                let dst = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-up-\(UUID().uuidString)-\(name)")
                try FileManager.default.copyItem(at: url, to: dst)
                tempCopies.append(dst)
                let attrs = try FileManager.default.attributesOfItem(atPath: dst.path)
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                uploads.append(FerryUploadFile(url: dst, filename: name, size: size))
            }

            let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 30)
            let res = try await client.sendFiles(
                senderName: store.deviceName,
                files: uploads,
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
            let trusted = adoptTrustedFleetIfPresent(res.receivedFleetToken, peerName: peer.name)
            let base = res.saved.count == 1
                ? "Sent \(res.saved[0].savedAs) → \(peer.name)"
                : "Sent \(res.saved.count) files → \(peer.name)"
            showSuccess(trusted ? "\(base) · Added to My Devices" : base)
        } catch let err as FerryClientError {
            if case .pairingRequired = err {
                showError(err.localizedDescription, pairAction: true)
            } else {
                showError(err.localizedDescription)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func sendSelectedPhotos(_ items: [PhotosPickerItem], to peer: FerryPeer) async {
        isSending = true
        toast = nil
        progress = nil
        waitingForApprovalOn = nil
        defer {
            photoItems = []
            isSending = false
            progress = nil
            waitingForApprovalOn = nil
        }

        var tempCopies: [URL] = []
        defer {
            for u in tempCopies { try? FileManager.default.removeItem(at: u) }
        }

        do {
            var uploads: [FerryUploadFile] = []
            for (idx, item) in items.enumerated() {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let name = "IMG_\(Int(Date().timeIntervalSince1970))_\(idx + 1).\(ext)"
                let dst = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-photo-\(UUID().uuidString).\(ext)")
                try data.write(to: dst)
                tempCopies.append(dst)
                uploads.append(FerryUploadFile(url: dst, filename: name, size: UInt64(data.count)))
            }
            guard !uploads.isEmpty else { return }

            let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 30)
            let res = try await client.sendFiles(
                senderName: store.deviceName,
                files: uploads,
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
            let trusted = adoptTrustedFleetIfPresent(res.receivedFleetToken, peerName: peer.name)
            let base = "Sent \(res.saved.count) photo(s) → \(peer.name)"
            showSuccess(trusted ? "\(base) · Added to My Devices" : base)
        } catch let err as FerryClientError {
            if case .pairingRequired = err {
                showError(err.localizedDescription, pairAction: true)
            } else {
                showError(err.localizedDescription)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }
}

private struct ToastBannerView: View {
    let toast: ToastBanner
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(iconColor)
            Text(toast.message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(3)
            Spacer(minLength: 4)
            if let label = toast.actionLabel, let act = toast.onAction {
                Button(label) {
                    onDismiss()
                    act()
                }
                .font(.caption.weight(.bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ferryLime, in: Capsule())
                .foregroundStyle(.black)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(bgColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(borderColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
    }

    private var icon: String {
        switch toast.kind {
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch toast.kind {
        case .success: return ferryLime
        case .info: return .cyan
        case .error: return .orange
        }
    }

    private var bgColor: Color {
        switch toast.kind {
        case .error: return Color(red: 0.20, green: 0.08, blue: 0.08)
        default: return Color(red: 0.11, green: 0.14, blue: 0.10)
        }
    }

    private var borderColor: Color {
        switch toast.kind {
        case .error: return .orange.opacity(0.45)
        default: return ferryLime.opacity(0.35)
        }
    }
}

// MARK: - Receive Tab

struct ReceiveTabView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var server: FerryServer

    @State private var previewURL: URL?
    @State private var saveToast: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(server.isRunning ? ferryLime : .red)
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(server.isRunning ? "Ready to Receive (\(store.policy.shortName))" : "Receiver Stopped")
                                .font(.headline)
                            Text(server.localIPs.isEmpty ? server.statusMessage : "\(server.localIPs.joined(separator: " · ")) :\(server.port)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(server.isRunning ? "Stop" : "Start") {
                            if server.isRunning { server.stop() } else { server.start() }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)
                    if let err = server.lastError {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }
                } footer: {
                    Text("Keep Ferry open to receive on iPhone. Received files are also directly accessible in the Files app under On My iPhone → Ferry.")
                }

                if let toast = saveToast {
                    Section {
                        Label(toast, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(ferryLime)
                            .font(.subheadline)
                    }
                }

                Section("Received (\(store.state.received.count))") {
                    if store.state.received.isEmpty {
                        Text("Nothing received yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.state.received) { rec in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Image(systemName: iconFor(rec))
                                        .foregroundStyle(ferryLime)
                                    Text(rec.title)
                                        .font(.body.weight(.medium))
                                        .lineLimit(2)
                                    Spacer()
                                    if rec.isTemporary {
                                        Text("TEMP")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(ferryLime.opacity(0.2), in: Capsule())
                                            .foregroundStyle(ferryLime)
                                    }
                                }
                                HStack {
                                    Text("From \(rec.senderName) · \(FerryValidation.humanBytes(rec.size))")
                                    Spacer()
                                    Text(rec.timestamp, style: .relative)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)

                                HStack(spacing: 12) {
                                    if let text = rec.textContent {
                                        Button("Copy") {
                                            UIPasteboard.general.string = text
                                            saveToast = "Copied to clipboard"
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                    if let rel = rec.relativePath {
                                        let fullURL = FerryStore.documentsDirectory.appendingPathComponent(rel)
                                        if rec.kind == "file" {
                                            Button("Preview") { previewURL = fullURL }
                                                .buttonStyle(.bordered)
                                                .controlSize(.small)
                                            if isImageOrVideo(fullURL) {
                                                Button("Save to Photos") {
                                                    saveToPhotos(url: fullURL)
                                                }
                                                .buttonStyle(.bordered)
                                                .controlSize(.small)
                                            }
                                            ShareLink(item: fullURL) {
                                                Text("Share")
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    }
                                }
                                .padding(.top, 2)
                            }
                            .padding(.vertical, 4)
                            .swipeActions {
                                Button(role: .destructive) {
                                    if let rel = rec.relativePath {
                                        try? FileManager.default.removeItem(
                                            at: FerryStore.documentsDirectory.appendingPathComponent(rel)
                                        )
                                    }
                                    store.removeReceived(id: rec.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ferryCanvas)
            .navigationTitle("Receive")
            .quickLookPreview($previewURL)
        }
    }

    private func iconFor(_ rec: ReceivedRecord) -> String {
        switch rec.kind {
        case "folder": return "folder.fill"
        case "text": return "text.quote"
        default: return "doc.fill"
        }
    }

    private func isImageOrVideo(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "mov", "mp4", "m4v"].contains(ext)
    }

    private func saveToPhotos(url: URL) {
        let ext = url.pathExtension.lowercased()
        let isVideo = ["mov", "mp4", "m4v"].contains(ext)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in saveToast = "Photo Library permission denied" }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                if isVideo {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
                }
            }) { ok, err in
                Task { @MainActor in
                    saveToast = ok ? "Saved to Photos" : (err?.localizedDescription ?? "Save failed")
                }
            }
        }
    }
}

// MARK: - Devices & Pairing Tab

struct DevicesTabView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer

    @State private var showScanner = false
    @State private var showTokenAlert = false
    @State private var showPinSheet = false
    @State private var showInviteSheet = false
    @State private var showRenameAlert = false
    @State private var tokenDraft = ""
    @State private var renameDraft = ""
    @State private var toast: ToastBanner?

    var body: some View {
        NavigationStack {
            List {
                Section("This iPhone") {
                    HStack {
                        Text("Name")
                        Spacer()
                        Button(store.deviceName) {
                            renameDraft = store.deviceName
                            showRenameAlert = true
                        }
                    }
                    Picker("Receive Policy", selection: Binding(
                        get: { store.policy },
                        set: { newPol in
                            store.setPolicy(newPol)
                            server.refreshBonjour()
                        }
                    )) {
                        ForEach(FerryPolicy.allCases) { pol in
                            Text(pol.displayName).tag(pol)
                        }
                    }
                    HStack {
                        Text("Device ID")
                        Spacer()
                        Text(String(store.deviceID.prefix(12)))
                            .font(.body.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    if let fk = store.fleetKey {
                        HStack {
                            Label("Paired", systemImage: "checkmark.shield.fill")
                                .foregroundStyle(ferryLime)
                            Spacer()
                            Text(String(fk.fleetID.prefix(12)))
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        HStack {
                            Label("Not paired yet", systemImage: "shield")
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    }

                    Button { showScanner = true } label: {
                        Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                    }
                    Button { showPinSheet = true } label: {
                        Label("Enter 6-Digit PIN", systemImage: "number.square")
                    }
                    Button {
                        server.openInvite(minutes: 5)
                        showInviteSheet = true
                    } label: {
                        Label("Show QR Code & PIN for Another Device", systemImage: "qrcode")
                    }
                    Button { showTokenAlert = true } label: {
                        Label("Paste Pair Link", systemImage: "key.fill")
                    }
                } header: {
                    Text("My Devices (Auto-Accept)")
                } footer: {
                    Text("Pairing links your Mac, Linux, and iPhone with one shared key so they accept transfers automatically without prompts. You can also pair automatically by tapping “Accept & Always Trust” on your first transfer.")
                }

                if !store.state.manualHosts.isEmpty {
                    Section("Manual / Tailscale Hosts") {
                        ForEach(store.state.manualHosts, id: \.self) { host in
                            Text(host).font(.body.monospaced())
                                .swipeActions {
                                    Button(role: .destructive) {
                                        store.removeManualHost(host)
                                        discovery.refresh()
                                    } label: {
                                        Label("Remove", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ferryCanvas)
            .overlay(alignment: .top) {
                if let toast {
                    ToastBannerView(toast: toast) {
                        self.toast = nil
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: toast)
            .navigationTitle("Devices")
            .sheet(isPresented: $showScanner) {
                QRScannerView { code in
                    joinWithToken(code)
                }
            }
            .alert("Paste Pair Link", isPresented: $showTokenAlert) {
                TextField("ferry://join?v=2&k=...", text: $tokenDraft)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Pair") {
                    joinWithToken(tokenDraft)
                    tokenDraft = ""
                }
                Button("Cancel", role: .cancel) { tokenDraft = "" }
            }
            .alert("Rename This Device", isPresented: $showRenameAlert) {
                TextField("Device name", text: $renameDraft)
                Button("Save") {
                    store.setDeviceName(renameDraft)
                    server.refreshBonjour()
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $showPinSheet) {
                PinJoinSheet(store: store, discovery: discovery, server: server) { msg in
                    showSuccess(msg)
                }
            }
            .sheet(isPresented: $showInviteSheet, onDismiss: { server.closeInvite() }) {
                NavigationStack {
                    VStack(spacing: 20) {
                        if let fk = store.fleetKey {
                            if let img = QRImage.render(fk.token) {
                                Image(uiImage: img)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 220, height: 220)
                                    .padding(12)
                                    .background(.white, in: RoundedRectangle(cornerRadius: 16))
                            }
                            if let pin = server.activeInvitePin {
                                VStack(spacing: 4) {
                                    Text("6-Digit LAN PIN")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text("\(pin.prefix(3))-\(pin.suffix(3))")
                                        .font(.system(size: 36, weight: .bold, design: .monospaced))
                                        .foregroundStyle(ferryLime)
                                }
                            }
                            Button("Copy Pair Link") {
                                UIPasteboard.general.string = fk.token
                                showSuccess("Pair link copied")
                            }
                            .buttonStyle(.borderedProminent)
                            .foregroundStyle(.black)
                        }
                    }
                    .padding()
                    .navigationTitle("Pair Another Device")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showInviteSheet = false }
                        }
                    }
                }
            }
        }
    }

    private func showSuccess(_ msg: String) {
        let banner = ToastBanner(kind: .success, message: msg, actionLabel: nil, onAction: nil)
        toast = banner
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
            if toast?.id == banner.id { toast = nil }
        }
    }

    private func joinWithToken(_ raw: String) {
        do {
            let key = try FleetKey.fromToken(raw)
            store.setFleetKey(key)
            server.refreshBonjour()
            discovery.refresh()
            showSuccess("Paired with My Devices")
        } catch {
            toast = ToastBanner(kind: .error, message: error.localizedDescription, actionLabel: nil, onAction: nil)
        }
    }
}

// MARK: - Reusable 6-Digit PIN Join Sheet

private struct PinJoinSheet: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer
    let onPaired: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pinDraft = ""
    @State private var pinHostDraft = ""
    @State private var isJoining = false
    @State private var errorMsg: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("6-Digit PIN shown on your Mac or Linux device") {
                    TextField("123-456", text: $pinDraft)
                        .keyboardType(.numberPad)
                        .font(.title2.monospaced())
                }
                Section("Optional Host (leave blank to auto-discover)") {
                    TextField("e.g. 192.168.50.10 or 100.77.61.100", text: $pinHostDraft)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                if isJoining {
                    HStack { ProgressView(); Text("Pairing…") }
                }
                if let err = errorMsg {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.subheadline)
                }
            }
            .navigationTitle("Pair via PIN")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pair") {
                        Task { await performPinJoin() }
                    }
                    .disabled(isJoining || pinDraft.filter(\.isNumber).count != 6)
                }
            }
        }
    }

    private func performPinJoin() async {
        isJoining = true
        errorMsg = nil
        defer { isJoining = false }

        do {
            let targetHost: String
            let targetPort: UInt16
            let manual = pinHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !manual.isEmpty {
                if let colon = manual.lastIndex(of: ":"), let p = UInt16(manual[manual.index(after: colon)...]) {
                    targetHost = String(manual[..<colon])
                    targetPort = p
                } else {
                    targetHost = manual
                    targetPort = FerryConstants.defaultPort
                }
            } else {
                discovery.refresh()
                try await Task.sleep(nanoseconds: 800_000_000)
                guard let inv = discovery.peers.first(where: { $0.online && $0.inviting }) else {
                    throw NSError(
                        domain: "FerryJoin",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "No inviting device found on your network. Open Pair Device in Ferry on your Mac (or run 'ferry invite' on Linux) first."]
                    )
                }
                targetHost = inv.host
                targetPort = inv.port
            }

            let client = FerryClient(host: targetHost, port: targetPort, deviceID: store.deviceID, fleetKey: nil, timeout: 10)
            let fk = try await client.joinViaPin(myName: store.deviceName, pin: pinDraft)
            store.setFleetKey(fk)
            server.refreshBonjour()
            discovery.refresh()
            onPaired("Paired with My Devices")
            dismiss()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}
