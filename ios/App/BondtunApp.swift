import SwiftUI

@main
struct BondtunApp: App {
    @StateObject private var store = ConfigStore()
    @StateObject private var tunnel = TunnelService()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(tunnel)
                .task {
                    await tunnel.load()
                    await tunnel.syncOnDemand(store.config)
                }
                // settings apply on their own while connected (see TunnelService.applyIfRunning)
                .onChange(of: store.config) { config in
                    tunnel.applyIfRunning(config)
                    Task { await tunnel.syncOnDemand(config) }
                }
                .onChange(of: phase) { p in
                    guard p == .active else { return }
                    // profiles dropped into Files → On My iPhone → Bondtun, and ones from a link
                    store.rescan()
                    Task { await tunnel.refresh() }
                    Task { await store.refreshManaged(force: false) }
                }
                .onOpenURL { url in
                    if url.isFileURL {
                        // a .conf shared to Bondtun
                        if let name = try? store.importFile(url) { store.open(name) }
                        return
                    }
                    // mqvpn://host:port?key=…&pin=… opened from Safari / Notes
                    if let exit = ExitLink.parse(url.absoluteString) {
                        store.config.upsert(exit)
                    }
                }
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            HomeView()
                .tabItem { Label("Home", systemImage: "house.fill") }
            ProfilesView()
                .tabItem { Label("Profile", systemImage: "slider.horizontal.3") }
            NavigationStack { LocationsView() }
                .tabItem { Label("Location", systemImage: "globe") }
            LinesView()
                .tabItem { Label("Lines", systemImage: "point.3.connected.trianglepath.dotted") }
            MoreView()
                .tabItem { Label("More", systemImage: "ellipsis.circle") }
        }
    }
}
