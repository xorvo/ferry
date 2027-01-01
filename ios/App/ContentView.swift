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
                .badge(server.pendingOffers.count)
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
