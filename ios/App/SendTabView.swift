import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Zero-RAM file-backed Transferable for PhotosPicker so 4K videos and RAW images
/// stream directly from disk without ever loading into memory.
struct FerryPickedMedia: Transferable {
    let fileURL: URL
    let filename: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try Self.copyToTemp(received.file, fallbackExt: "mov")
        }
        FileRepresentation(importedContentType: .image) { received in
            try Self.copyToTemp(received.file, fallbackExt: "jpg")
        }
        FileRepresentation(importedContentType: .item) { received in
            try Self.copyToTemp(received.file, fallbackExt: "bin")
        }
    }

    private static func copyToTemp(_ src: URL, fallbackExt: String) throws -> FerryPickedMedia {
        let original = src.lastPathComponent
        let ext = src.pathExtension.isEmpty ? fallbackExt : src.pathExtension
        let name: String
        if !original.isEmpty && FerryValidation.isValidFilename(original) {
            name = original
        } else {
            name = "IMG_\(Int(Date().timeIntervalSince1970)).\(ext)"
        }
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-media-\(UUID().uuidString)-\(name)")
        try FileManager.default.copyItem(at: src, to: dst)
        return FerryPickedMedia(fileURL: dst, filename: name)
    }
}

struct SendTabView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer
    @Binding var toast: FerryToast?
    let onOpenPairQR: () -> Void
    let onOpenPairPIN: (FerryPeer?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedPeerID: String?
    @State private var destination: FerryDestination = .inbox
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var showTextSheet = false
    @State private var showAddHost = false
    @State private var showCreateFleet = false
    @State private var joiningFleet: DiscoveredFleet?
    @State private var textDraft = ""
    @State private var saveTextAsFile = false

    @State private var isSending = false
    @State private var activeClient: FerryClient?
    @State private var activeSendTask: Task<Void, Never>?
    @State private var waitingForApprovalOn: String?
    @State private var progress: TransferProgress?
    @State private var activeHubName: String?

    private var myDevices: [FerryPeer] {
        discovery.peers.filter(\.fleetVerified)
    }

    private var nearbyPeers: [FerryPeer] {
        discovery.peers.filter { !$0.fleetVerified && $0.online }
    }

    private var selectablePeers: [FerryPeer] {
        discovery.peers.filter { peer in
            peer.online || (peer.fleetVerified && discovery.bestHub(excluding: peer.deviceID) != nil)
        }
    }

    private var selectedPeer: FerryPeer? {
        if let id = selectedPeerID, let found = selectablePeers.first(where: { $0.deviceID == id }) {
            return found
        }
        if let last = store.state.lastPeerID, let found = selectablePeers.first(where: { $0.deviceID == last }) {
            return found
        }
        return selectablePeers.first(where: { $0.online && $0.canSend })
            ?? selectablePeers.first(where: \.online)
            ?? selectablePeers.first
    }

    private func hubFor(_ peer: FerryPeer) -> FerryPeer? {
        guard peer.fleetVerified else { return nil }
        return discovery.bestHub(excluding: peer.deviceID)
    }

    private func canSelectPeer(_ peer: FerryPeer) -> Bool {
        peer.online || hubFor(peer) != nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let waiting = waitingForApprovalOn {
                        waitingApprovalCard(peerName: waiting)
                            .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }

                    if let prog = progress {
                        let baseTitle: String = {
                            if let hubName = activeHubName {
                                return prog.totalItems > 1
                                    ? "Buffering on \(hubName) (\(prog.itemIndex + 1)/\(prog.totalItems))"
                                    : "Buffering on \(hubName)"
                            }
                            return prog.totalItems > 1
                                ? "Sending \(prog.itemIndex + 1) of \(prog.totalItems)"
                                : "Sending"
                        }()
                        FerryProgressCard(
                            title: baseTitle,
                            subtitle: prog.currentFile,
                            fraction: prog.fraction,
                            detailLeft: "\(FerryValidation.humanBytes(UInt64(max(0, prog.bytesSent)))) / \(FerryValidation.humanBytes(UInt64(max(0, prog.totalBytes))))",
                            detailRight: [prog.speedText, prog.etaText].compactMap { $0 }.joined(separator: " · "),
                            onCancel: cancelActiveTransfer
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }

                    devicesSection

                    if let peer = selectedPeer {
                        if peer.accessState == .locked {
                            lockedPeerCard(peer)
                                .transition(.opacity)
                        } else {
                            destinationStrip(for: peer)
                            sendActionGrid(for: peer)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .animation(reduceMotion ? .easeOut(duration: 0.16) : FerryTheme.uiSpring, value: selectedPeer?.id)
                .animation(reduceMotion ? .easeOut(duration: 0.16) : FerryTheme.uiSpring, value: waitingForApprovalOn)
                .animation(reduceMotion ? .easeOut(duration: 0.16) : FerryTheme.uiSpring, value: progress != nil)
            }
            .background(FerryTheme.canvas.ignoresSafeArea())
            .refreshable {
                FerryHaptics.tap()
                discovery.refresh()
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
            .ferryStatusInset(toast: $toast)
            .navigationTitle("Ferry")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            FerryHaptics.tap()
                            showAddHost = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.body.weight(.semibold))
                        }
                        .accessibilityLabel("Add LAN or Tailscale IP")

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
                        .accessibilityLabel("Refresh devices")
                    }
                }
            }
            .onChange(of: selectedPeer?.id) { _, newID in
                guard let peer = selectedPeer, newID != nil else { return }
                let pref = store.preferredDestination(for: peer.deviceID)
                destination = peer.options.contains(pref) ? pref : .inbox
            }
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty, let peer = selectedPeer else { return }
                let picked = items
                photoItems = []
                launchSendTask { await sendSelectedPhotos(picked, to: peer) }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                guard let peer = selectedPeer else { return }
                switch result {
                case .success(let urls):
                    launchSendTask { await sendImportedFiles(urls, to: peer) }
                case .failure(let err):
                    showError(err.localizedDescription)
                }
            }
            .sheet(isPresented: $showTextSheet) {
                SendTextSheet(
                    peerName: selectedPeer?.name ?? "Device",
                    text: $textDraft,
                    saveAsFile: $saveTextAsFile
                ) { text, save in
                    if let peer = selectedPeer {
                        launchSendTask { await sendTextPayload(text, save: save, to: peer) }
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showAddHost) {
                AddHostSheet(store: store, discovery: discovery) { msg in
                    showSuccess(msg)
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showCreateFleet) {
                CreateFleetSheet(defaultName: "\(store.deviceName)'s Fleet") { name, visible in
                    store.createFleet(name: name, visible: visible)
                    server.refreshBonjour()
                    discovery.refresh()
                    showSuccess("Created Fleet \"\(name)\"")
                }
                .presentationDetents([.medium])
            }
            .sheet(item: $joiningFleet) { fleet in
                FleetJoinWaitingSheet(fleet: fleet, store: store) { msg in
                    server.refreshBonjour()
                    discovery.refresh()
                    showSuccess(msg)
                } onError: { err in
                    showError(err)
                }
                .presentationDetents([.medium])
            }
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.fleetKey == nil && !discovery.nearbyFleets.isEmpty {
                sectionLabel("Nearby Fleets", trailing: "Long-term auto-accept")
                VStack(spacing: 8) {
                    ForEach(discovery.nearbyFleets) { fleet in
                        nearbyFleetCard(fleet)
                    }
                }
            }

            if discovery.peers.isEmpty {
                emptyDiscoveryCard
            } else {
                if !myDevices.isEmpty {
                    sectionLabel(store.effectiveFleetName, trailing: "\(myDevices.filter(\.online).count) online")
                    VStack(spacing: 8) {
                        ForEach(myDevices) { peer in
                            deviceCard(peer)
                        }
                    }
                }

                if !nearbyPeers.isEmpty {
                    sectionLabel(
                        "Nearby Devices",
                        trailing: "One-off AirDrop transfers"
                    )
                    .padding(.top, myDevices.isEmpty ? 0 : 4)
                    VStack(spacing: 8) {
                        ForEach(nearbyPeers) { peer in
                            deviceCard(peer)
                        }
                    }
                }
            }
        }
    }

    private func nearbyFleetCard(_ fleet: DiscoveredFleet) -> some View {
        let count = fleet.peers.filter(\.online).count
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(fleet.fleetName)
                    .font(.body.weight(.bold))
                    .foregroundStyle(FerryTheme.ink)
                Text("\(count) \(count == 1 ? "device" : "devices") online · \(fleet.viaSummary)")
                    .font(.caption)
                    .foregroundStyle(FerryTheme.sub)
            }
            Spacer(minLength: 8)
            Button {
                FerryHaptics.tap()
                joiningFleet = fleet
            } label: {
                Text(fleet.approvers.isEmpty ? "No Approver" : "Request to Join")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(FerryTheme.lime, in: Capsule())
            }
            .buttonStyle(FerryPressButtonStyle())
            .disabled(fleet.approvers.isEmpty)
            .opacity(fleet.approvers.isEmpty ? 0.5 : 1)
        }
        .padding(14)
        .background(FerryTheme.surfaceSelected, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(FerryTheme.lime.opacity(0.45), lineWidth: 1)
        )
    }

    private func sectionLabel(_ title: String, trailing: String? = nil) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(FerryTheme.sub)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.caption2)
                    .foregroundStyle(FerryTheme.sub.opacity(0.85))
            }
        }
        .padding(.horizontal, 4)
    }

    private var emptyDiscoveryCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(FerryTheme.lime.opacity(0.10))
                    .frame(width: 56, height: 56)
                if discovery.isScanning {
                    ProgressView().tint(FerryTheme.lime)
                } else {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.title2)
                        .foregroundStyle(FerryTheme.lime)
                }
            }

            VStack(spacing: 4) {
                Text(discovery.isScanning ? "Searching LAN & Tailscale…" : "No Ferry Devices Found")
                    .font(.headline)
                    .foregroundStyle(FerryTheme.ink)
                Text("Ensure Ferry is running on your Mac or Linux computer on the same Wi-Fi, or add its Tailscale IP.")
                    .font(.caption)
                    .foregroundStyle(FerryTheme.sub)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 10) {
                Button {
                    FerryHaptics.tap()
                    discovery.refresh()
                } label: {
                    Label("Scan Again", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
                .buttonStyle(FerryPressButtonStyle())

                Button {
                    FerryHaptics.tap()
                    showAddHost = true
                } label: {
                    Label("Add Tailscale IP", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(FerryTheme.lime, in: Capsule())
                }
                .buttonStyle(FerryPressButtonStyle())
            }

            if store.fleetKey == nil {
                Button {
                    FerryHaptics.tap()
                    showCreateFleet = true
                } label: {
                    Text("First device? Create a Fleet")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FerryTheme.lime)
                }
                .buttonStyle(FerryPressButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .padding(.horizontal, 20)
        .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(FerryTheme.hairline, lineWidth: 1)
        )
    }

    private func deviceCard(_ peer: FerryPeer) -> some View {
        let fallbackHub = !peer.online ? hubFor(peer) : nil
        let isSelectable = peer.online || fallbackHub != nil
        let isSelected = isSelectable && selectedPeer?.id == peer.id
        return Button {
            guard isSelectable else { return }
            FerryHaptics.selection()
            selectedPeerID = peer.deviceID
            store.setLastPeerID(peer.deviceID)
            let pref = store.preferredDestination(for: peer.deviceID)
            destination = peer.options.contains(pref) ? pref : .inbox
        } label: {
            HStack(spacing: 12) {
                FerryPeerAvatar(peer: peer, isSelected: isSelected)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(peer.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isSelectable ? FerryTheme.ink : FerryTheme.sub)
                            .lineLimit(1)
                        if peer.online && peer.fleetVerified && peer.canBuffer {
                            Text("HUB")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(FerryTheme.cyan.opacity(0.16), in: Capsule())
                                .foregroundStyle(FerryTheme.cyan)
                        }
                        if peer.inviting {
                            Button {
                                FerryHaptics.tap()
                                onOpenPairPIN(peer)
                            } label: {
                                Text("PIN OPEN")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(FerryTheme.lime.opacity(0.20), in: Capsule())
                                    .foregroundStyle(FerryTheme.lime)
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        if let hub = fallbackHub {
                            Text("Offline")
                                .foregroundStyle(FerryTheme.sub)
                            Text("·")
                                .foregroundStyle(FerryTheme.sub.opacity(0.5))
                            Text("Via hub \(hub.name)")
                                .foregroundStyle(FerryTheme.cyan)
                                .lineLimit(1)
                        } else {
                            Text(peer.online ? peer.accessState.label : "Offline")
                                .foregroundStyle(statusTextColor(peer))
                            Text("·")
                                .foregroundStyle(FerryTheme.sub.opacity(0.5))
                            Text(peer.via.label)
                                .foregroundStyle(peer.via == .tailscale ? FerryTheme.cyan : FerryTheme.sub)
                            Text("· \(peer.host)")
                                .foregroundStyle(FerryTheme.sub.opacity(0.8))
                                .lineLimit(1)
                        }
                    }
                    .font(.caption)
                }

                Spacer(minLength: 4)

                if isSelectable {
                    if peer.online && peer.accessState == .locked {
                        Image(systemName: "lock.fill")
                            .font(.subheadline)
                            .foregroundStyle(isSelected ? FerryTheme.amber : FerryTheme.sub)
                    } else if isSelected {
                        Image(systemName: fallbackHub != nil ? "tray.and.arrow.up.fill" : "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(fallbackHub != nil ? FerryTheme.cyan : FerryTheme.lime)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                isSelected ? FerryTheme.surfaceSelected : FerryTheme.surface,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        isSelected
                            ? (fallbackHub != nil
                                ? FerryTheme.cyan.opacity(0.55)
                                : (peer.accessState == .locked ? FerryTheme.amber.opacity(0.55) : FerryTheme.lime.opacity(0.55)))
                            : FerryTheme.hairline,
                        lineWidth: isSelected ? 1.25 : 1
                    )
            )
        }
        .buttonStyle(FerryPressButtonStyle())
        .disabled(!isSelectable)
        .opacity(isSelectable ? 1.0 : 0.62)
    }

    private func statusTextColor(_ peer: FerryPeer) -> Color {
        guard peer.online else { return FerryTheme.sub }
        switch peer.accessState {
        case .trusted: return FerryTheme.lime.opacity(0.95)
        case .askRequired, .open: return FerryTheme.cyan
        case .locked: return FerryTheme.amber
        }
    }

    private func destinationStrip(for peer: FerryPeer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Destination on \(peer.name)")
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
                                    .font(.caption.weight(.semibold))
                                Text(opt.chipLabel)
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(active ? .black : FerryTheme.ink)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(
                                active ? FerryTheme.lime : FerryTheme.surface,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .stroke(active ? Color.clear : FerryTheme.hairline, lineWidth: 1)
                            )
                        }
                        .buttonStyle(FerryPressButtonStyle(pressedScale: 0.96))
                    }
                }
                .padding(.horizontal, 2)
            }
        }
    }

    private func sendActionGrid(for peer: FerryPeer) -> some View {
        let offlineHub = !peer.online ? hubFor(peer) : nil
        return VStack(alignment: .leading, spacing: 10) {
            sectionLabel(
                offlineHub != nil ? "Buffer for \(peer.name)" : "Send to \(peer.name)",
                trailing: offlineHub.map { "Via hub \($0.name)" }
            )

            if let hub = offlineHub {
                HStack(spacing: 8) {
                    Image(systemName: "tray.and.arrow.up.fill")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.cyan)
                    Text("\(peer.name) is offline. Transfers buffer on \(hub.name) and deliver automatically once \(peer.name) reconnects.")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FerryTheme.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                PhotosPicker(
                    selection: $photoItems,
                    maxSelectionCount: 50,
                    matching: .any(of: [.images, .videos])
                ) {
                    actionTile(
                        title: "Photos & Videos",
                        subtitle: "Full resolution",
                        icon: "photo.on.rectangle.angled",
                        primary: true
                    )
                }
                .buttonStyle(FerryPressButtonStyle())
                .disabled(isSending)

                Button {
                    FerryHaptics.tap()
                    showFileImporter = true
                } label: {
                    actionTile(
                        title: "Files",
                        subtitle: "Browse iCloud & Phone",
                        icon: "folder.fill",
                        primary: false
                    )
                }
                .buttonStyle(FerryPressButtonStyle())
                .disabled(isSending)

                Button {
                    FerryHaptics.tap()
                    sendClipboard(to: peer)
                } label: {
                    actionTile(
                        title: "Clipboard",
                        subtitle: "Text or image",
                        icon: "doc.on.clipboard.fill",
                        primary: false
                    )
                }
                .buttonStyle(FerryPressButtonStyle())
                .disabled(isSending)

                Button {
                    FerryHaptics.tap()
                    showTextSheet = true
                } label: {
                    actionTile(
                        title: "Text or Link",
                        subtitle: "Compose snippet",
                        icon: "text.bubble.fill",
                        primary: false
                    )
                }
                .buttonStyle(FerryPressButtonStyle())
                .disabled(isSending)
            }
            .opacity(isSending ? 0.55 : 1.0)

            if peer.accessState == .askRequired {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.cyan)
                    Text("\(peer.name) will ask to accept. Tap “Accept & Always Trust” there once to add to Fleet.")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                }
                .padding(.horizontal, 4)
                .padding(.top, 2)
            }
        }
    }

    private func actionTile(title: String, subtitle: String, icon: String, primary: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(primary ? .black : FerryTheme.lime)
                .frame(width: 40, height: 40)
                .background(
                    primary ? Color.black.opacity(0.12) : FerryTheme.lime.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(primary ? .black : FerryTheme.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(primary ? Color.black.opacity(0.68) : FerryTheme.sub)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            primary ? FerryTheme.lime : FerryTheme.surface,
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(primary ? Color.clear : FerryTheme.hairline, lineWidth: 1)
        )
    }

    private func lockedPeerCard(_ peer: FerryPeer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(.title3)
                    .foregroundStyle(FerryTheme.amber)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(peer.name) only accepts Fleet devices")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(FerryTheme.ink)
                    Text("Scan its QR code, enter its 6-digit PIN, or switch its receive policy to Ask.")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                }
            }
            HStack(spacing: 10) {
                Button {
                    FerryHaptics.tap()
                    onOpenPairQR()
                } label: {
                    Label("Scan QR", systemImage: "qrcode.viewfinder")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(FerryTheme.lime, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(FerryPressButtonStyle())

                Button {
                    FerryHaptics.tap()
                    onOpenPairPIN(peer)
                } label: {
                    Label("Enter PIN", systemImage: "number.square")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FerryTheme.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(FerryPressButtonStyle())
            }
        }
        .padding(16)
        .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(FerryTheme.amber.opacity(0.35), lineWidth: 1)
        )
    }

    private func waitingApprovalCard(peerName: String) -> some View {
        HStack(spacing: 12) {
            ProgressView().tint(FerryTheme.cyan)
            VStack(alignment: .leading, spacing: 2) {
                Text("Waiting for \(peerName) to accept…")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FerryTheme.ink)
                Text("Choose “Accept & Always Trust” there once to join its Fleet.")
                    .font(.caption)
                    .foregroundStyle(FerryTheme.sub)
            }
            Spacer()
            Button {
                FerryHaptics.tap()
                cancelActiveTransfer()
            } label: {
                Text("Cancel")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(FerryTheme.amber)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(FerryTheme.amber.opacity(0.14), in: Capsule())
            }
            .buttonStyle(FerryPressButtonStyle())
        }
        .padding(14)
        .background(FerryTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(FerryTheme.cyan.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Transfer Execution & Cancel

    private func launchSendTask(_ work: @escaping () async -> Void) {
        activeSendTask?.cancel()
        activeSendTask = Task {
            await work()
        }
    }

    private func cancelActiveTransfer() {
        activeClient?.cancel()
        activeSendTask?.cancel()
        activeClient = nil
        waitingForApprovalOn = nil
        progress = nil
        activeHubName = nil
        isSending = false
    }

    private func shouldFailoverToHub(_ error: Error) -> Bool {
        if let ferryErr = error as? FerryClientError {
            switch ferryErr {
            case .cancelled, .declined, .pairingRequired, .hashMismatch, .approvalTimedOut:
                return false
            default:
                return true
            }
        }
        if error is CancellationError { return false }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return false }
        return true
    }

    private func withSendBackgroundTask<T>(_ work: () async throws -> T) async rethrows -> T {
        var taskID: UIBackgroundTaskIdentifier = .invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "FerrySend") {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        defer {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
            }
        }
        return try await work()
    }

    private func showSuccess(_ msg: String) {
        FerryHaptics.success()
        toast = FerryToast(kind: .success, message: msg)
    }

    private func showError(_ msg: String, pairAction: Bool = false) {
        FerryHaptics.error()
        toast = FerryToast(
            kind: .error,
            message: msg,
            actionLabel: pairAction ? "Join Fleet" : nil,
            onAction: pairAction ? onOpenPairQR : nil
        )
    }

    private func adoptTrustedFleetIfPresent(_ token: String?) -> Bool {
        guard let token, let fk = try? FleetKey.fromToken(token) else { return false }
        store.setFleetKey(fk)
        server.refreshBonjour()
        discovery.refresh()
        return true
    }

    private func sendClipboard(to peer: FerryPeer) {
        let pb = UIPasteboard.general
        if pb.hasImages {
            if let png = pb.data(forPasteboardType: "public.png"), !png.isEmpty {
                launchSendTask { await sendClipboardImageData(png, ext: "png", to: peer) }
                return
            }
            if let jpg = pb.data(forPasteboardType: "public.jpeg"), !jpg.isEmpty {
                launchSendTask { await sendClipboardImageData(jpg, ext: "jpg", to: peer) }
                return
            }
            if let img = pb.image, let png = img.pngData(), !png.isEmpty {
                launchSendTask { await sendClipboardImageData(png, ext: "png", to: peer) }
                return
            }
        }
        if let str = pb.string, !str.isEmpty {
            launchSendTask { await sendTextPayload(str, save: false, to: peer) }
            return
        }
        FerryHaptics.warning()
        toast = FerryToast(kind: .error, message: "Clipboard is empty")
    }

    private func sendClipboardImageData(_ data: Data, ext: String, to peer: FerryPeer) async {
        let stamp = Int(Date().timeIntervalSince1970)
        let filename = "clipboard-image-\(stamp).\(ext)"
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-clip-\(UUID().uuidString)-\(filename)")
        do {
            try data.write(to: dst, options: .atomic)
        } catch {
            showError("Could not stage clipboard image: \(error.localizedDescription)")
            return
        }
        defer { try? FileManager.default.removeItem(at: dst) }
        let item = FerryUploadFile(url: dst, filename: filename, size: UInt64(data.count))
        await executeFileSend(uploads: [item], to: peer)
    }

    private func executeFileSend(uploads: [FerryUploadFile], to peer: FerryPeer) async {
        guard !uploads.isEmpty else { return }
        let totalBytes = uploads.reduce(Int64(0)) { $0 + Int64($1.size) }
        let fallbackHub = hubFor(peer)

        isSending = true
        toast = nil
        waitingForApprovalOn = nil
        activeHubName = peer.online ? nil : fallbackHub?.name
        progress = TransferProgress(
            currentFile: uploads[0].filename,
            bytesSent: 0,
            totalBytes: max(1, totalBytes),
            itemIndex: 0,
            totalItems: uploads.count
        )
        defer {
            activeClient = nil
            isSending = false
            progress = nil
            waitingForApprovalOn = nil
            activeHubName = nil
        }

        await withSendBackgroundTask {
            // 1. Offline Fleet peer → buffer straight to online Fleet Hub
            if !peer.online {
                guard let hub = fallbackHub else {
                    showError("\(peer.name) is offline and no Fleet Hub is online")
                    return
                }
                await sendFilesToHub(uploads, for: peer, via: hub, switchedMidTransfer: false)
                return
            }

            // 2. Online peer → try direct first, seamlessly fail over to Hub if connection drops
            let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 120)
            activeClient = client
            do {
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
                let trusted = adoptTrustedFleetIfPresent(res.receivedFleetToken)
                let base = res.saved.count == 1
                    ? "Sent \(res.saved[0].savedAs) → \(peer.name)"
                    : "Sent \(res.saved.count) files → \(peer.name)"
                showSuccess(trusted ? "\(base) · Joined Fleet!" : base)
            } catch {
                if shouldFailoverToHub(error), let hub = fallbackHub {
                    activeHubName = hub.name
                    waitingForApprovalOn = nil
                    progress = TransferProgress(
                        currentFile: "Switching to hub \(hub.name)…",
                        bytesSent: 0,
                        totalBytes: max(1, totalBytes),
                        itemIndex: 0,
                        totalItems: uploads.count
                    )
                    await sendFilesToHub(uploads, for: peer, via: hub, switchedMidTransfer: true)
                    return
                }
                if let err = error as? FerryClientError {
                    switch err {
                    case .cancelled:
                        toast = FerryToast(kind: .info, message: "Transfer cancelled")
                    case .pairingRequired:
                        showError(err.localizedDescription, pairAction: true)
                    default:
                        showError(err.localizedDescription)
                    }
                } else {
                    showError(error.localizedDescription)
                }
            }
        }
    }

    private func sendFilesToHub(_ uploads: [FerryUploadFile], for target: FerryPeer, via hub: FerryPeer, switchedMidTransfer: Bool) async {
        let hubClient = FerryClient(host: hub.host, port: hub.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 120)
        activeClient = hubClient
        do {
            let res = try await hubClient.sendFilesViaHub(
                targetDeviceID: target.deviceID,
                targetName: target.name,
                senderName: store.deviceName,
                files: uploads,
                destination: destination,
                onProgress: { prog in
                    Task { @MainActor in self.progress = prog }
                }
            )
            let label = res.saved.count == 1 ? res.saved[0].savedAs : "\(res.saved.count) files"
            let msg = switchedMidTransfer
                ? "\(target.name) went offline — buffered \(label) on \(hub.name)"
                : "Queued \(label) on \(hub.name) for \(target.name)"
            showSuccess(msg)
        } catch let err as FerryClientError {
            if case .cancelled = err {
                toast = FerryToast(kind: .info, message: "Transfer cancelled")
            } else {
                showError(err.localizedDescription)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func sendTextPayload(_ text: String, save: Bool, to peer: FerryPeer) async {
        let fallbackHub = hubFor(peer)
        isSending = true
        toast = nil
        waitingForApprovalOn = nil
        activeHubName = peer.online ? nil : fallbackHub?.name
        defer {
            activeClient = nil
            isSending = false
            waitingForApprovalOn = nil
            activeHubName = nil
        }

        await withSendBackgroundTask {
            if !peer.online {
                guard let hub = fallbackHub else {
                    showError("\(peer.name) is offline and no Fleet Hub is online")
                    return
                }
                let hubClient = FerryClient(host: hub.host, port: hub.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 15)
                activeClient = hubClient
                do {
                    _ = try await hubClient.sendTextViaHub(
                        targetDeviceID: peer.deviceID,
                        targetName: peer.name,
                        senderName: store.deviceName,
                        text: text,
                        destination: destination,
                        save: save
                    )
                    showSuccess("Queued text on \(hub.name) for \(peer.name)")
                } catch {
                    showError(error.localizedDescription)
                }
                return
            }

            let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 15)
            activeClient = client
            do {
                let res = try await client.sendText(senderName: store.deviceName, text: text, destination: destination, save: save) {
                    Task { @MainActor in self.waitingForApprovalOn = peer.name }
                }
                let trusted = adoptTrustedFleetIfPresent(res.receivedFleetToken)
                let base: String
                if res.clipboard && res.savedAs != nil {
                    base = "Copied & saved on \(peer.name)"
                } else if res.clipboard {
                    base = "Copied to \(peer.name) clipboard"
                } else if let s = res.savedAs {
                    base = "Saved to \(peer.name) as \(s)"
                } else {
                    base = "Sent text to \(peer.name)"
                }
                showSuccess(trusted ? "\(base) · Joined Fleet!" : base)
            } catch {
                if shouldFailoverToHub(error), let hub = fallbackHub {
                    activeHubName = hub.name
                    let hubClient = FerryClient(host: hub.host, port: hub.port, deviceID: store.deviceID, fleetKey: store.fleetKey, timeout: 15)
                    activeClient = hubClient
                    do {
                        _ = try await hubClient.sendTextViaHub(
                            targetDeviceID: peer.deviceID,
                            targetName: peer.name,
                            senderName: store.deviceName,
                            text: text,
                            destination: destination,
                            save: save
                        )
                        showSuccess("\(peer.name) went offline — queued text on \(hub.name)")
                        return
                    } catch {
                        showError(error.localizedDescription)
                        return
                    }
                }
                if let err = error as? FerryClientError {
                    switch err {
                    case .cancelled:
                        toast = FerryToast(kind: .info, message: "Transfer cancelled")
                    case .pairingRequired:
                        showError(err.localizedDescription, pairAction: true)
                    default:
                        showError(err.localizedDescription)
                    }
                } else {
                    showError(error.localizedDescription)
                }
            }
        }
    }

    private func sendImportedFiles(_ urls: [URL], to peer: FerryPeer) async {
        isSending = true
        toast = nil
        progress = TransferProgress(
            currentFile: "Preparing files…",
            bytesSent: 0,
            totalBytes: 1,
            itemIndex: 0,
            totalItems: urls.count
        )

        var scopedURLs: [URL] = []
        var tempCopies: [URL] = []
        defer {
            for u in tempCopies { try? FileManager.default.removeItem(at: u) }
            for u in scopedURLs { u.stopAccessingSecurityScopedResource() }
        }

        do {
            var uploads: [FerryUploadFile] = []
            for url in urls {
                if Task.isCancelled { throw FerryClientError.cancelled }
                if url.startAccessingSecurityScopedResource() {
                    scopedURLs.append(url)
                }
                let name = url.lastPathComponent
                let testFD = open(url.path, O_RDONLY)
                let uploadURL: URL
                if testFD >= 0 {
                    close(testFD)
                    uploadURL = url
                } else {
                    let dst = FileManager.default.temporaryDirectory
                        .appendingPathComponent("ferry-up-\(UUID().uuidString)-\(name)")
                    try await Task.detached(priority: .userInitiated) {
                        try FileManager.default.copyItem(at: url, to: dst)
                    }.value
                    tempCopies.append(dst)
                    uploadURL = dst
                }
                let attrs = try FileManager.default.attributesOfItem(atPath: uploadURL.path)
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                uploads.append(FerryUploadFile(url: uploadURL, filename: name, size: size))
            }
            await executeFileSend(uploads: uploads, to: peer)
        } catch {
            isSending = false
            progress = nil
            showError(error.localizedDescription)
        }
    }

    private func sendSelectedPhotos(_ items: [PhotosPickerItem], to peer: FerryPeer) async {
        isSending = true
        toast = nil
        progress = TransferProgress(
            currentFile: "Preparing media…",
            bytesSent: 0,
            totalBytes: 1,
            itemIndex: 0,
            totalItems: items.count
        )

        var tempCopies: [URL] = []
        defer {
            for u in tempCopies { try? FileManager.default.removeItem(at: u) }
        }

        do {
            var uploads: [FerryUploadFile] = []
            for item in items {
                if Task.isCancelled { throw FerryClientError.cancelled }
                guard let media = try await item.loadTransferable(type: FerryPickedMedia.self) else { continue }
                tempCopies.append(media.fileURL)
                let attrs = try FileManager.default.attributesOfItem(atPath: media.fileURL.path)
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                uploads.append(FerryUploadFile(url: media.fileURL, filename: media.filename, size: size))
            }
            guard !uploads.isEmpty else {
                isSending = false
                progress = nil
                return
            }
            await executeFileSend(uploads: uploads, to: peer)
        } catch {
            isSending = false
            progress = nil
            showError(error.localizedDescription)
        }
    }
}

// MARK: - Compose Text Sheet

private struct SendTextSheet: View {
    let peerName: String
    @Binding var text: String
    @Binding var saveAsFile: Bool
    let onSend: (String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                TextEditor(text: $text)
                    .focused($focused)
                    .scrollContentBackground(.hidden)
                    .padding(12)
                    .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(FerryTheme.hairline, lineWidth: 1)
                    )
                    .frame(minHeight: 160)

                Toggle("Also save as .txt file on receiver", isOn: $saveAsFile)
                    .font(.subheadline)
                    .padding(.horizontal, 4)

                Spacer()
            }
            .padding(16)
            .background(FerryTheme.canvas.ignoresSafeArea())
            .navigationTitle("Send to \(peerName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        let out = text
                        let save = saveAsFile
                        text = ""
                        dismiss()
                        onSend(out, save)
                    }
                    .fontWeight(.bold)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }
}

// MARK: - Add Host Sheet (with Live Probe)

struct AddHostSheet: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    let onAdded: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var hostInput = ""
    @State private var isProbing = false
    @State private var probeNote: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("LAN or Tailscale IP")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FerryTheme.sub)
                    TextField("100.65.53.24 or 192.168.50.117", text: $hostInput)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.body.monospaced())
                        .padding(12)
                        .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FerryTheme.hairline, lineWidth: 1))
                }

                Text("Port 7337 is used by default. Ferry will immediately check if a device is listening there.")
                    .font(.caption)
                    .foregroundStyle(FerryTheme.sub)

                if isProbing {
                    HStack(spacing: 10) {
                        ProgressView().tint(FerryTheme.lime)
                        Text("Checking connection…")
                            .font(.subheadline)
                            .foregroundStyle(FerryTheme.sub)
                    }
                } else if let note = probeNote {
                    Label(note, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.amber)
                }

                Spacer()
            }
            .padding(18)
            .background(FerryTheme.canvas.ignoresSafeArea())
            .navigationTitle("Add Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        Task { await probeAndAdd() }
                    }
                    .fontWeight(.bold)
                    .disabled(isProbing || hostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func probeAndAdd() async {
        let raw = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        isProbing = true
        probeNote = nil
        defer { isProbing = false }

        store.addManualHost(raw)
        if let peer = await discovery.probeAddress(raw) {
            discovery.refresh()
            onAdded("Found \(peer.name) (\(peer.via.label))")
            dismiss()
        } else {
            discovery.refresh()
            onAdded("Saved \(raw) (currently unreachable)")
            dismiss()
        }
    }
}
