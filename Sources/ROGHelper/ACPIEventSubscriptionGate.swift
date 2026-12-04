import Foundation
import ROGACPIBridgeKit

/// Tests can disable the automatic subscription without starting a real helper
/// or IOKit channel. Production performs one bounded capability lookup.
protocol ACPIEventSubscriptionGating: Sendable {
    func shouldAttempt() async -> Bool
}

struct ReadyACPIEventSubscriptionGate: ACPIEventSubscriptionGating {
    func shouldAttempt() async -> Bool { true }
}

struct DisabledACPIEventSubscriptionGate: ACPIEventSubscriptionGating {
    func shouldAttempt() async -> Bool { false }
}
