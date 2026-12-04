import XCTest
import ROGACPIBridgeKit
import ROGBridgeProtocol
@testable import ROGHelper

private final class FakeACPITransport: ROGACPITransport {
    let bridgeMetadata: ROGACPIBridgeMetadata
    let bridgeReply: ROGACPIReply
    let bridgeByteCount: Int
    private(set) var metadataCalls = 0
    private(set) var queryCalls = 0
    private(set) var modeRequests: [UInt32] = []
    var modeError: Error?

    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanCurveReadUnavailable
    }

    init(metadata: ROGACPIBridgeMetadata,
         reply: ROGACPIReply,
         byteCount: Int = MemoryLayout<ROGACPIReply>.size) {
        bridgeMetadata = metadata
        bridgeReply = reply
        bridgeByteCount = byteCount
    }

    func metadata() throws -> ROGACPIBridgeMetadata {
        metadataCalls += 1
        return bridgeMetadata
    }

    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        queryCalls += 1
        return (bridgeReply, bridgeByteCount)
    }

    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        modeRequests.append(mode)
        if let modeError { throw modeError }
        return (bridgeReply, bridgeByteCount)
    }

    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanReadUnavailable
    }
}

final class ROGACPIBridgeTests: XCTestCase {
    private func metadata(canWrite: Bool = true) -> ROGACPIBridgeMetadata {
        ROGACPIBridgeMetadata(abi: UInt64(ROG_ACPI_BRIDGE_ABI),
                              supportsThermalModeWrite: canWrite,
                              firmwareProfile: rogReviewedFirmwareProfile)
    }

    private func reply(value: UInt64 = UInt64(ROG_ACPI_EXPECTED_CAPABILITY),
                       status: UInt32 = 0,
                       objectType: UInt32 = UInt32(ROG_ACPI_OBJECT_INTEGER.rawValue)) -> ROGACPIReply {
        var reply = ROGACPIReply()
        reply.magic = ROG_ACPI_BRIDGE_MAGIC
        reply.abi = ROG_ACPI_BRIDGE_ABI
        reply.evaluationStatus = status
        reply.objectType = objectType
        reply.requestID = 7
        reply.rawValue = value
        return reply
    }

    func testKnownCapabilityResponseIsAccepted() throws {
        let transport = FakeACPITransport(metadata: metadata(), reply: reply())
        let client = try ROGACPIBridgeClient(transport: transport)
        let capability = try client.queryPerformanceCapability()
        XCTAssertEqual(capability.rawValue, UInt32(ROG_ACPI_EXPECTED_CAPABILITY))
        XCTAssertEqual(capability.modeCount, 3)
        XCTAssertEqual(transport.metadataCalls, 1)
        XCTAssertEqual(transport.queryCalls, 1)
    }

    func testMismatchedFirmwareProfileIsRefusedBeforeAnyQuery() {
        let bad = ROGACPIBridgeMetadata(abi: UInt64(ROG_ACPI_BRIDGE_ABI), supportsThermalModeWrite: true,
                                        firmwareProfile: "ga503qr-dsdt-bc8afda218509ec5")
        let transport = FakeACPITransport(metadata: bad, reply: reply())
        XCTAssertThrowsError(try ROGACPIBridgeClient(transport: transport)) { error in
            XCTAssertEqual(error as? ROGACPIBridgeError, .incompatibleBridge)
        }
        XCTAssertEqual(transport.queryCalls, 0)
    }

    func testMalformedAndUnknownFirmwareRepliesStayDisabled() throws {
        for (value, type) in [
            (UInt64(ROG_ACPI_EXPECTED_CAPABILITY), UInt32(ROG_ACPI_OBJECT_OTHER.rawValue)),
            (UInt64(ROG_ACPI_EXPECTED_CAPABILITY), UInt32(ROG_ACPI_OBJECT_BUFFER.rawValue)),
            (UInt64(0x00010001), UInt32(ROG_ACPI_OBJECT_INTEGER.rawValue))
        ] {
            let transport = FakeACPITransport(metadata: metadata(), reply: reply(value: value, objectType: type))
            let client = try ROGACPIBridgeClient(transport: transport)
            XCTAssertThrowsError(try client.queryPerformanceCapability())
        }
        let failed = FakeACPITransport(metadata: metadata(), reply: reply(status: 0xdeadbeef))
        let failedClient = try ROGACPIBridgeClient(transport: failed)
        XCTAssertThrowsError(try failedClient.queryPerformanceCapability()) { error in
            guard case .evaluationFailed(let status, requestID: 7) = error as? ROGACPIBridgeError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(status, 0xdeadbeef)
        }
    }

    func testDryRunOnlyBuildsFixedTwentyByteQuery() throws {
        let output = try PerformanceCapabilityCommand.run(arguments: ["--dry-run"])
        XCTAssertTrue(output.contains("20 字节参数"))
        XCTAssertTrue(output.contains("75 00 12 00"))
        XCTAssertTrue(output.contains("未打开 bridge"))
    }

    func testOpenFailurePointsAtAuthorizationRatherThanProtocol() {
        let message = ROGACPIBridgeError.openFailed(Int32(bitPattern: 0xe00002c7)).errorDescription ?? ""
        XCTAssertTrue(message.contains("0xe00002c7"))
        XCTAssertTrue(message.contains("sudo"))
        XCTAssertTrue(message.contains("权限"))
    }

    func testProtocolEncoderNeverIncludesAWriteMode() {
        var payload = [UInt8](repeating: 0xff, count: Int(ROG_ACPI_PAYLOAD_SIZE))
        ROGEncodeThermalQuery(&payload)
        XCTAssertEqual(payload.count, 20)
        XCTAssertEqual(Array(payload[0..<4]), [0x75, 0x00, 0x12, 0x00])
        XCTAssertEqual(Array(payload[4..<20]), Array(repeating: 0, count: 16))
    }
}
