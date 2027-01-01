import SwiftUI

struct ContentView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var discovery: FerryDiscovery
    @ObservedObject var server: FerryServer
    @Binding var incomingJoinBanner: String?

    @State private var selectedTab = 0
    @State private var showScannerFromSend = false
    @State private var showPinFromSend = false
    @State private var pinTargetPeer: FerryPeer?
    @State private var statusToast: FerryToast?

    private var activePendingOffer: PendingIncomingOffer? {
        server.pendingOffers.first
    }

    private var activePendingJoin: PendingJoinRequest? {
        activePendingOffer == nil ? server.pendingJoinRequests.first : nil
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            SendTabView(
                store: store,
                discovery: discovery,
                server: server,
                toast: $statusToast,
                onOpenPairQR: { showScannerFromSend = true },
                onOpenPairPIN: { peer in
                    pinTargetPeer = peer
                    showPinFromSend = true
                }
            )
            .tabItem { Label("Send", systemImage: "paperplane.fill") }
            .tag(0)

            ReceiveTabView(store: store, server: server, toast: $statusToast)
                .tabItem { Label("Receive", systemImage: "tray.and.arrow.down.fill") }
                .badge(server.pendingOffers.count + server.pendingJoinRequests.count)
                .tag(1)

            DevicesTabView(store: store, discovery: discovery, server: server, toast: $statusToast)
                .tabItem { Label("Devices", systemImage: "laptopcomputer.and.iphone") }
                .tag(2)
        }
        .onChange(of: incomingJoinBanner) { _, msg in
            guard let msg else { return }
            statusToast = FerryToast(kind: .success, message: msg)
            incomingJoinBanner = nil
        }
        .onChange(of: server.lastArrival) { _, rec in
            guard let rec else { return }
            FerryHaptics.success()
            let summary = rec.kind == "text"
                ? "Copied text from \(rec.senderName)"
                : "Received \(rec.title) from \(rec.senderName)"
            statusToast = FerryToast(
                kind: .info,
                message: summary,
                actionLabel: selectedTab == 1 ? nil : "View",
                onAction: selectedTab == 1 ? nil : { selectedTab = 1 }
            )
        }
        .onChange(of: server.pendingOffers.first?.id) { _, newID in
            if newID != nil {
                FerryHaptics.warning()
            }
        }
        .onChange(of: server.pendingJoinRequests.first?.id) { _, newID in
            if newID != nil {
                FerryHaptics.warning()
            }
        }
        .sheet(item: Binding(
            get: { activePendingJoin },
            set: { newVal in
                if newVal == nil, let cur = activePendingJoin {
                    server.respondToJoinRequest(id: cur.id, approve: false)
                }
            }
        )) { req in
            IncomingJoinRequestSheet(req: req, fleetName: store.effectiveFleetName) { approve in
                if approve { FerryHaptics.success() } else { FerryHaptics.tap() }
                server.respondToJoinRequest(id: req.id, approve: approve)
                statusToast = FerryToast(
                    kind: approve ? .success : .info,
                    message: approve ? "Approved \(req.name) into \(store.effectiveFleetName)" : "Declined \(req.name)"
                )
            }
            .presentationDetents([.medium])
            .interactiveDismissDisabled()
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
                if decision == .decline {
                    FerryHaptics.tap()
                } else {
                    FerryHaptics.success()
                }
                server.respondToOffer(id: offer.id, decision: decision)
                if decision == .acceptAndTrust {
                    discovery.refresh()
                }
            }
            .presentationDetents([.medium])
            .interactiveDismissDisabled()
        }
        .sheet(isPresented: $showScannerFromSend) {
            QRScannerSheet { key in
                store.setFleetKey(key)
                server.refreshBonjour()
                discovery.refresh()
                statusToast = FerryToast(kind: .success, message: "Paired with My Devices")
            }
        }
        .sheet(isPresented: $showPinFromSend) {
            PinJoinSheet(store: store, discovery: discovery, server: server, preselectedPeer: pinTargetPeer) { msg in
                statusToast = FerryToast(kind: .success, message: msg)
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
                ZStack {
                    Circle()
                        .fill(FerryTheme.lime.opacity(0.14))
                        .frame(width: 72, height: 72)
                    Image(systemName: iconName)
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(FerryTheme.lime)
                }
                .padding(.top, 8)

                VStack(spacing: 6) {
                    Text("\(offer.senderName) wants to send")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FerryTheme.sub)
                    Text(offer.summary)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(FerryTheme.ink)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    Text("Destination: \(offer.destinationLabel)")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                }
                .padding(.horizontal)

                VStack(spacing: 10) {
                    Button {
                        onDecide(.acceptAndTrust)
                    } label: {
                        Text("Accept & Always Trust")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(FerryTheme.lime, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(FerryPressButtonStyle())

                    Button {
                        onDecide(.accept)
                    } label: {
                        Text("Accept Once")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(FerryTheme.ink)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(FerryPressButtonStyle())

                    Button(role: .destructive) {
                        onDecide(.decline)
                    } label: {
                        Text("Decline")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(FerryPressButtonStyle())
                }
                .padding(.horizontal, 18)

                Text("“Always Trust” pairs your devices once so future transfers arrive automatically without prompting.")
                    .font(.caption2)
                    .foregroundStyle(FerryTheme.sub)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FerryTheme.canvas.ignoresSafeArea())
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

private struct IncomingJoinRequestSheet: View {
    let req: PendingJoinRequest
    let fleetName: String
    let onDecide: (Bool) -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Text("FLEET JOIN REQUEST")
                        .font(.caption2.weight(.bold))
                        .tracking(0.8)
                        .foregroundStyle(FerryTheme.sub)
                    Text("\(req.name) wants to join \"\(fleetName)\"")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(FerryTheme.ink)
                        .multilineTextAlignment(.center)
                    Text(req.platform.capitalized)
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                }
                .padding(.top, 14)

                VStack(spacing: 4) {
                    Text("VERIFICATION CODE")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(FerryTheme.sub)
                    Text(req.safetyCode)
                        .font(.system(size: 34, weight: .bold, design: .monospaced))
                        .foregroundStyle(FerryTheme.lime)
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 12)
                .background(FerryTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(FerryTheme.lime.opacity(0.4), lineWidth: 1))

                VStack(spacing: 10) {
                    Button {
                        onDecide(true)
                    } label: {
                        Text("Approve into Fleet")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(FerryTheme.lime, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(FerryPressButtonStyle())

                    Button(role: .destructive) {
                        onDecide(false)
                    } label: {
                        Text("Decline")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(FerryPressButtonStyle())
                }
                .padding(.horizontal, 20)
            }
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FerryTheme.canvas.ignoresSafeArea())
            .navigationTitle("Fleet Join Request")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
