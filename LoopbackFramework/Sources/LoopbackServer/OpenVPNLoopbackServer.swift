#if canImport(StikLoopbackCore)
import Foundation
import StikLoopbackCore

public final class OpenVPNLoopbackServer {
    public static let defaultPort: UInt16 = 51820

    public enum ServerError: LocalizedError {
        case identityGenerationFailed
        case invalidIdentity
        case startFailed(String)
        case roundTripFailed(String)

        public var errorDescription: String? {
            switch self {
            case .identityGenerationFailed: return "Could not generate OpenVPN loopback credentials."
            case .invalidIdentity: return "Could not read the OpenVPN loopback credentials."
            case .startFailed(let reason), .roundTripFailed(let reason): return reason
            }
        }
    }

    private let handle: OpaquePointer

    public static func generateIdentity() throws -> String {
        guard let identity = copyString(stik_loopback_generate_identity()) else {
            throw ServerError.identityGenerationFailed
        }
        return identity
    }

    public static func profile(identity: String, port: UInt16 = defaultPort) throws -> String {
        guard port != 0, let profile = identity.withCString({ copyString(stik_loopback_profile($0, port)) }) else {
            throw ServerError.invalidIdentity
        }
        return profile
    }

    public convenience init(identity: String, port: UInt16 = defaultPort) throws {
        guard port != 0 else { throw ServerError.startFailed("Choose a nonzero OpenVPN port.") }
        try self.init { failure in
            identity.withCString { stik_loopback_start($0, port, failure) }
        }
    }

    public convenience init() throws {
        try self.init { stik_loopback_start_shared($0) }
    }

    private init(start: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> OpaquePointer?) throws {
        var failure: UnsafeMutablePointer<CChar>?
        guard let handle = start(&failure) else {
            throw ServerError.startFailed(Self.copyString(failure) ?? "Could not start OpenVPN loopback.")
        }
        self.handle = handle
    }

    public var reflectedPackets: UInt64 {
        stik_loopback_reflected_packets(handle)
    }

    public static func testRoundTrip() throws {
        if let failure = copyString(stik_loopback_check()) {
            throw ServerError.roundTripFailed(failure)
        }
    }

    public func stop() {
        stik_loopback_stop(handle)
    }

    deinit {
        stik_loopback_free(handle)
    }

    private static func copyString(_ value: UnsafeMutablePointer<CChar>?) -> String? {
        guard let value else { return nil }
        defer { stik_loopback_free_string(value) }
        return String(cString: value)
    }
}
#endif
