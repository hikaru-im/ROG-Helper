import Foundation
import XCTest
import ROGBridgeProtocol
import ROGXPCProtocol
@testable import ROGACPIBridgeKit

private let writeFactoryBytes: [UInt8] = [55,62,66,70,74,78,78,78,1,9,18,27,36,60,60,60]

private func writeFactory(_ channel: ROGFanChannel = .cpu, mode: ROGFanCurveMode = .balanced,
                          id: UInt64 = 41) throws -> ROGFactoryFanCurve {
    try ROGFactoryFanCurve(channel: channel, mode: mode, bytes: writeFactoryBytes,
                           requestID: id, sampledAt: Date(timeIntervalSince1970: 123))
}

private func writeRequest(_ channel: ROGFanChannel = .cpu) throws -> ROGFanCurveWriteRequest {
    try ROGFanCurveWriteRequest(draft: ROGFanCurveDraft(factory: writeFactory(channel)))
}

private func writeReply(value: UInt64 = 1) -> ROGACPIReply {
    var reply = ROGACPIReply()
    reply.magic = ROG_ACPI_BRIDGE_MAGIC
    reply.abi = ROG_ACPI_BRIDGE_ABI
    reply.requestID = 42
    reply.objectType = ROG_ACPI_OBJECT_INTEGER.rawValue
    reply.rawValue = value
    return reply
}

private final class WriteTransport: ROGACPITransport {
    var writable = false
    var thermalWritable = true
    var requests: [ROGFanCurveWriteRequest] = []
    func metadata() throws -> ROGACPIBridgeMetadata {
        .init(abi: 2, supportsThermalModeWrite: thermalWritable, firmwareProfile: rogReviewedFirmwareProfile,
              supportsFanCurveWrite: writable)
    }
    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int) { throw ROGACPIBridgeError.bridgeUnavailable }
    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) { throw ROGACPIBridgeError.bridgeUnavailable }
    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) { throw ROGACPIBridgeError.fanReadUnavailable }
    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanCurveReadUnavailable
    }
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> (reply: ROGACPIReply, byteCount: Int) {
        requests.append(request)
        return (writeReply(), 32)
    }
}

final class FanCurveWriteTests: XCTestCase {
    func testWriteClientRequiresNewCapabilityAndRetainsAcceptedRequestIdentity() throws {
        let transport = WriteTransport()
        let request = try writeRequest(.gpu)
        let legacy = try ROGACPIBridgeClient(transport: transport)
        XCTAssertFalse(legacy.canRequestFanCurve)
        XCTAssertThrowsError(try legacy.requestFanCurve(request))
        XCTAssertTrue(transport.requests.isEmpty)
        transport.writable = true
        let client = try ROGACPIBridgeClient(transport: transport)
        let submitted = try client.requestFanCurve(request)
        XCTAssertEqual(submitted.request, request)
        XCTAssertEqual(submitted.requestID, 42)
        XCTAssertEqual(transport.requests, [request])
        transport.thermalWritable = false
        let noRestore = try ROGACPIBridgeClient(transport: transport)
        XCTAssertFalse(noRestore.canRequestFanCurve)
        XCTAssertThrowsError(try noRestore.requestFanCurve(request))
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testWriteReplyMustBeExactIntegerOneAndValidEnvelope() throws {
        let request = try writeRequest()
        for value: UInt64 in [0, 2, UInt64.max] {
            XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFanCurveSubmission(writeReply(value: value), byteCount: 32,
                                                                                 request: request, at: Date()))
        }
        for field in ["size", "magic", "abi", "id", "status", "type"] {
            var raw = writeReply()
            switch field {
            case "magic": raw.magic = 0
            case "abi": raw.abi = 1
            case "id": raw.requestID = 0
            case "status": raw.evaluationStatus = 1
            case "type": raw.objectType = ROG_ACPI_OBJECT_BUFFER.rawValue
            default: break
            }
            XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFanCurveSubmission(raw, byteCount: field == "size" ? 56 : 32,
                                                                                 request: request, at: Date()), field)
        }
    }

    func testCacheBindsChannelModeIDExpiryAndConsumesOnlyAcceptedIntent() throws {
        let factory = try writeFactory()
        let duties = factory.percentages
        var cache = ROGFanCurveBaselineCache()
        cache.store(factory, at: 10)
        for (channel, mode, id, time): (ROGFanChannel, ROGFanCurveMode, UInt64, Double) in [
            (.gpu, .balanced, 41, 11), (.cpu, .silent, 41, 11), (.cpu, .balanced, 42, 11),
            (.cpu, .balanced, 41, 130), (.cpu, .balanced, 41, 9), (.cpu, .balanced, 41, .nan)
        ] {
            XCTAssertThrowsError(try cache.consume(channel: channel, mode: mode, requestID: id, percentages: duties, at: time))
        }
        XCTAssertThrowsError(try cache.consume(channel: .cpu, mode: .balanced, requestID: 41,
                                               percentages: [UInt8](repeating: 0, count: 8), at: 11))
        let request = try cache.consume(channel: .cpu, mode: .balanced, requestID: 41, percentages: duties, at: 11)
        XCTAssertEqual(request.bytes, [55,62,66,70,74,76,77,78] + duties)
        XCTAssertThrowsError(try cache.consume(channel: .cpu, mode: .balanced, requestID: 41, percentages: duties, at: 12))
    }

    func testCacheReplacementAndGlobalInvalidationRefuseOldSnapshot() throws {
        var cache = ROGFanCurveBaselineCache()
        cache.store(try writeFactory(), at: 10)
        cache.store(try writeFactory(id: 50), at: 11)
        XCTAssertThrowsError(try cache.consume(channel: .cpu, mode: .balanced, requestID: 41,
                                               percentages: Array(writeFactoryBytes.suffix(8)), at: 12))
        cache.invalidateAll()
        XCTAssertThrowsError(try cache.consume(channel: .cpu, mode: .balanced, requestID: 50,
                                               percentages: Array(writeFactoryBytes.suffix(8)), at: 12))
    }

    func testXPCInputRejectsBooleanFloatOverflowAndNonEightPointValues() {
        let valid = [NSNumber](repeating: 60, count: 8)
        XCTAssertEqual(rogXPCFanPercentages(valid), [UInt8](repeating: 60, count: 8))
        for invalid: NSNumber in [NSNumber(value: true), NSNumber(value: 1.5), NSNumber(value: -1),
                                 NSNumber(value: 101), NSNumber(value: UInt64.max)] {
            var values = valid
            values[3] = invalid
            XCTAssertNil(rogXPCFanPercentages(values))
        }
        XCTAssertNil(rogXPCFanPercentages(Array(valid.dropLast())))
        XCTAssertNil(rogXPCFanPercentages(valid + [60]))
    }

    func testXPCWriteAckRequiresActualHeaderAndExactEchoNotReadback() throws {
        let request = try writeRequest()
        let packet = ROGBridgeXPCCurveResult(
            evaluation: .init(requestID: 42, evaluationStatus: 0, objectType: 1, rawValue: 1, mode: 0),
            magic: ROG_ACPI_BRIDGE_MAGIC, abi: 2, channel: 0, curveLength: 16, bytes: request.bytes,
            factoryRequestID: 41).dictionary
        let raw = try ROGXPCTransport.decodeFanCurveWrite(packet, request: request)
        XCTAssertEqual(try ROGACPIBridgeClient.decodeFanCurveSubmission(raw.reply, byteCount: raw.byteCount,
                                                                       request: request, at: Date()).request, request)
        for key in ["magic", "abi", "channel", "mode", "factoryRequestID", "curveLength", "curveBytes"] {
            var missing = packet
            missing.removeValue(forKey: key)
            XCTAssertThrowsError(try ROGXPCTransport.decodeFanCurveWrite(missing, request: request), key)
        }
        for (key, value): (String, Any) in [("channel", 1), ("mode", 1), ("factoryRequestID", 42),
                                           ("magic", 0), ("curveBytes", [NSNumber](repeating: 60, count: 16))] {
            var wrong = packet
            wrong[key] = value
            XCTAssertThrowsError(try ROGXPCTransport.decodeFanCurveWrite(wrong, request: request), key)
        }
    }

    func testLegacyStatusDefaultsWriteOffAndNewFlagMustBeBoolean() throws {
        var legacy = ROGBridgeXPCStatus(abi: 2, firmwareProfile: rogReviewedFirmwareProfile, supportsThermalModeWrite: true).dictionary
        legacy.removeValue(forKey: ROGBridgeXPCKey.supportsFanCurveWrite)
        XCTAssertFalse(try XCTUnwrap(ROGBridgeXPCStatus(dictionary: legacy)).supportsFanCurveWrite)
        for invalid: Any in [NSNumber(value: 1), "true", NSNumber(value: 1.5)] {
            legacy[ROGBridgeXPCKey.supportsFanCurveWrite] = invalid
            XCTAssertNil(ROGBridgeXPCStatus(dictionary: legacy))
        }
    }

    func testRestoreTransportRequiresMatchingExplicitModeEcho() throws {
        var payload = ROGBridgeXPCResult(requestID: 42, evaluationStatus: 0, objectType: 1,
                                          rawValue: 1, mode: 2).dictionary
        XCTAssertEqual(try ROGXPCTransport.decodeThermalWrite(payload, mode: 2).reply.requestID, 42)
        XCTAssertThrowsError(try ROGXPCTransport.decodeThermalWrite(payload, mode: 0))
        payload.removeValue(forKey: ROGBridgeXPCKey.mode)
        XCTAssertThrowsError(try ROGXPCTransport.decodeThermalWrite(payload, mode: 2))
    }
}
