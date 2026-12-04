import SwiftUI

@main
struct BondtunApp: App {
    @StateObject private var store = ConfigStore()
    @StateObject private var tunnel = TunnelService()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(tunnel)
                .task { await tunnel.load() }
                .onOpenURL { url in
                    // mqvpn://host:port?key=…&pin=… opened from Safari / Notes
                    if var exit = ExitLink.parse(url.absoluteString) {
                        if let i = store.config.exits.firstIndex(where: { $0.host == exit.host && $0.port == exit.port }) {
                            exit.id = store.config.exits[i].id
                            exit.name = store.config.exits[i].name
                            exit.flag = store.config.exits[i].flag
                            store.config.exits[i] = exit
                        } else {
                            store.config.exits.append(exit)
                        }
                        if store.config.activeExit == nil { store.config.activeExit = exit.id }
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
            LinesView()
                .tabItem { Label("Lines", systemImage: "point.3.connected.trianglepath.dotted") }
            RulesView()
                .tabItem { Label("Rules", systemImage: "list.bullet.rectangle") }
            NavigationStack { LocationsView() }
                .tabItem { Label("Location", systemImage: "globe") }
            MoreView()
                .tabItem { Label("More", systemImage: "ellipsis.circle") }
        }
    }
}
