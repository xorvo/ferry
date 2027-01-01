import CryptoKit
import SwiftUI

struct CreateFleetSheet: View {
    let defaultName: String
    let onCreate: (String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var nameDraft = ""
    @State private var visible = true

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Text("Your Fleet links all your devices for instant auto-accept transfers across LAN and Tailscale.")
                    .font(.caption)
                    .foregroundStyle(FerryTheme.sub)

                TextField("Fleet name", text: $nameDraft)
                    .padding(12)
                    .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FerryTheme.hairline, lineWidth: 1))

                Toggle(isOn: $visible) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Visible on LAN & Tailscale")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(FerryTheme.ink)
                        Text("New devices can see this Fleet and request to join")
                            .font(.caption)
                            .foregroundStyle(FerryTheme.sub)
                    }
                }
                .tint(FerryTheme.lime)

                Spacer()

                Button {
                    FerryHaptics.success()
                    let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    onCreate(trimmed.isEmpty ? defaultName : trimmed, visible)
                    dismiss()
                } label: {
                    Text("Create Fleet")
                        .font(.body.weight(.bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(FerryTheme.lime, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(FerryPressButtonStyle())
                .disabled(nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(20)
            .background(FerryTheme.canvas.ignoresSafeArea())
            .navigationTitle("Create Your Fleet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                if nameDraft.isEmpty { nameDraft = defaultName }
            }
        }
    }
}

struct FleetJoinWaitingSheet: View {
    let fleet: DiscoveredFleet
    @ObservedObject var store: FerryStore
    let onJoined: (String) -> Void
    let onError: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var safetyCode: String = ""
    @State private var statusText: String = "Sending request…"
    @State private var activeApprovers: [(client: FerryClient, token: String, certFP: String)] = []
    @State private var requestID: String = FerryCrypto.randomHex(16)

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                ProgressView()
                    .tint(FerryTheme.lime)
                    .scaleEffect(1.2)
                    .padding(.top, 16)

                VStack(spacing: 6) {
                    Text("Joining \(fleet.fleetName)")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(FerryTheme.ink)
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                        .multilineTextAlignment(.center)
                }

                if !safetyCode.isEmpty {
                    VStack(spacing: 4) {
                        Text("VERIFICATION CODE")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(FerryTheme.sub)
                        Text(safetyCode)
                            .font(.system(size: 34, weight: .bold, design: .monospaced))
                            .foregroundStyle(FerryTheme.lime)
                    }
                    .padding(.horizontal, 26)
                    .padding(.vertical, 12)
                    .background(FerryTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FerryTheme.lime.opacity(0.4), lineWidth: 1))
                }

                Text("Approve on any of your Fleet devices to unlock automatic transfers.")
                    .font(.caption)
                    .foregroundStyle(FerryTheme.sub)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                Spacer()
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FerryTheme.canvas.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        Task { await cancelAll() }
                        dismiss()
                    }
                }
            }
            .task {
                await runJoinFlow()
            }
            .onDisappear {
                Task { await cancelAll() }
            }
        }
    }

    private func cancelAll() async {
        let list = activeApprovers
        activeApprovers = []
        for item in list {
            await item.client.cancelFleetJoin(requestID: requestID, statusToken: item.token)
        }
    }

    private func runJoinFlow() async {
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPubHex = clientPriv.publicKey.rawRepresentation.hexString
        safetyCode = FerryCrypto.joinSafetyCode(clientPubHex: clientPubHex, fleetID: fleet.fleetID)

        let targets = fleet.approvers.isEmpty ? fleet.peers.filter(\.online) : fleet.approvers
        var submitted: [(client: FerryClient, token: String, certFP: String)] = []
        for peer in targets {
            let client = FerryClient(host: peer.host, port: peer.port, deviceID: store.deviceID, fleetKey: nil, timeout: 8)
            if let (resp, fp) = try? await client.submitFleetJoinRequest(
                requestID: requestID,
                myName: store.deviceName,
                clientPubHex: clientPubHex
            ) {
                submitted.append((client, resp.statusToken, fp))
            }
        }
        guard !submitted.isEmpty else {
            onError("No approver device in \(fleet.fleetName) accepted join requests")
            dismiss()
            return
        }
        activeApprovers = submitted
        statusText = "Waiting for approval on \(targets.map(\.name).joined(separator: ", "))…"

        let deadline = Date().addingTimeInterval(120)
        var live = submitted
        var rejectedCount = 0
        while !Task.isCancelled && Date() < deadline && !live.isEmpty {
            try? await Task.sleep(nanoseconds: 500_000_000)
            var remaining: [(client: FerryClient, token: String, certFP: String)] = []
            for item in live {
                guard let st = try? await item.client.pollFleetJoinStatus(requestID: requestID, statusToken: item.token) else {
                    remaining.append(item)
                    continue
                }
                if st.status == "approved" {
                    do {
                        let bundle = try item.client.decryptApprovedBundle(
                            requestID: requestID,
                            serverCertFP: item.certFP,
                            clientPriv: clientPriv,
                            status: st
                        )
                        try store.adoptFleetBundle(bundle)
                        for other in submitted where other.client !== item.client {
                            await other.client.cancelFleetJoin(requestID: requestID, statusToken: other.token)
                        }
                        activeApprovers = []
                        FerryHaptics.success()
                        onJoined("Joined \"\(bundle.fleetName)\"!")
                        dismiss()
                        return
                    } catch {
                        onError(error.localizedDescription)
                        dismiss()
                        return
                    }
                } else if st.status == "rejected" {
                    rejectedCount += 1
                } else {
                    remaining.append(item)
                }
            }
            live = remaining
            if live.isEmpty && rejectedCount > 0 {
                onError("Join request was declined")
                dismiss()
                return
            }
        }
        await cancelAll()
        if !Task.isCancelled {
            onError("Join request timed out")
            dismiss()
        }
    }
}
