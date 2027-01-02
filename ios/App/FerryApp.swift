import SwiftUI

@main
struct FerryApp: App {
    @StateObject private var store = FerryStore.shared
    @StateObject private var discovery = FerryDiscovery(store: FerryStore.shared)
    @StateObject private var server = FerryServer(store: FerryStore.shared)
    @Environment(\.scenePhase) private var scenePhase

    @State private var incomingJoinBanner: String?

    var body: some Scene {
        WindowGroup {
            ContentView(
                store: store,
                discovery: discovery,
                server: server,
                incomingJoinBanner: $incomingJoinBanner
            )
            .preferredColorScheme(.dark)
            .tint(Color(red: 0.76, green: 0.99, blue: 0.30)) // Ferry Lime #C1FC4C
            .task {
                Self.cleanupStaleTempFiles()
                store.reload()
                discovery.onHubsDiscovered = { [weak server] hubs in
                    server?.pullPendingFromHubs(hubs)
                }
                server.prepareForForeground()
                discovery.start()
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active:
                    store.reload()
                    server.prepareForForeground()
                    discovery.start()
                case .background:
                    server.prepareForBackground()
                    discovery.stop()
                default:
                    break
                }
            }
            .onOpenURL { url in
                guard url.scheme?.lowercased() == "ferry" else { return }
                if let key = try? FleetKey.fromToken(url.absoluteString) {
                    store.setFleetKey(key)
                    server.refreshBonjour()
                    discovery.refresh()
                    incomingJoinBanner = "Joined fleet \(key.fleetID.prefix(12))"
                }
            }
        }
    }

    private static func cleanupStaleTempFiles() {
        Task.detached(priority: .utility) {
            let tmp = FileManager.default.temporaryDirectory
            guard let items = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
            for u in items {
                let n = u.lastPathComponent
                if n.hasPrefix("ferry-up-") || n.hasPrefix("ferry-media-") || n.hasPrefix("ferry-photo-") || n.hasPrefix("ferry-share-") {
                    try? FileManager.default.removeItem(at: u)
                }
            }
        }
    }
}
