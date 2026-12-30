import Photos
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

private let ferryCanvas = Color(red: 0.03, green: 0.035, blue: 0.03)
private let ferryCard = Color(red: 0.09, green: 0.11, blue: 0.085)
private let ferryLime = Color(red: 0.76, green: 0.99, blue: 0.30)

struct ContentView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer
    @Binding var incomingJoinBanner: String?

    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            SendTabView(store: store, discovery: discovery, onOpenFleet: { selectedTab = 2 })
                .tabItem { Label("Send", systemImage: "paperplane.fill") }
                .tag(0)

            ReceiveTabView(store: store, server: server)
                .tabItem { Label("Receive", systemImage: "tray.and.arrow.down.fill") }
                .tag(1)

            FleetTabView(store: store, discovery: discovery, server: server)
                .tabItem { Label("Fleet", systemImage: "network") }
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
                    .padding(.top, 8)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            incomingJoinBanner = nil
                        }
                    }
            }
        }
    }
}

// MARK: - Send Tab

struct SendTabView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    let onOpenFleet: () -> Void

    @State private var selectedPeerID: String?
    @State private var destination: FerryDestination = .inbox
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var showTextSheet = false
    @State private var showAddHost = false
    @State private var textDraft = ""
    @State private var manualHostDraft = ""

    @State private var isSending = false
    @State private var progress: TransferProgress?
    @State private var feedback: String?
    @State private var errorMessage: String?

    private var onlinePeers: [FerryPeer] {
        discovery.peers.filter(\.online)
    }

    private var selectedPeer: FerryPeer? {
        if let id = selectedPeerID, let found = onlinePeers.first(where: { $0.deviceID == id }) {
            return found
        }
        return onlinePeers.first
    }

    var body: some View {
        NavigationStack {
            List {
                if store.fleetKey == nil {
                    Section {
                        Button(action: onOpenFleet) {
                            HStack(spacing: 12) {
                                Image(systemName: "qrcode.viewfinder")
                                    .font(.title2)
                                    .foregroundStyle(ferryLime)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Join Your Ferry Fleet")
                                        .font(.headline)
                                    Text("Scan QR from 'ferry init' or enter a 6-digit PIN for zero-dialog transfers.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section {
                    if discovery.peers.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                if discovery.isScanning { ProgressView().controlSize(.small) }
                                Text(discovery.isScanning ? "Scanning LAN & Tailscale…" : "No Ferry devices found")
                                    .foregroundStyle(.secondary)
                            }
                            Text("Make sure Ferry v0.2 is running on your Mac or Linux computer, or add its Tailscale IP.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(discovery.peers) { peer in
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
                                        .foregroundStyle(peer.online ? (selectedPeer?.id == peer.id ? ferryLime : .primary) : .secondary)
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(peer.online ? (peer.fleetVerified ? ferryLime : .orange) : .gray)
                                                .frame(width: 8, height: 8)
                                            Text(peer.name)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(peer.online ? .primary : .secondary)
                                        }
                                        Text(peer.online ? "\(peer.via.label) · \(peer.host)" : "Offline · \(peer.host)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if peer.online && selectedPeer?.id == peer.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(ferryLime)
                                    }
                                }
                            }
                            .disabled(!peer.online)
                        }
                    }
                } header: {
                    HStack {
                        Text("Devices")
                        Spacer()
                        Button("Add IP") { showAddHost = true }
                            .font(.caption.weight(.semibold))
                    }
                }

                if let peer = selectedPeer {
                    Section("Destination on \(peer.name)") {
                        Picker("Destination", selection: $destination) {
                            ForEach(peer.options, id: \.self) { opt in
                                Text(opt.label).tag(opt)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    Section("Send Now") {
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

                if let fb = feedback {
                    Section {
                        Label(fb, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(ferryLime)
                            .font(.subheadline)
                    }
                }

                if let err = errorMessage {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ferryCanvas)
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
                    errorMessage = err.localizedDescription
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

    private func sendClipboard(to peer: FerryPeer) {
        guard let str = UIPasteboard.general.string, !str.isEmpty else {
            errorMessage = "Clipboard is empty"
            return
        }
        Task { await sendTextPayload(str, to: peer) }
    }

    private func sendTextPayload(_ text: String, to peer: FerryPeer) async {
        isSending = true
        errorMessage = nil
        feedback = nil
        defer { isSending = false }
        do {
            let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 10)
            let (clip, saved) = try await client.sendText(senderName: store.deviceName, text: text, destination: destination)
            if clip {
                feedback = "Copied to \(peer.name) clipboard"
            } else if let s = saved {
                feedback = "Saved to \(peer.name) as \(s)"
            } else {
                feedback = "Sent text to \(peer.name)"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func sendImportedFiles(_ urls: [URL], to peer: FerryPeer) async {
        isSending = true
        errorMessage = nil
        feedback = nil
        progress = nil
        defer {
            isSending = false
            progress = nil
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
            let saved = try await client.sendFiles(
                senderName: store.deviceName,
                files: uploads,
                destination: destination
            ) { prog in
                Task { @MainActor in self.progress = prog }
            }
            if saved.count == 1 {
                feedback = "Sent \(saved[0].savedAs) → \(peer.name) · \(destination.label)"
            } else {
                feedback = "Sent \(saved.count) files → \(peer.name) · \(destination.label)"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func sendSelectedPhotos(_ items: [PhotosPickerItem], to peer: FerryPeer) async {
        isSending = true
        errorMessage = nil
        feedback = nil
        progress = nil
        defer {
            photoItems = []
            isSending = false
            progress = nil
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
            let saved = try await client.sendFiles(
                senderName: store.deviceName,
                files: uploads,
                destination: destination
            ) { prog in
                Task { @MainActor in self.progress = prog }
            }
            feedback = "Sent \(saved.count) photo(s) → \(peer.name) · \(destination.label)"
        } catch {
            errorMessage = error.localizedDescription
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
                            Text(server.isRunning ? "Ready to Receive" : "Receiver Stopped")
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

// MARK: - Fleet Tab

struct FleetTabView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer

    @State private var showScanner = false
    @State private var showTokenAlert = false
    @State private var showPinSheet = false
    @State private var showInviteSheet = false
    @State private var showRenameAlert = false
    @State private var tokenDraft = ""
    @State private var pinDraft = ""
    @State private var pinHostDraft = ""
    @State private var renameDraft = ""
    @State private var statusMsg: String?
    @State private var errorMsg: String?
    @State private var isJoining = false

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
                    HStack {
                        Text("Device ID")
                        Spacer()
                        Text(String(store.deviceID.prefix(12)))
                            .font(.body.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Picker("Receive Policy", selection: Binding(
                        get: { store.policy },
                        set: { store.setPolicy($0) }
                    )) {
                        ForEach(FerryPolicy.allCases) { pol in
                            Text(pol.displayName).tag(pol)
                        }
                    }
                }

                Section("Personal Fleet") {
                    if let fk = store.fleetKey {
                        HStack {
                            Label("Joined", systemImage: "checkmark.shield.fill")
                                .foregroundStyle(ferryLime)
                            Spacer()
                            Text(String(fk.fleetID.prefix(12)))
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Button {
                            server.openInvite(minutes: 5)
                            showInviteSheet = true
                        } label: {
                            Label("Invite Another Device (QR & PIN)", systemImage: "qrcode")
                        }
                    } else {
                        Text("Not in a fleet yet")
                            .foregroundStyle(.secondary)
                        Button {
                            if let key = try? FleetKey.generate() {
                                store.setFleetKey(key)
                                server.refreshBonjour()
                                discovery.refresh()
                                statusMsg = "Created new fleet \(key.fleetID.prefix(12))"
                            }
                        } label: {
                            Label("Create New Fleet", systemImage: "plus.circle.fill")
                        }
                    }

                    Button { showScanner = true } label: {
                        Label("Scan Fleet QR Code", systemImage: "qrcode.viewfinder")
                    }
                    Button { showPinSheet = true } label: {
                        Label("Join with 6-Digit LAN PIN", systemImage: "number.square")
                    }
                    Button { showTokenAlert = true } label: {
                        Label("Paste Join Token", systemImage: "key.fill")
                    }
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

                if let msg = statusMsg {
                    Section {
                        Label(msg, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(ferryLime)
                    }
                }
                if let err = errorMsg {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ferryCanvas)
            .navigationTitle("Fleet")
            .sheet(isPresented: $showScanner) {
                QRScannerView { code in
                    joinWithToken(code)
                }
            }
            .alert("Paste Ferry Join Token", isPresented: $showTokenAlert) {
                TextField("ferry://join?v=2&k=...", text: $tokenDraft)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Join") {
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
                NavigationStack {
                    Form {
                        Section("6-Digit PIN from 'ferry invite'") {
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
                            HStack { ProgressView(); Text("Joining…") }
                        }
                    }
                    .navigationTitle("Join via PIN")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showPinSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Join") {
                                Task { await performPinJoin() }
                            }
                            .disabled(isJoining || pinDraft.filter(\.isNumber).count != 6)
                        }
                    }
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
                            Button("Copy Join Token") {
                                UIPasteboard.general.string = fk.token
                                statusMsg = "Join token copied"
                            }
                            .buttonStyle(.borderedProminent)
                            .foregroundStyle(.black)
                        }
                    }
                    .padding()
                    .navigationTitle("Invite Device")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showInviteSheet = false }
                        }
                    }
                }
            }
        }
    }

    private func joinWithToken(_ raw: String) {
        errorMsg = nil
        do {
            let key = try FleetKey.fromToken(raw)
            store.setFleetKey(key)
            server.refreshBonjour()
            discovery.refresh()
            statusMsg = "Joined fleet \(key.fleetID.prefix(12))"
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performPinJoin() async {
        isJoining = true
        errorMsg = nil
        statusMsg = nil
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
                        userInfo: [NSLocalizedDescriptionKey: "No inviting device found. Run 'ferry invite' on your Mac/Linux computer or enter its IP."]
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
            showPinSheet = false
            pinDraft = ""
            statusMsg = "Joined fleet \(fk.fleetID.prefix(12))"
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}
