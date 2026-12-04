import Foundation
import ROGBridgeProtocol

/// Raw kernel channel for the privileged daemon. Unlike ROGACPIBridgeClient it
/// hands back the reply even when validation would reject it, so a failure can
/// still be logged with its request ID, status, object type and raw value.
/// It still exposes only the fixed requests the bridge defines.
public final class ROGACPIKernelChannel {
    private let transport: any ROGACPITransport

    public init() throws { transport = try ROGIOKitTransport() }

    public func metadata() throws -> ROGACPIBridgeMetadata { try transport.metadata() }

    public func queryCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        try transport.queryThermalCapability()
    }

    public func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try transport.requestThermalMode(mode)
    }

    public func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsFanCurveWrite else { throw ROGACPIBridgeError.fanCurveWriteUnavailable }
        return try transport.requestFanCurve(request)
    }

    public func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsFanSpeedRead else { throw ROGACPIBridgeError.fanReadUnavailable }
        return try transport.queryFanSpeed(channel)
    }

    public func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        guard try metadata().supportsFactoryFanCurveRead else { throw ROGACPIBridgeError.fanCurveReadUnavailable }
        return try transport.queryFactoryFanCurve(channel, mode: mode)
    }

    public func queryBatteryLimit() throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsBatteryLimit else { throw ROGACPIBridgeError.controlUnavailable }
        return try transport.queryBatteryLimit()
    }

    public func requestBatteryLimit(_ limit: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsBatteryLimit else { throw ROGACPIBridgeError.controlUnavailable }
        return try transport.requestBatteryLimit(limit)
    }

    public func queryScreenOverdrive() throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsScreenOverdrive else { throw ROGACPIBridgeError.controlUnavailable }
        return try transport.queryScreenOverdrive()
    }

    public func requestScreenOverdrive(_ enabled: Bool) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsScreenOverdrive else { throw ROGACPIBridgeError.controlUnavailable }
        return try transport.requestScreenOverdrive(enabled)
    }

    public func queryOverdriveSupport() throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsOverdriveSupport else { throw ROGACPIBridgeError.controlUnavailable }
        return try transport.queryOverdriveSupport()
    }

    public func requestKeyboardBrightness(_ level: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsKeyboardBrightnessWrite else { throw ROGACPIBridgeError.controlUnavailable }
        return try transport.requestKeyboardBrightness(level)
    }

    public func drainATKEvents() throws -> [UInt32] {
        guard try metadata().supportsATKEventPolling else { throw ROGACPIBridgeError.controlUnavailable }
        return try transport.drainATKEvents()
    }

    public func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws {
        let capabilities = try metadata()
        guard capabilities.supportsATKEventPolling,
              capabilities.supportsATKEventInitialization else {
            throw ROGACPIBridgeError.controlUnavailable
        }
        try transport.subscribeATKEvents(handler)
    }

    public func queryControl(_ control: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        switch control {
        case UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT),
             UInt32(ROG_ACPI_CONTROL_READ_BATTERY_STATUS): return try queryBatteryLimit()
        case UInt32(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE),
             UInt32(ROG_ACPI_CONTROL_READ_OVERDRIVE): return try queryScreenOverdrive()
        case UInt32(ROG_ACPI_CONTROL_OVERDRIVE_SUPPORT),
             UInt32(ROG_ACPI_CONTROL_READ_OVERDRIVE_SUPPORT): return try queryOverdriveSupport()
        default: throw ROGACPIBridgeError.controlUnavailable
        }
    }

    public func setControl(_ control: UInt32, value: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        switch control {
        case UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT_WRITE): return try requestBatteryLimit(value)
        case UInt32(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE):
            guard value <= 1 else { throw ROGACPIBridgeError.controlUnavailable }
            return try requestScreenOverdrive(value == 1)
        case UInt32(ROG_ACPI_CONTROL_KEYBOARD_BRIGHTNESS): return try requestKeyboardBrightness(value)
        default: throw ROGACPIBridgeError.controlUnavailable
        }
    }
}
