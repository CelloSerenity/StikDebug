#if DEBUG && canImport(StikLoopback)
import StikLoopback
import SwiftUI

private func readResult(_ value: UnsafeMutablePointer<CChar>) -> String {
    defer { free(value) }
    return String(cString: value)
}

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
                Text("Import the profile in OpenVPN Connect once, then use it whenever you start the server. Keep the profile private. Disconnect other VPNs and stop EMProxy first.")
            }

            if server.profile != nil {
                Section {
                    Button(checking ? "Testing…" : "Test Round Trip") {
                        checking = true
                        result = ""
                        Task {
                            result = await Task.detached { readResult(StikCheck()) }.value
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

    private init() {}

    func start() {
        guard profile == nil else { return }
        do {
            let identity = try savedIdentity()
            let contents = identity.withCString { readResult(StikStart(UnsafeMutablePointer(mutating: $0))) }
            guard contents.hasPrefix("client\n") else {
                status = contents
                return
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("StikLoopback.ovpn")
            do {
                try Data(contents.utf8).write(to: url, options: [.atomic, .completeFileProtection])
            } catch {
                StikStop()
                throw error
            }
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
        StikStop()
        try? FileManager.default.removeItem(at: profile)
        self.profile = nil
        status = "Stopped"
        BackgroundAudioManager.shared.requestStop()
        BackgroundLocationManager.shared.requestStop()
    }

    func refreshStatus() {
        guard profile != nil else { return }
        status = readResult(StikStatus())
    }

    private func savedIdentity() throws -> String {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        let url = directory.appendingPathComponent("OpenVPNLoopbackIdentity.json")
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            let identity = readResult(StikGenerateIdentity())
            guard identity.hasPrefix("{") else {
                throw NSError(domain: "StikDebug", code: 1, userInfo: [NSLocalizedDescriptionKey: identity])
            }
            try Data(identity.utf8).write(to: url, options: [.atomic, .completeFileProtection])
            return identity
        }
    }
}
#endif
