#if DEBUG && canImport(StikLoopbackCore)
import SwiftUI

struct OpenVPNProbeView: View {
    @ObservedObject private var server = OpenVPNProbeServer.shared
    @State private var result = ""
    @State private var checking = false
    private let profile = Bundle.main.url(forResource: "StikLoopback", withExtension: "ovpn")

    var body: some View {
        Form {
            Section {
                Text(verbatim: server.status)
                if let profile {
                    ShareLink(item: profile) {
                        Label("Share OpenVPN Profile", systemImage: "square.and.arrow.up")
                    }
                }
                if server.isRunning {
                    Button("Stop Server", role: .destructive) {
                        server.stop()
                        result = ""
                    }
                    .disabled(checking)
                } else {
                    Button("Start Server") { server.start() }
                }
            } footer: {
                Text("Import this profile in OpenVPN Connect once. Start the server before connecting. Disconnect other VPNs and stop EMProxy first.")
            }

            if server.isRunning {
                Section {
                    Button(checking ? "Testing…" : "Test Round Trip") {
                        checking = true
                        result = ""
                        Task {
                            do {
                                try await Task.detached { try OpenVPNLoopbackServer.testRoundTrip() }.value
                                result = String(localized: "Verified round trip through 10.7.0.1")
                            } catch {
                                result = error.localizedDescription
                            }
                            checking = false
                        }
                    }
                    .disabled(checking)
                    if !result.isEmpty {
                        Text(verbatim: result)
                    }
                } footer: {
                    Text("Test on Wi-Fi first. Leave the VPN connected, enable airplane mode with Wi-Fi off, then test again.")
                }
            }
        }
        .navigationTitle("OpenVPN Loopback")
        .task {
            while !Task.isCancelled {
                server.refreshStatus()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

@MainActor
private final class OpenVPNProbeServer: ObservableObject {
    static let shared = OpenVPNProbeServer()

    @Published private(set) var status = "Stopped"
    @Published private var listener: OpenVPNLoopbackServer?
    var isRunning: Bool { listener != nil }

    private init() {}

    func start() {
        guard listener == nil else { return }
        do {
            listener = try OpenVPNLoopbackServer()
            BackgroundAudioManager.shared.requestStart()
            BackgroundLocationManager.shared.requestStart()
            refreshStatus()
        } catch {
            status = error.localizedDescription
        }
    }

    func stop() {
        guard let listener else { return }
        listener.stop()
        self.listener = nil
        status = "Stopped"
        BackgroundAudioManager.shared.requestStop()
        BackgroundLocationManager.shared.requestStop()
    }

    func refreshStatus() {
        guard let listener else { return }
        status = String(localized: "Packets reflected: \(listener.reflectedPackets)")
    }
}
#endif
