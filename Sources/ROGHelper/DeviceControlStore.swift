import Foundation
import ROGBridgeProtocol

/// G-Helper-style local device preferences. The firmware exposes no configured
/// charge-limit readback, and startup never replays a write automatically.
@MainActor
final class DeviceControlStore {
    static let shared = DeviceControlStore()
    static let batteryLimits: [UInt32] = [60, 80, 100]

    private let defaults: UserDefaults?
    private let key = "charge_limit"

    init(defaults: UserDefaults? = .standard) { self.defaults = defaults }

    var batteryLimit: UInt32? {
        guard let value = defaults?.object(forKey: key) as? NSNumber else { return nil }
        let limit = value.uint32Value
        return Self.batteryLimits.contains(limit) ? limit : nil
    }

    func setBatteryLimit(_ limit: UInt32) {
        guard Self.batteryLimits.contains(limit) else { return }
        defaults?.set(Int(limit), forKey: key)
    }
}
