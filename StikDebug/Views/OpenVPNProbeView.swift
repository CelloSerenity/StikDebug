#if DEBUG
import Darwin
import SwiftUI

struct OpenVPNProbeView: View {
    @State private var status = "Starting…"
    @State private var attempts = 0
    @State private var lastReceived: Date?
    @State private var restartRequested = false

    var body: some View {
        Form {
            Section {
                Text(verbatim: status)
                LabeledContent("Client resets", value: String(attempts))
                if let lastReceived {
                    LabeledContent("Last read") {
                        Text(lastReceived, style: .time)
                    }
                }
                Button("Restart Listener") { restartRequested = true }
            } footer: {
                Text("Start the probe profile in OpenVPN Connect, then return here. The listener counts handshake attempts without answering them. Restart after switching airplane mode to discard queued packets.")
            }
        }
        .navigationTitle("OpenVPN Probe")
        .task {
            repeat {
                restartRequested = false
                await listen()
                while !restartRequested && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            } while !Task.isCancelled
        }
    }

    @MainActor
    private func listen() async {
        attempts = 0
        lastReceived = nil
        let socketFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFD >= 0 else {
            status = String(cString: strerror(errno))
            return
        }
        defer { close(socketFD) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(51820).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            status = String(cString: strerror(errno))
            return
        }

        status = "Listening on 127.0.0.1:51820"
        var buffer = [UInt8](repeating: 0, count: 2048)
        while !Task.isCancelled && !restartRequested {
            let count = buffer.withUnsafeMutableBytes {
                recv(socketFD, $0.baseAddress, $0.count, MSG_DONTWAIT)
            }
            if count < 0 && errno != EAGAIN && errno != EINTR {
                status = String(cString: strerror(errno))
                return
            }
            if count >= 14 {
                let opcode = buffer[0] >> 3
                if opcode == 7 || opcode == 10 {
                    attempts += 1
                    lastReceived = Date()
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
#endif
