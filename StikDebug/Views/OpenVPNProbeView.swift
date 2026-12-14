#if DEBUG && canImport(StikLoopbackCore)
import SwiftUI

struct OpenVPNProbeView: View {
    @ObservedObject private var server = OpenVPNProbeServer.shared
    @State private var result = ""
    @State private var checking = false

    var body: some View {
        Form {
            Section {
                Text(verbatim: server.status)
                if let profile = server.profile {
                    ShareLink(item: profile) {
                        Label("Share OpenVPN Profile", systemImage: "square.and.arrow.up")
                    }
                    Button("Stop Server", role: .destructive) {
                        server.stop()
                        result = ""
                    }
                    .disabled(checking)
                } else {
                    Button("Start Server") { server.start() }
                }
            } footer: {
                Text("Import this profile in OpenVPN Connect once, even if you imported a profile from an earlier StikDebug build. Keep the profile private. Disconnect other VPNs and stop EMProxy first.")
            }

            if server.profile != nil {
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
    @Published private(set) var profile: URL?
    private var listener: OpenVPNLoopbackServer?

    private init() {}

    func start() {
        guard listener == nil else { return }
        do {
            let identity = try savedIdentity()
            let contents = try OpenVPNLoopbackServer.profile(identity: identity)
            let listener = try OpenVPNLoopbackServer(identity: identity)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("StikLoopback.ovpn")
            try Data(contents.utf8).write(to: url, options: [.atomic, .completeFileProtection])
            self.listener = listener
            profile = url
            BackgroundAudioManager.shared.requestStart()
            BackgroundLocationManager.shared.requestStart()
            refreshStatus()
        } catch {
            status = error.localizedDescription
        }
    }

    func stop() {
        guard let profile else { return }
        listener?.stop()
        listener = nil
        try? FileManager.default.removeItem(at: profile)
        self.profile = nil
        status = "Stopped"
        BackgroundAudioManager.shared.requestStop()
        BackgroundLocationManager.shared.requestStop()
    }

    func refreshStatus() {
        guard let listener else { return }
        status = String(localized: "Packets reflected: \(listener.reflectedPackets)")
    }

    private func savedIdentity() throws -> String {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        let url = directory.appendingPathComponent("StikLoopbackIdentity.json")
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            let identity = try OpenVPNLoopbackServer.generateIdentity()
            try Data(identity.utf8).write(to: url, options: [.atomic, .completeFileProtection])
            return identity
        }
    }
}
#endif
