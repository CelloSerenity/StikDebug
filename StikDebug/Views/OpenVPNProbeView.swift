#if DEBUG && canImport(StikLoopback)
import StikLoopback
import SwiftUI

private func readResult(_ value: UnsafeMutablePointer<CChar>) -> String {
    defer { free(value) }
    return String(cString: value)
}

struct OpenVPNProbeView: View {
    @State private var status = "Stopped"
    @State private var result = ""
    @State private var checking = false
    @State private var profile: URL?

    var body: some View {
        Form {
            Section {
                Text(verbatim: status)
                if let profile {
                    ShareLink(item: profile) {
                        Label("Share OpenVPN Profile", systemImage: "square.and.arrow.up")
                    }
                    Button("Stop Server", role: .destructive) {
                        StikStop()
                        try? FileManager.default.removeItem(at: profile)
                        self.profile = nil
                        result = ""
                        status = "Stopped"
                    }
                    .disabled(checking)
                } else {
                    Button("Start Server") { start() }
                }
            } footer: {
                Text("Import the profile in OpenVPN Connect while StikDebug is running. The profile contains a private key and expires when StikDebug quits. Disconnect other VPNs and stop EMProxy first.")
            }

            if profile != nil {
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
            if profile == nil && readResult(StikStatus()) != "Stopped" {
                start()
            }
            while !Task.isCancelled {
                if profile != nil {
                    status = readResult(StikStatus())
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func start() {
        let contents = readResult(StikStart())
        guard contents.hasPrefix("client\n") else {
            status = contents
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("StikLoopback.ovpn")
        do {
            try Data(contents.utf8).write(to: url, options: [.atomic, .completeFileProtection])
            profile = url
            status = readResult(StikStatus())
        } catch {
            StikStop()
            status = error.localizedDescription
        }
    }
}
#endif
