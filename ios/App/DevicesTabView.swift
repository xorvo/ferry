import SwiftUI

struct DevicesTabView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer
    @Binding var toast: FerryToast?

    @State private var showScanner = false
    @State private var showTokenAlert = false
    @State private var showPinSheet = false
    @State private var showInviteSheet = false
    @State private var showRenameAlert = false
    @State private var showCreateFleet = false
    @State private var showRenameFleetAlert = false
    @State private var showAddHost = false
    @State private var showUnpairConfirm = false
    @State private var tokenDraft = ""
    @State private var renameDraft = ""
    @State private var fleetNameDraft = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Label("Name", systemImage: "iphone")
                        Spacer()
                        Button {
                            renameDraft = store.deviceName
                            showRenameAlert = true
                        } label: {
                            HStack(spacing: 4) {
                                Text(store.deviceName)
                                Image(systemName: "pencil")
                                    .font(.caption)
                                    .foregroundStyle(FerryTheme.sub)
                            }
                        }
                    }

                    Picker("Receive Policy", selection: Binding(
                        get: { store.policy },
                        set: { newPol in
                            FerryHaptics.selection()
                            store.setPolicy(newPol)
                            server.refreshBonjour()
                        }
                    )) {
                        ForEach(FerryPolicy.allCases) { pol in
                            Text(pol.displayName).tag(pol)
                        }
                    }

                    Button {
                        UIPasteboard.general.string = store.deviceID
                        showSuccess("Device ID copied")
                    } label: {
                        HStack {
                            Text("Device ID")
                                .foregroundStyle(FerryTheme.ink)
                            Spacer()
                            Text(String(store.deviceID.prefix(12)))
                                .font(.body.monospaced())
                                .foregroundStyle(FerryTheme.sub)
                        }
                    }
                } header: {
                    Text("This iPhone")
                } footer: {
                    Text(store.policy.summary)
                }

                Section {
                    HStack(spacing: 12) {
                        Image(systemName: store.fleetKey != nil ? "checkmark.shield.fill" : "shield")
                            .font(.title3)
                            .foregroundStyle(store.fleetKey != nil ? FerryTheme.lime : FerryTheme.sub)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.fleetKey != nil ? store.effectiveFleetName : "Not in a Fleet Yet")
                                .font(.subheadline.weight(.semibold))
                            if let fk = store.fleetKey {
                                Text("Fleet \(fk.fleetID.prefix(12)) · Auto-accept enabled")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(FerryTheme.sub)
                            } else {
                                Text("Request to join a visible Fleet on Send, or create one below")
                                    .font(.caption)
                                    .foregroundStyle(FerryTheme.sub)
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    if store.fleetKey == nil {
                        Button {
                            FerryHaptics.tap()
                            showCreateFleet = true
                        } label: {
                            Label("Create a New Fleet", systemImage: "plus.circle.fill")
                        }
                    } else {
                        Button {
                            fleetNameDraft = store.effectiveFleetName
                            showRenameFleetAlert = true
                        } label: {
                            HStack {
                                Label("Fleet Name", systemImage: "pencil")
                                    .foregroundStyle(FerryTheme.ink)
                                Spacer()
                                Text(store.effectiveFleetName)
                                    .foregroundStyle(FerryTheme.sub)
                            }
                        }

                        Toggle(isOn: Binding(
                            get: { store.fleetVisible },
                            set: {
                                store.setFleetVisible($0)
                                server.refreshBonjour()
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Fleet Visible on LAN & Tailscale")
                                Text("Allow new devices to request to join")
                                    .font(.caption)
                                    .foregroundStyle(FerryTheme.sub)
                            }
                        }

                        Toggle(isOn: Binding(
                            get: { store.canApproveJoins },
                            set: {
                                store.setCanApproveJoins($0)
                                server.refreshBonjour()
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("This iPhone Can Approve Joins")
                                Text("Prompt here when a device requests to join")
                                    .font(.caption)
                                    .foregroundStyle(FerryTheme.sub)
                            }
                        }
                    }

                    Button {
                        FerryHaptics.tap()
                        showScanner = true
                    } label: {
                        Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        FerryHaptics.tap()
                        showPinSheet = true
                    } label: {
                        Label("Join via 6-Digit PIN", systemImage: "number.square")
                    }

                    if store.fleetKey != nil {
                        Button {
                            FerryHaptics.tap()
                            server.openInvite(minutes: 5)
                            showInviteSheet = true
                        } label: {
                            Label("Add to Fleet (QR & PIN)", systemImage: "qrcode")
                        }
                    }

                    Button {
                        FerryHaptics.tap()
                        showTokenAlert = true
                    } label: {
                        Label("Paste Invite Link", systemImage: "key.fill")
                    }

                    if store.fleetKey != nil {
                        Button(role: .destructive) {
                            showUnpairConfirm = true
                        } label: {
                            Label("Leave / Reset Fleet", systemImage: "shield.slash")
                        }
                    }
                } header: {
                    Text("Fleet (Auto-Accept)")
                } footer: {
                    Text("Visible Fleets let your new devices request to join and get approved from any approver device. Hidden Fleets require QR or PIN.")
                }

                Section {
                    if store.state.manualHosts.isEmpty {
                        Button {
                            FerryHaptics.tap()
                            showAddHost = true
                        } label: {
                            Label("Add Tailscale or LAN IP", systemImage: "plus.circle")
                        }
                    } else {
                        ForEach(store.state.manualHosts, id: \.self) { host in
                            HStack {
                                Image(systemName: FerryValidation.isTailscaleIP(host.split(separator: ":").first.map(String.init) ?? "") ? "network" : "wifi")
                                    .foregroundStyle(FerryTheme.cyan)
                                Text(host).font(.body.monospaced())
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    store.removeManualHost(host)
                                    discovery.refresh()
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                        Button {
                            FerryHaptics.tap()
                            showAddHost = true
                        } label: {
                            Label("Add Another Host", systemImage: "plus")
                        }
                    }
                } header: {
                    Text("Saved & Tailscale Hosts")
                } footer: {
                    Text("Add Tailscale 100.x IPs so your iPhone can reach your Mac and Linux computers even away from home Wi-Fi.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(FerryTheme.canvas)
            .ferryStatusInset(toast: $toast)
            .navigationTitle("Devices")
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { key in
                    store.setFleetKey(key)
                    server.refreshBonjour()
                    discovery.refresh()
                    showSuccess("Joined Fleet")
                }
            }
            .alert("Paste Invite Link", isPresented: $showTokenAlert) {
                TextField("ferry://join?v=2&k=...", text: $tokenDraft)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Join Fleet") {
                    joinWithToken(tokenDraft)
                    tokenDraft = ""
                }
                Button("Cancel", role: .cancel) { tokenDraft = "" }
            }
            .alert("Rename This iPhone", isPresented: $showRenameAlert) {
                TextField("Device name", text: $renameDraft)
                Button("Save") {
                    store.setDeviceName(renameDraft)
                    server.refreshBonjour()
                    showSuccess("Renamed to \(store.deviceName)")
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Rename Fleet", isPresented: $showRenameFleetAlert) {
                TextField("Fleet name", text: $fleetNameDraft)
                Button("Save") {
                    store.setFleetName(fleetNameDraft)
                    server.refreshBonjour()
                    showSuccess("Fleet renamed to \"\(store.effectiveFleetName)\"")
                }
                Button("Cancel", role: .cancel) {}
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
            .alert("Leave Fleet?", isPresented: $showUnpairConfirm) {
                Button("Leave", role: .destructive) {
                    store.setFleetKey(nil)
                    server.refreshBonjour()
                    discovery.refresh()
                    showSuccess("Left Fleet on this iPhone")
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This iPhone will no longer auto-accept transfers from your Fleet until you join again.")
            }
            .sheet(isPresented: $showPinSheet) {
                PinJoinSheet(store: store, discovery: discovery, server: server, preselectedPeer: nil) { msg in
                    showSuccess(msg)
                }
            }
            .sheet(isPresented: $showAddHost) {
                AddHostSheet(store: store, discovery: discovery) { msg in
                    showSuccess(msg)
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showInviteSheet, onDismiss: { server.closeInvite() }) {
                InviteDeviceSheet(store: store, server: server) { msg in
                    showSuccess(msg)
                }
            }
        }
    }

    private func showSuccess(_ msg: String) {
        FerryHaptics.success()
        toast = FerryToast(kind: .success, message: msg)
    }

    private func joinWithToken(_ raw: String) {
        do {
            let key = try FleetKey.fromToken(raw)
            store.setFleetKey(key)
            server.refreshBonjour()
            discovery.refresh()
            showSuccess("Joined Fleet")
        } catch {
            FerryHaptics.error()
            toast = FerryToast(kind: .error, message: error.localizedDescription)
        }
    }
}

// MARK: - Invite Sheet with Live Countdown

private struct InviteDeviceSheet: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var server: FerryServer
    let onCopied: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                if let fk = store.fleetKey {
                    if let img = QRImage.render(fk.token) {
                        Image(uiImage: img)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 216, height: 216)
                            .padding(14)
                            .background(.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }

                    if let pin = server.activeInvitePin {
                        VStack(spacing: 6) {
                            Text("6-DIGIT LAN PIN")
                                .font(.caption2.weight(.semibold))
                                .tracking(0.8)
                                .foregroundStyle(FerryTheme.sub)
                            Text("\(pin.prefix(3))  \(pin.suffix(3))")
                                .font(.system(size: 38, weight: .bold, design: .monospaced))
                                .foregroundStyle(FerryTheme.lime)
                            if let exp = server.inviteExpiresAt {
                                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                    let rem = max(0, Int(exp.timeIntervalSince(ctx.date)))
                                    Text(String(format: "Expires in %d:%02d", rem / 60, rem % 60))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(FerryTheme.sub)
                                }
                            }
                        }
                    }

                    Button {
                        UIPasteboard.general.string = fk.token
                        onCopied("Invite link copied")
                    } label: {
                        Label("Copy Invite Link", systemImage: "doc.on.doc")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(FerryTheme.lime, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(FerryPressButtonStyle())
                    .padding(.horizontal, 24)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FerryTheme.canvas.ignoresSafeArea())
            .navigationTitle("Add to Fleet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Tactile 6-Digit Segmented PIN Join Sheet

struct PinJoinSheet: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer
    let preselectedPeer: FerryPeer?
    let onPaired: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var digits = ""
    @State private var showManualHost = false
    @State private var manualHost = ""
    @State private var isJoining = false
    @State private var errorMsg: String?
    @FocusState private var pinFocused: Bool

    private var invitingPeer: FerryPeer? {
        if let p = preselectedPeer, p.online { return p }
        return discovery.peers.first(where: { $0.online && $0.inviting })
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                if let peer = invitingPeer {
                    HStack(spacing: 10) {
                        Image(systemName: peer.platformIcon)
                            .foregroundStyle(FerryTheme.lime)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Joining \(peer.name)’s Fleet")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(FerryTheme.ink)
                            Text("\(peer.via.label) · \(peer.host)")
                                .font(.caption)
                                .foregroundStyle(FerryTheme.sub)
                        }
                        Spacer()
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .foregroundStyle(FerryTheme.lime)
                    }
                    .padding(14)
                    .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FerryTheme.lime.opacity(0.3), lineWidth: 1))
                } else {
                    Text("Open Add to Fleet in Ferry on your Mac (or run `ferry invite` on Linux) and enter the 6-digit PIN.")
                        .font(.subheadline)
                        .foregroundStyle(FerryTheme.sub)
                        .multilineTextAlignment(.center)
                }

                // 6 segmented digit boxes backed by a hidden numeric TextField
                ZStack {
                    TextField("", text: $digits)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .focused($pinFocused)
                        .opacity(0.01)
                        .onChange(of: digits) { old, next in
                            let filtered = String(next.filter(\.isNumber).prefix(6))
                            if filtered != next { digits = filtered; return }
                            if filtered.count > old.count { FerryHaptics.selection() }
                            if filtered.count == 6 && !isJoining && (invitingPeer != nil || !manualHost.isEmpty) {
                                Task { await performPinJoin() }
                            }
                        }

                    HStack(spacing: 8) {
                        ForEach(0..<6, id: \.self) { idx in
                            if idx == 3 {
                                Text("–")
                                    .font(.title2.weight(.bold))
                                    .foregroundStyle(FerryTheme.sub)
                            }
                            let char = digitAt(idx)
                            let active = digits.count == idx
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(FerryTheme.surface)
                                .frame(width: 44, height: 56)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(active ? FerryTheme.lime : FerryTheme.hairline, lineWidth: active ? 1.5 : 1)
                                )
                                .overlay(
                                    Text(char)
                                        .font(.system(size: 26, weight: .bold, design: .monospaced))
                                        .foregroundStyle(FerryTheme.ink)
                                )
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { pinFocused = true }
                }

                if isJoining {
                    HStack(spacing: 10) {
                        ProgressView().tint(FerryTheme.lime)
                        Text("Verifying PIN & joining Fleet…")
                            .font(.subheadline)
                            .foregroundStyle(FerryTheme.sub)
                    }
                }

                if let err = errorMsg {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(FerryTheme.amber)
                        .multilineTextAlignment(.center)
                }

                DisclosureGroup("Specify Host IP Manually", isExpanded: $showManualHost) {
                    TextField("e.g. 192.168.50.10 or 100.77.61.100", text: $manualHost)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.body.monospaced())
                        .padding(11)
                        .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.top, 8)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(FerryTheme.sub)

                Spacer()
            }
            .padding(20)
            .background(FerryTheme.canvas.ignoresSafeArea())
            .navigationTitle("Join via PIN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Join") {
                        Task { await performPinJoin() }
                    }
                    .fontWeight(.bold)
                    .disabled(isJoining || digits.count != 6)
                }
            }
            .onAppear {
                discovery.refresh()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    pinFocused = true
                }
            }
        }
    }

    private func digitAt(_ idx: Int) -> String {
        guard idx < digits.count else { return "" }
        let i = digits.index(digits.startIndex, offsetBy: idx)
        return String(digits[i])
    }

    private func performPinJoin() async {
        isJoining = true
        errorMsg = nil
        defer { isJoining = false }

        do {
            let targetHost: String
            let targetPort: UInt16
            let manual = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !manual.isEmpty {
                if let colon = manual.lastIndex(of: ":"), let p = UInt16(manual[manual.index(after: colon)...]) {
                    targetHost = String(manual[..<colon])
                    targetPort = p
                } else {
                    targetHost = manual
                    targetPort = FerryConstants.defaultPort
                }
            } else if let inv = invitingPeer {
                targetHost = inv.host
                targetPort = inv.port
            } else {
                discovery.refresh()
                try await Task.sleep(nanoseconds: 850_000_000)
                guard let inv = discovery.peers.first(where: { $0.online && $0.inviting }) else {
                    throw NSError(
                        domain: "FerryJoin",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "No inviting device found. Open Add to Fleet on your Mac (or run 'ferry invite') or enter its IP below."]
                    )
                }
                targetHost = inv.host
                targetPort = inv.port
            }

            let client = FerryClient(host: targetHost, port: targetPort, deviceID: store.deviceID, fleetKey: nil, timeout: 10)
            let fk = try await client.joinViaPin(myName: store.deviceName, pin: digits)
            store.setFleetKey(fk)
            server.refreshBonjour()
            discovery.refresh()
            FerryHaptics.success()
            onPaired("Joined Fleet")
            dismiss()
        } catch {
            FerryHaptics.error()
            errorMsg = error.localizedDescription
            digits = ""
            pinFocused = true
        }
    }
}
