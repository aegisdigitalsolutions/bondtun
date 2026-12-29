// More → Switches → Wi-Fi Aware test: pair your devices once, then see whether they link
// directly, in the app and in the tunnel (AwareLinkTest). Off unless started here.
import DeviceDiscoveryUI
import SwiftUI
import UIKit
import WiFiAware

@available(iOS 26.0, *)
struct AwareTestView: View {
    @EnvironmentObject var tunnel: TunnelService
    @State private var app = AwareReport(place: "App")
    @State private var inTunnel: AwareReport?

    var body: some View {
        Form {
            Section {
                Text("Checks whether your devices can link straight to each other, with no hotspot and no router. "
                     + "It only sends test messages: your lines and settings don't change.")
                    .font(.footnote)
            }
            // pairing uses the same service, and iOS lets only one use it at a time
            if app.running || inTunnel?.running == true {
                Section { Text("Stop the test to pair another device.").foregroundColor(.secondary) }
            } else {
                pairing
            }
            side("In the tunnel", inTunnel, off: "Turn Bondtun on first.") { action in
                if action == .start { app = await stopApp() }
                inTunnel = await tunnel.aware(AwareAsk(action: action))
            } footer: {
                "The one that matters: the tunnel keeps running with the phone locked. Start it on every device, "
                    + "lock them for 5 minutes, then look at the longest silence."
            }
            side("In the app", app, off: "") { action in
                if action == .start { await stopTunnel() }
                app = await AwareLinkTest.shared.handle(AwareAsk(action: action), place: "App")
            } footer: {
                "For comparison, if the tunnel can't: works only while Bondtun is open. Starting one stops the other. "
                    + "Either one stops by itself after \(AwareLinkTest.maxMinutes) minutes."
            }
            Section {
                Button("Copy results") {
                    UIPasteboard.general.string = [inTunnel?.text() ?? "Tunnel: Bondtun is off", app.text()].joined(separator: "\n\n")
                }
            }
        }
        .navigationTitle("Wi-Fi Aware test")
        .task {
            while !Task.isCancelled {
                app = await AwareLinkTest.shared.handle(AwareAsk(action: .read), place: "App")
                inTunnel = await tunnel.aware(AwareAsk(action: .read))
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Only one of the two can use the service at a time: the other is stopped
    /// first, and waited for (a stop takes a moment).
    private func stopApp() async -> AwareReport {
        var r = await AwareLinkTest.shared.handle(AwareAsk(action: .stop), place: "App")
        for _ in 0..<20 where r.running {
            try? await Task.sleep(for: .milliseconds(100))
            r = await AwareLinkTest.shared.handle(AwareAsk(action: .read), place: "App")
        }
        return r
    }

    private func stopTunnel() async {
        var r = await tunnel.aware(AwareAsk(action: .stop))
        for _ in 0..<20 where r?.running == true {
            try? await Task.sleep(for: .milliseconds(100))
            r = await tunnel.aware(AwareAsk(action: .read))
        }
        inTunnel = r
    }

    @ViewBuilder private var pairing: some View {
        Section {
            if let publish = WAPublishableService.allServices[AwareLinkTest.serviceName],
               let subscribe = WASubscribableService.allServices[AwareLinkTest.serviceName] {
                DevicePairingView(.wifiAware(.connecting(to: publish, from: .userSpecifiedDevices))) {
                    Label("Show this device", systemImage: "dot.radiowaves.left.and.right")
                } fallback: {
                    Text("Showing this device isn't available")
                }
                DevicePicker(.wifiAware(.connecting(to: .userSpecifiedDevices, from: subscribe))) { _ in
                } label: {
                    Label("Find the other device", systemImage: "magnifyingglass")
                } fallback: {
                    Text("Finding devices isn't available")
                }
            } else {
                Text("This build has no Wi-Fi Aware permission.")
            }
        } header: {
            Text("Pair, once per pair of devices")
        } footer: {
            Text("Tap Show on one device and Find on the other, then type the code.")
        }
    }

    private func side(_ title: String, _ report: AwareReport?, off: String,
                      act: @escaping (AwareAsk.Action) async -> Void,
                      footer: () -> String) -> some View {
        Section {
            if let report {
                Text(report.text()).font(.footnote.monospaced()).textSelection(.enabled)
                Button(report.running ? "Stop" : "Start") {
                    Task { await act(report.running ? .stop : .start) }
                }
            } else {
                Text(off).foregroundColor(.secondary)
            }
        } header: {
            Text(title)
        } footer: {
            Text(footer())
        }
    }
}
