import Foundation
import ROGXPCProtocol

/// Picks the privileged daemon when it is usable, and otherwise the direct
/// kernel path for explicit root recovery when the daemon is absent/refuses.
/// A timed-out handshake is not proof of absence: never fall back on timeout.
public enum ROGBridgeChannel {
    public static func make() throws -> any ROGACPITransport {
        try make(located: ROGXPCLocator.locate(), effectiveUserID: geteuid())
    }

    /// Offline seam: tests never need a live Mach service or root IOKit path.
    static func make(located: ROGXPCLocator.Outcome, effectiveUserID: uid_t,
                     makeDirect: () throws -> any ROGACPITransport = { try ROGIOKitTransport() }) throws -> any ROGACPITransport {
        if case .available(let transport) = located { return transport }
        if case .timedOut = located { throw ROGACPIBridgeError.timedOut }
        if effectiveUserID == 0 { return try makeDirect() }
        switch located {
        case .rejected(let reason): throw ROGACPIBridgeError.daemonRejected(reason)
        case .timedOut: throw ROGACPIBridgeError.timedOut
        case .absent, .available: throw ROGACPIBridgeError.daemonUnavailable
        }
    }
}

/// Locates the daemon without assuming it exists: one bounded handshake decides
/// between available, refused, and not installed.
enum ROGXPCLocator {
    enum Outcome {
        case available(ROGXPCTransport)
        case rejected(String)
        case absent
        case timedOut
    }

    static func locate(transport: ROGXPCTransport = ROGXPCTransport(),
                       handshakeTimeout: TimeInterval = 5) -> Outcome {
        do {
            let status = try transport.handshake(timeout: handshakeTimeout)
            if let failure = status.failure {
                transport.invalidate()
                switch failure {
                case .daemonNotAuthorized, .daemonNotConfigured:
                    return .rejected(status.detail ?? failure.rawValue)
                default:
                    return .absent
                }
            }
            return .available(transport)
        } catch {
            transport.invalidate()
            if error as? ROGACPIBridgeError == .timedOut { return .timedOut }
            return .absent
        }
    }
}
