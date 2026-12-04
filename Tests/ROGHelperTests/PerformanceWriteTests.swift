import XCTest
import ROGACPIBridgeKit
import ROGBridgeProtocol
@testable import ROGHelper

/// Channel-level behaviour of the reviewed thermal setter. The transport is a
/// fake, so nothing here touches a kernel channel or the firmware.
private final class StubTransport: ROGACPITransport {
    private let metadataValue: ROGACPIBridgeMetadata
    private let replyValue: ROGACPIReply
    private let capabilityReplyValue: ROGACPIReply
    private(set) var modes: [UInt32] = []

    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanCurveReadUnavailable
    }

    init(canWrite: Bool = true, rawValue: UInt64 = 1, status: UInt32 = 0,
         objectType: UInt32 = 0) {
        metadataValue = ROGACPIBridgeMetadata(abi: UInt64(ROG_ACPI_BRIDGE_ABI),
                                              supportsThermalModeWrite: canWrite,
                                              firmwareProfile: rogReviewedFirmwareProfile)
        var reply = ROGACPIReply()
        reply.magic = ROG_ACPI_BRIDGE_MAGIC
        reply.abi = ROG_ACPI_BRIDGE_ABI
        reply.evaluationStatus = status
        reply.objectType = objectType == 0 ? ROG_ACPI_OBJECT_INTEGER.rawValue : objectType
        reply.requestID = 42
        reply.rawValue = rawValue
        replyValue = reply
        // The capability query answers with the reviewed three-mode value, while
        // the write path answers with the firmware result under test.
        var capability = reply
        capability.rawValue = UInt64(ROG_ACPI_EXPECTED_CAPABILITY)
        capabilityReplyValue = capability
    }

    func metadata() throws -> ROGACPIBridgeMetadata { metadataValue }
    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanReadUnavailable
    }
    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        (capabilityReplyValue, MemoryLayout<ROGACPIReply>.size)
    }
    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        modes.append(mode)
        return (replyValue, MemoryLayout<ROGACPIReply>.size)
    }
}

final class PerformanceWriteTests: XCTestCase {
    func testReviewedRangeAndProfileComeFromTheSharedHeader() {
        XCTAssertEqual(ROGThermalModeLimits.minimum, UInt32(ROG_ACPI_THERMAL_MODE_MIN))
        XCTAssertEqual(ROGThermalModeLimits.maximum, UInt32(ROG_ACPI_THERMAL_MODE_MAX))
        XCTAssertEqual(ROGThermalModeLimits.maximum, 2)
        XCTAssertEqual(rogReviewedFirmwareProfile, ROG_ACPI_FIRMWARE_PROFILE)
    }

    func testDryRunUsesTheReviewedDEVSPayload() throws {
        XCTAssertEqual(try PerformanceModeCommand.payloadHex(0),
                       "75 00 12 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00")
        XCTAssertEqual(try PerformanceModeCommand.payloadHex(2),
                       "75 00 12 00 02 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00")
        XCTAssertThrowsError(try PerformanceModeCommand.payloadHex(3)) { error in
            XCTAssertEqual(error as? ROGACPIBridgeError, .invalidMode(3))
        }
    }

    func testOutOfRangeModesNeverReachTheChannel() throws {
        let transport = StubTransport()
        let client = try ROGACPIBridgeClient(transport: transport)
        for mode in [UInt32(3), UInt32(9), UInt32.max] {
            XCTAssertThrowsError(try client.requestThermalMode(mode)) { error in
                XCTAssertEqual(error as? ROGACPIBridgeError, .invalidMode(mode))
            }
        }
        XCTAssertTrue(transport.modes.isEmpty)
    }

    func testWriteIsRefusedWhenTheChannelReportsNoWriteSupport() throws {
        let transport = StubTransport(canWrite: false)
        let client = try ROGACPIBridgeClient(transport: transport)
        XCTAssertFalse(client.canRequestThermalMode)
        // Reading stays available: a read-only channel is a supported state.
        XCTAssertEqual(try client.queryPerformanceCapability().modeCount, 3)
        XCTAssertThrowsError(try client.requestThermalMode(1)) { error in
            XCTAssertEqual(error as? ROGACPIBridgeError, .incompatibleBridge)
        }
        XCTAssertTrue(transport.modes.isEmpty)
    }

    func testAcceptedModeRequestReportsOnlyTheFirmwareValue() throws {
        let transport = StubTransport(rawValue: 1)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let client = try ROGACPIBridgeClient(transport: transport, now: { stamp })
        let request = try client.requestThermalMode(2)
        XCTAssertEqual(transport.modes, [2])
        XCTAssertEqual(request.mode, 2)
        XCTAssertEqual(request.firmwareValue, 1)
        XCTAssertEqual(request.submittedAt, stamp)
    }

    func testFailedEvaluationIsRejectedForWrites() throws {
        let transport = StubTransport(status: 0xdeadbeef)
        let client = try ROGACPIBridgeClient(transport: transport)
        XCTAssertThrowsError(try client.requestThermalMode(1)) { error in
            guard case .evaluationFailed(let status, _) = error as? ROGACPIBridgeError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(status, 0xdeadbeef)
        }
    }
}
