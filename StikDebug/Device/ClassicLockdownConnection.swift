import Darwin
import Foundation
import idevice

enum ClassicLockdownConnection {
    static let errorDomain = "StikDebug.ClassicLockdown"
    static let serviceErrorDomain = "StikDebug.LockdownService"
    static let socketErrorDomain = "StikDebug.LockdownSocket"
    static let developerTunnelErrorDomain = "StikDebug.LockdownDeveloperTunnel"
    static let rejectedPairingCode = 1
    static let unavailableCode = 2
    private static let interruptedAuthenticationCode = 3
    static let networkUnavailableCode = 4

    static var isSupported: Bool {
        if #available(iOS 26.4, *) {
            return true
        }
        return false
    }

    static func diagnosticMessage(for error: Error) -> String? {
        let detail = error as NSError
        guard [errorDomain, serviceErrorDomain, socketErrorDomain, developerTunnelErrorDomain].contains(detail.domain) else { return nil }
        return detail.localizedDescription
    }

    static func createTunnel(pairingFileURL: URL) throws -> (adapter: OpaquePointer, handshake: OpaquePointer) {
        try createTunnel(pairingData: Data(contentsOf: pairingFileURL))
    }

    static func createTunnel(pairingData: Data) throws -> (adapter: OpaquePointer, handshake: OpaquePointer) {
        var pairing: OpaquePointer?
        let pairingError = pairingData.withUnsafeBytes {
            idevice_pairing_file_from_bytes($0.bindMemory(to: UInt8.self).baseAddress, UInt(pairingData.count), &pairing)
        }
        if let error = pairingError {
            idevice_error_free(error)
            throw rejectedPairing()
        }
        guard let pairing else { throw rejectedPairing() }
        defer { idevice_pairing_file_free(pairing) }

        let addresses = interfaceAddresses()
        guard !addresses.isEmpty else { throw networkUnavailable() }

        var lastError: Error = unavailable()
        var developerTunnelError: Error?
        var interruptedAuthenticationCount = 0
        for address in addresses {
            for bindSource in [false, true] {
                do {
                    return try createTunnel(pairing: pairing, address: address, bindSource: bindSource)
                } catch {
                    if (error as NSError).domain == developerTunnelErrorDomain {
                        developerTunnelError = error
                    }
                    if (error as NSError).domain == errorDomain, (error as NSError).code == rejectedPairingCode {
                        throw developerTunnelError ?? error
                    }
                    if (error as NSError).domain == errorDomain, (error as NSError).code == interruptedAuthenticationCode {
                        interruptedAuthenticationCount += 1
                    }
                    lastError = error
                }
            }
        }
        if interfaceAddresses().isEmpty { throw networkUnavailable() }
        if let developerTunnelError { throw developerTunnelError }
        if interruptedAuthenticationCount >= 2 { throw rejectedPairing() }
        throw lastError
    }

    static func pair(adapter: OpaquePointer, handshake: OpaquePointer) throws -> Data {
        var lockdown: OpaquePointer?
        if let error = lockdownd_connect_rsd(adapter, handshake, &lockdown) {
            throw ffiError(error, message: "Could not connect to the Remote Pairing lockdown service.")
        }
        guard let lockdown else { throw unavailable() }
        defer { lockdownd_client_free(lockdown) }

        enableWirelessDebuggingIfNeeded(lockdown: lockdown)
        let hostID = UUID().uuidString
        let systemBUID = UUID().uuidString
        return try pair(lockdown: lockdown, hostID: hostID, systemBUID: systemBUID)
    }

    private static func enableWirelessDebuggingIfNeeded(lockdown: OpaquePointer) {
        let domain = "com.apple.mobile.wireless_lockdown"
        var value: plist_t?
        if let error = lockdownd_get_value(lockdown, "EnableWifiDebugging", domain, &value) {
            idevice_error_free(error)
            return
        }
        guard let value else { return }
        defer { plist_free(value) }
        var enabled: UInt8 = 0
        plist_get_bool_val(value, &enabled)
        guard enabled == 0, let enabledValue = plist_new_bool(1) else { return }
        defer { plist_free(enabledValue) }
        if let error = lockdownd_set_value(lockdown, "EnableWifiDebugging", enabledValue, domain) {
            idevice_error_free(error)
        }
    }

    private static func pair(lockdown: OpaquePointer, hostID: String, systemBUID: String) throws -> Data {
        var pairing: OpaquePointer?
        if let error = lockdownd_pair(lockdown, hostID, systemBUID, "StikDebug", &pairing) {
            if error.pointee.code == 18 {
                throw ffiError(error, message: "iOS refused Lockdown pairing creation over Remote Pairing. Create a Lockdown pairing on a computer and import it in Settings.")
            }
            throw ffiError(error, message: "Could not create a Lockdown pairing through Remote Pairing. Unlock the device and approve any pairing prompt.")
        }
        guard let pairing else { throw unavailable() }
        defer { idevice_pairing_file_free(pairing) }

        var bytes: UnsafeMutablePointer<UInt8>?
        var size: UInt = 0
        if let error = idevice_pairing_file_serialize(pairing, &bytes, &size) {
            throw ffiError(error, message: "Could not serialize the Lockdown pairing created through Remote Pairing.")
        }
        guard let bytes else { throw unavailable() }
        defer { idevice_data_free(bytes, size) }
        guard let count = Int(exactly: size), count > 0 else { throw unavailable() }
        return Data(bytes: bytes, count: count)
    }

    private static func createTunnel(pairing: OpaquePointer, address: String, bindSource: Bool) throws -> (adapter: OpaquePointer, handshake: OpaquePointer) {
        let connection = try verifiedLockdownConnection(address: address, bindSource: bindSource)
        var lockdown: OpaquePointer?
        if let error = lockdownd_new(connection, &lockdown) {
            throw ffiError(error, message: "Could not open the Lockdown connection.")
        }
        guard let lockdown else { throw unavailable() }
        defer { lockdownd_client_free(lockdown) }

        if let error = lockdownd_start_session(lockdown, pairing) {
            let code = error.pointee.code
            let description = error.pointee.message.map { String(cString: $0).lowercased() } ?? ""
            let rejected = code == 18 || description.contains("invalidhostid") ||
                description.contains("invalidpairrecord") || description.contains("invalidcertificate") ||
                description.contains("unknownissuer") || description.contains("certificateexpired")
            if rejected {
                idevice_error_free(error)
                throw rejectedPairing()
            }
            if code == 1 && (description.contains("connection reset") || description.contains("broken pipe") ||
                             description.contains("early eof")) {
                idevice_error_free(error)
                throw NSError(domain: errorDomain, code: interruptedAuthenticationCode, userInfo: [
                    NSLocalizedDescriptionKey: "The device closed the Lockdown authentication session."
                ])
            }
            throw ffiError(error, message: "Could not authenticate the Lockdown session.")
        }

        do {
            return try createDeveloperTunnel(lockdown: lockdown, pairing: pairing, address: address, bindSource: bindSource)
        } catch {
            throw NSError(domain: developerTunnelErrorDomain, code: (error as NSError).code, userInfo: [
                NSLocalizedDescriptionKey: diagnosticMessage(for: error) ?? "Could not establish the Lockdown developer tunnel."
            ])
        }
    }

    private static func createDeveloperTunnel(lockdown: OpaquePointer, pairing: OpaquePointer, address: String, bindSource: Bool) throws -> (adapter: OpaquePointer, handshake: OpaquePointer) {
        let proxy = try connectCoreDeviceProxy(lockdown: lockdown, pairing: pairing, address: address, bindSource: bindSource)
        var rsdPort: UInt16 = 0
        if let error = core_device_proxy_get_server_rsd_port(proxy, &rsdPort) {
            core_device_proxy_free(proxy)
            throw ffiError(error, message: "Could not read the CoreDevice service port.")
        }

        var adapter: OpaquePointer?
        if let error = core_device_proxy_create_tcp_adapter(proxy, &adapter) {
            throw ffiError(error, message: "Could not create the Lockdown tunnel.")
        }
        guard let adapter else { throw unavailable() }
        do {
            var stream: OpaquePointer?
            if let error = adapter_connect(adapter, rsdPort, &stream) {
                throw ffiError(error, message: "Could not connect to Remote Service Discovery.")
            }
            guard let stream else { throw unavailable() }
            var handshake: OpaquePointer?
            if let error = rsd_handshake_new(stream, &handshake) {
                throw ffiError(error, message: "Could not read Remote Service Discovery.")
            }
            guard let handshake else { throw unavailable() }
            return (adapter, handshake)
        } catch {
            adapter_free(adapter)
            throw error
        }
    }

    private static func connectCoreDeviceProxy(lockdown: OpaquePointer, pairing: OpaquePointer, address: String, bindSource: Bool) throws -> OpaquePointer {
        var lastError: Error = unavailable()
        var handshakeError: Error?
        for bindLoopback in [false, true] {
            var port: UInt16 = 0
            var usesSSL = false
            if let error = lockdownd_start_service(lockdown, "com.apple.internal.devicecompute.CoreDeviceProxy", &port, &usesSSL) {
                let detail = ffiError(error, message: "Could not start CoreDeviceProxy over Lockdown.")
                throw handshakeError ?? detail
            }
            guard port != 0 else { throw handshakeError ?? unavailable() }

            do {
                let service = try openSocket(port: port, address: address, bindSource: bindLoopback && bindSource, bindLoopback: bindLoopback)
                if usesSSL, let error = idevice_start_session(service, pairing, false) {
                    idevice_free(service)
                    throw ffiError(error, message: "Could not authenticate CoreDeviceProxy.")
                }

                var proxy: OpaquePointer?
                if let error = core_device_proxy_new(service, &proxy) {
                    let description = error.pointee.message.map { String(cString: $0).lowercased() } ?? ""
                    let message: String
                    if description.contains("connection reset") || description.contains("broken pipe") || description.contains("early eof") || description.contains("unexpected eof") {
                        message = "The device closed the CoreDeviceProxy tunnel during its handshake."
                    } else if description.contains("timed out") || description.contains("timeout") {
                        message = "The CoreDeviceProxy tunnel handshake timed out."
                    } else {
                        message = "CoreDeviceProxy tunnel handshake failed."
                    }
                    let detail = ffiError(error, message: message)
                    handshakeError = detail
                    throw detail
                }
                guard let proxy else { throw unavailable() }
                return proxy
            } catch {
                lastError = error
            }
        }
        throw handshakeError ?? lastError
    }

    private static func verifiedLockdownConnection(address: String, bindSource: Bool) throws -> OpaquePointer {
        let connection = try openSocket(port: 62078, address: address, bindSource: bindSource)
        var type: UnsafeMutablePointer<CChar>?
        if let error = idevice_get_type(connection, &type) {
            idevice_free(connection)
            throw ffiError(error, message: "Direct Lockdown QueryType failed.")
        }
        defer { if let type { idevice_string_free(type) } }
        guard let type, String(cString: type) == "com.apple.mobile.lockdown" else {
            idevice_free(connection)
            throw unavailable()
        }
        return connection
    }

    private static func interfaceAddresses() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }
        var current = interfaces
        var addresses: [String] = []
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let flags = entry.pointee.ifa_flags
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  flags & UInt32(IFF_UP) != 0,
                  flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let name = entry.pointee.ifa_name,
                  ["en0", "bridge100"].contains(String(cString: name)) else { continue }
            var ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard ip.s_addr != 0 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil else { continue }
            let value = String(cString: buffer)
            if !addresses.contains(value) { addresses.append(value) }
        }
        return addresses
    }

    // The local transport uses the two verified socket forms documented by ldprobe.
    // Lockdown still authenticates every service session with the Classic pairing record.
    private static func openSocket(port: UInt16, address: String, bindSource: Bool, bindLoopback: Bool = true) throws -> OpaquePointer {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw socketError("Socket creation", code: errno) }
        defer { close(fd) } // idevice_from_fd duplicates the descriptor.

        var disableIPv6Only: Int32 = 0
        var noSigPipe: Int32 = 1
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &disableIPv6Only, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw socketError("Socket configuration", code: errno)
        }
        if bindLoopback {
            var interface = if_nametoindex("lo0")
            guard interface != 0 else { throw socketError("Loopback interface lookup", code: ENODEV) }
            guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &interface, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                throw socketError("Interface binding", code: errno)
            }
        }

        func mappedAddress(_ ip: String, port: UInt16) throws -> sockaddr_in6 {
            var result = sockaddr_in6()
            result.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            result.sin6_family = sa_family_t(AF_INET6)
            result.sin6_port = port.bigEndian
            guard ("::ffff:" + ip).withCString({ inet_pton(AF_INET6, $0, &result.sin6_addr) }) == 1 else {
                throw unavailable()
            }
            return result
        }

        if bindSource {
            var source = try mappedAddress(address, port: 0)
            let result = withUnsafePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard result == 0 else { throw socketError("Source address binding", code: errno) }
        }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw socketError("Nonblocking socket configuration", code: errno)
        }
        var destination = try mappedAddress(bindSource ? "0.0.0.0" : address, port: port)
        let result = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS || errno == EWOULDBLOCK else {
                throw socketError("Direct TCP connection", code: errno)
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&descriptor, 1, 1500)
            guard ready > 0 else {
                throw socketError("Direct TCP connection", code: ready == 0 ? ETIMEDOUT : errno)
            }
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
                throw Self.socketError("Direct TCP connection status", code: errno)
            }
            guard socketError == 0 else { throw Self.socketError("Direct TCP connection", code: socketError) }
        }

        var connection: OpaquePointer?
        if let error = idevice_from_fd(fd, "StikDebug", &connection) {
            throw ffiError(error, message: "Could not open the local device socket.")
        }
        guard let connection else { throw unavailable() }
        return connection
    }

    private static func rejectedPairing() -> NSError {
        NSError(domain: errorDomain, code: rejectedPairingCode, userInfo: [
            NSLocalizedDescriptionKey: "The Lockdown pairing expired or was rejected. Connect the Loopback VPN and renew the Lockdown pairing in StikDebug Settings."
        ])
    }

    private static func unavailable() -> NSError {
        NSError(domain: errorDomain, code: unavailableCode, userInfo: [
            NSLocalizedDescriptionKey: "The direct Lockdown connection is unavailable. Connect to Wi-Fi or enable Personal Hotspot and try again."
        ])
    }

    private static func networkUnavailable() -> NSError {
        NSError(domain: errorDomain, code: networkUnavailableCode, userInfo: [
            NSLocalizedDescriptionKey: "Connect to Wi-Fi or enable Personal Hotspot, then try again."
        ])
    }

    private static func socketError(_ stage: String, code: Int32) -> NSError {
        NSError(domain: socketErrorDomain, code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: "\(stage) failed (OS error \(code)). Check that Wi-Fi or Personal Hotspot is enabled."
        ])
    }

    private static func ffiError(_ error: UnsafeMutablePointer<IdeviceFfiError>, message: String) -> NSError {
        let code = Int(error.pointee.code)
        let subcode = error.pointee.sub_code
        idevice_error_free(error)
        let errorCode = subcode == 0 ? "code \(code)" : "code \(code), subcode \(subcode)"
        return NSError(domain: serviceErrorDomain, code: code, userInfo: [
            NSLocalizedDescriptionKey: "\(message) (\(errorCode))"
        ])
    }
}
