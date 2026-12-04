import XCTest
import Foundation
import ROGBridgeProtocol
import ROGXPCProtocol
@testable import ROGACPIBridgeKit

/// A legacy daemon response: ABI 2 and the reviewed firmware profile, but no
/// new capability flags. The fixture fails the test if any additive selector
/// reaches its NSXPC interface.
private final class LegacyWireService: NSObject, NSXPCListenerDelegate,
                                      ROGBridgeXPCService, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    private var selectors = 0

    var selectorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return selectors
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
        connection.exportedObject = self
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.resume()
        return true
    }

    func stop() {
        lock.lock()
        let active = connections
        connections.removeAll()
        lock.unlock()
        active.forEach { $0.invalidate() }
    }

    func bridgeStatus(withReply reply: @escaping ([String: Any]) -> Void) {
        reply(ROGBridgeXPCStatus(
            abi: UInt64(ROG_ACPI_BRIDGE_ABI),
            firmwareProfile: rogReviewedFirmwareProfile,
            supportsThermalModeWrite: false).dictionary)
    }

    private func receivedUnexpectedSelector(_ reply: @escaping ([String: Any]) -> Void) {
        lock.lock()
        selectors += 1
        lock.unlock()
        reply(ROGBridgeXPCResult(failure: .daemonNotConfigured,
                                 detail: "legacy fixture has no additive selector").dictionary)
    }

    func queryCapability(withReply reply: @escaping ([String: Any]) -> Void) { receivedUnexpectedSelector(reply) }
    func requestThermalMode(_ mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { receivedUnexpectedSelector(reply) }
    func queryFanSpeed(_ channel: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { receivedUnexpectedSelector(reply) }
    func queryFactoryFanCurve(_ channel: UInt32, mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { receivedUnexpectedSelector(reply) }
    func requestFanCurve(_ channel: UInt32, mode: UInt32, factoryRequestID: UInt64,
                         percentages: [NSNumber], withReply reply: @escaping ([String: Any]) -> Void) {
        receivedUnexpectedSelector(reply)
    }
    func queryControl(_ control: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { receivedUnexpectedSelector(reply) }
    func setControl(_ control: UInt32, value: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { receivedUnexpectedSelector(reply) }
    func drainATKEvents(withReply reply: @escaping ([String: Any]) -> Void) { receivedUnexpectedSelector(reply) }
    func subscribeATKEvents(endpoint: NSXPCListenerEndpoint,
                            withReply reply: @escaping ([String: Any]) -> Void) { receivedUnexpectedSelector(reply) }
}

/// Records the exact control IDs crossing an anonymous XPC connection. The
/// high-level client must address each firmware method with its stable ID.
private final class ControlWireService: NSObject, NSXPCListenerDelegate,
                                       ROGBridgeXPCService, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    private var reads: [UInt32] = []
    private var writes: [(control: UInt32, value: UInt32)] = []
    private var unexpected = 0

    func snapshot() -> (reads: [UInt32], writes: [(control: UInt32, value: UInt32)], unexpected: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (reads, writes, unexpected)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
        connection.exportedObject = self
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.resume()
        return true
    }

    func stop() {
        lock.lock()
        let active = connections
        connections.removeAll()
        lock.unlock()
        active.forEach { $0.invalidate() }
    }

    func bridgeStatus(withReply reply: @escaping ([String: Any]) -> Void) {
        reply(ROGBridgeXPCStatus(
            abi: UInt64(ROG_ACPI_BRIDGE_ABI),
            firmwareProfile: rogReviewedFirmwareProfile,
            supportsThermalModeWrite: false,
            supportsBatteryLimit: true,
            supportsScreenOverdrive: true,
            supportsOverdriveSupport: true,
            supportsKeyboardBrightnessWrite: true).dictionary)
    }

    func queryControl(_ control: UInt32, withReply reply: @escaping ([String: Any]) -> Void) {
        lock.lock()
        reads.append(control)
        lock.unlock()
        let raw: UInt64
        switch control {
        case UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT):
            raw = 0x00090000
        case UInt32(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE),
             UInt32(ROG_ACPI_CONTROL_OVERDRIVE_SUPPORT):
            raw = 0x00010001
        default:
            refuse(reply)
            return
        }
        var payload = ROGBridgeXPCResult(requestID: 91, evaluationStatus: 0,
                                         objectType: UInt32(ROG_ACPI_OBJECT_INTEGER.rawValue),
                                         rawValue: raw).dictionary
        payload[ROGBridgeXPCKey.control] = NSNumber(value: control)
        reply(payload)
    }

    func setControl(_ control: UInt32, value: UInt32,
                    withReply reply: @escaping ([String: Any]) -> Void) {
        lock.lock()
        writes.append((control, value))
        lock.unlock()
        var payload = ROGBridgeXPCResult(requestID: 92, evaluationStatus: 0,
                                         objectType: UInt32(ROG_ACPI_OBJECT_INTEGER.rawValue),
                                         rawValue: 1).dictionary
        payload[ROGBridgeXPCKey.control] = NSNumber(value: control)
        reply(payload)
    }

    private func refuse(_ reply: @escaping ([String: Any]) -> Void) {
        lock.lock()
        unexpected += 1
        lock.unlock()
        reply(ROGBridgeXPCResult(failure: .invalidControlValue,
                                 detail: "unexpected control selector").dictionary)
    }

    func queryCapability(withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func requestThermalMode(_ mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryFanSpeed(_ channel: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryFactoryFanCurve(_ channel: UInt32, mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func requestFanCurve(_ channel: UInt32, mode: UInt32, factoryRequestID: UInt64,
                         percentages: [NSNumber], withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func drainATKEvents(withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func subscribeATKEvents(endpoint: NSXPCListenerEndpoint,
                            withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
}

private final class ControlTransport: ROGACPITransport {
    var metadataResult: ROGACPIBridgeMetadata
    var queryReply: ROGACPIReply
    var writeReply: ROGACPIReply
    var batteryQueries = 0
    var batteryWrites: [UInt32] = []
    var overdriveQueries = 0
    var overdriveWrites: [Bool] = []
    var supportQueries = 0
    var brightnessWrites: [UInt32] = []
    var eventDrains = 0
    var subscriptions = 0

    init(metadata: ROGACPIBridgeMetadata, query: UInt64 = 0x00010001,
         write: UInt64 = 1) {
        self.metadataResult = metadata
        self.queryReply = Self.reply(query)
        self.writeReply = Self.reply(write)
    }

    private static func reply(_ value: UInt64) -> ROGACPIReply {
        var reply = ROGACPIReply()
        reply.magic = ROG_ACPI_BRIDGE_MAGIC
        reply.abi = ROG_ACPI_BRIDGE_ABI
        reply.requestID = 91
        reply.objectType = ROG_ACPI_OBJECT_INTEGER.rawValue
        reply.rawValue = value
        return reply
    }

    func metadata() throws -> ROGACPIBridgeMetadata { metadataResult }
    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.bridgeUnavailable
    }
    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }
    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanReadUnavailable
    }
    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanCurveReadUnavailable
    }
    func queryBatteryLimit() throws -> (reply: ROGACPIReply, byteCount: Int) {
        batteryQueries += 1
        return (queryReply, 32)
    }
    func requestBatteryLimit(_ limit: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        batteryWrites.append(limit)
        return (writeReply, 32)
    }
    func queryScreenOverdrive() throws -> (reply: ROGACPIReply, byteCount: Int) {
        overdriveQueries += 1
        return (queryReply, 32)
    }
    func requestScreenOverdrive(_ enabled: Bool) throws -> (reply: ROGACPIReply, byteCount: Int) {
        overdriveWrites.append(enabled)
        return (writeReply, 32)
    }
    func queryOverdriveSupport() throws -> (reply: ROGACPIReply, byteCount: Int) {
        supportQueries += 1
        return (queryReply, 32)
    }
    func requestKeyboardBrightness(_ level: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        brightnessWrites.append(level)
        return (writeReply, 32)
    }
    func drainATKEvents() throws -> [UInt32] {
        eventDrains += 1
        return []
    }
    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws {
        subscriptions += 1
    }
}

final class DeviceControlTransportTests: XCTestCase {
    private func metadata(flags: Bool = true) -> ROGACPIBridgeMetadata {
        .init(abi: UInt64(ROG_ACPI_BRIDGE_ABI), supportsThermalModeWrite: false,
              firmwareProfile: rogReviewedFirmwareProfile,
              supportsBatteryLimit: flags, supportsScreenOverdrive: flags,
              supportsOverdriveSupport: flags, supportsKeyboardBrightnessWrite: flags,
              supportsATKEvents: flags, supportsATKEventPolling: flags)
    }

    func testLegacyBridgeReceivesNoNewControlSelectors() throws {
        let transport = ControlTransport(metadata: metadata(flags: false))
        let client = try ROGACPIBridgeClient(transport: transport)
        for operation: () throws -> Void in [
            { _ = try client.queryBatteryLimitStatus() },
            { try client.requestBatteryLimit(80) },
            { _ = try client.queryScreenOverdrive() },
            { try client.requestScreenOverdrive(true) },
            { _ = try client.queryOverdriveSupport() },
            { try client.requestKeyboardBrightness(2) },
            { _ = try client.drainATKEvents() },
            { try client.subscribeATKEvents { _ in } }
        ] {
            XCTAssertThrowsError(try operation())
        }
        XCTAssertEqual(transport.batteryQueries, 0)
        XCTAssertTrue(transport.batteryWrites.isEmpty)
        XCTAssertEqual(transport.overdriveQueries, 0)
        XCTAssertTrue(transport.overdriveWrites.isEmpty)
        XCTAssertEqual(transport.supportQueries, 0)
        XCTAssertTrue(transport.brightnessWrites.isEmpty)
        XCTAssertEqual(transport.eventDrains, 0)
        XCTAssertEqual(transport.subscriptions, 0)
    }

    func testBatteryStatusAcceptsReviewedDiagnosticBitsButNeverReportsConfiguredLimit() throws {
        let transport = ControlTransport(metadata: metadata(), query: 0x00190200)
        let client = try ROGACPIBridgeClient(transport: transport)
        XCTAssertEqual(try client.queryBatteryLimitStatus(), 0x00190200)
        XCTAssertEqual(transport.batteryQueries, 1)
        XCTAssertTrue(transport.batteryWrites.isEmpty)
        transport.queryReply.rawValue = 0x00090400
        XCTAssertThrowsError(try client.queryBatteryLimitStatus())
    }

    func testOverdriveRequiresReviewedSuccessEnvelope() throws {
        let transport = ControlTransport(metadata: metadata())
        let client = try ROGACPIBridgeClient(transport: transport)
        XCTAssertTrue(try client.queryScreenOverdrive())
        transport.queryReply.rawValue = 1
        XCTAssertThrowsError(try client.queryScreenOverdrive())
    }

    func testExplicitControlWritesAreRangeCheckedAndRequireFirmwareOne() throws {
        let transport = ControlTransport(metadata: metadata())
        let client = try ROGACPIBridgeClient(transport: transport)
        XCTAssertThrowsError(try client.requestBatteryLimit(39))
        XCTAssertThrowsError(try client.requestBatteryLimit(101))
        XCTAssertThrowsError(try client.requestKeyboardBrightness(4))
        try client.requestBatteryLimit(60)
        try client.requestScreenOverdrive(false)
        try client.requestKeyboardBrightness(3)
        XCTAssertEqual(transport.batteryWrites, [60])
        XCTAssertEqual(transport.overdriveWrites, [false])
        XCTAssertEqual(transport.brightnessWrites, [3])
        transport.writeReply.rawValue = 0
        XCTAssertThrowsError(try client.requestBatteryLimit(80))
    }

    func testLegacyStatusFlagsKeepControlXPCMessagesOffTheWire() throws {
        let service = LegacyWireService()
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        let transport = ROGXPCTransport(connection: connection, firmwareReplyTimeout: 2)
        defer { transport.invalidate(); service.stop(); listener.invalidate() }

        let status = try transport.handshake(timeout: 2)
        let metadata = try transport.metadata()
        XCTAssertEqual(status.abi, UInt64(ROG_ACPI_BRIDGE_ABI))
        XCTAssertEqual(metadata.firmwareProfile, rogReviewedFirmwareProfile)
        XCTAssertFalse(metadata.supportsBatteryLimit)
        XCTAssertFalse(metadata.supportsScreenOverdrive)
        XCTAssertFalse(metadata.supportsOverdriveSupport)
        XCTAssertFalse(metadata.supportsKeyboardBrightnessWrite)
        XCTAssertFalse(metadata.supportsATKEvents)
        XCTAssertFalse(metadata.supportsATKEventPolling)

        let client = try ROGACPIBridgeClient(transport: transport)
        for operation: () throws -> Void in [
            { _ = try client.queryBatteryLimitStatus() },
            { try client.requestBatteryLimit(80) },
            { try client.requestScreenOverdrive(true) },
            { _ = try client.queryOverdriveSupport() },
            { try client.requestKeyboardBrightness(2) },
            { _ = try client.drainATKEvents() },
            { try client.subscribeATKEvents { _ in } }
        ] {
            XCTAssertThrowsError(try operation())
        }
        XCTAssertEqual(service.selectorCount, 0)
    }

    func testBridgeThatOnlyAdvertisesATKEventsDoesNotEnablePolling() throws {
        let transport = ControlTransport(metadata: .init(
            abi: UInt64(ROG_ACPI_BRIDGE_ABI),
            supportsThermalModeWrite: false,
            firmwareProfile: rogReviewedFirmwareProfile,
            supportsATKEvents: true,
            supportsATKEventPolling: false))
        let client = try ROGACPIBridgeClient(transport: transport)

        XCTAssertTrue(client.metadata.supportsATKEvents)
        XCTAssertFalse(client.metadata.supportsATKEventPolling)
        XCTAssertThrowsError(try client.drainATKEvents())
        XCTAssertThrowsError(try client.subscribeATKEvents { _ in })
        XCTAssertEqual(transport.eventDrains, 0)
        XCTAssertEqual(transport.subscriptions, 0)
    }

    func testStableControlIDsCrossAnonymousXPCAndAreNotConfusedWithWriteIDs() throws {
        let service = ControlWireService()
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        let transport = ROGXPCTransport(connection: connection, firmwareReplyTimeout: 2)
        defer { transport.invalidate(); service.stop(); listener.invalidate() }
        XCTAssertNoThrow(try transport.handshake(timeout: 2))

        XCTAssertEqual(try transport.queryBatteryLimit().reply.rawValue, 0x00090000)
        XCTAssertEqual(try transport.queryScreenOverdrive().reply.rawValue, 0x00010001)
        XCTAssertEqual(try transport.queryOverdriveSupport().reply.rawValue, 0x00010001)
        _ = try transport.requestBatteryLimit(80)
        _ = try transport.requestScreenOverdrive(true)
        _ = try transport.requestKeyboardBrightness(2)

        let observed = service.snapshot()
        XCTAssertEqual(observed.reads, [
            UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT),
            UInt32(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE),
            UInt32(ROG_ACPI_CONTROL_OVERDRIVE_SUPPORT)
        ])
        XCTAssertEqual(observed.writes.map(\.control), [
            UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT_WRITE),
            UInt32(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE),
            UInt32(ROG_ACPI_CONTROL_KEYBOARD_BRIGHTNESS)
        ])
        XCTAssertEqual(observed.writes.map(\.value), [80, 1, 2])
        XCTAssertEqual(observed.unexpected, 0)
    }
}
