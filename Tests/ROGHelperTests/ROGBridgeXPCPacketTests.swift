import Foundation
import XCTest
import ROGXPCProtocol

final class ROGBridgeXPCPacketTests: XCTestCase {
    func testUnsignedNumbersRejectNegativeAndFractionalButPreserveLargeValues() {
        XCTAssertEqual(rogXPCUnsigned(NSNumber(value: UInt64.max)), UInt64.max)
        XCTAssertEqual(rogXPCUnsigned(NSNumber(value: Int64(42))), 42)
        XCTAssertNil(rogXPCUnsigned(NSNumber(value: Int64(-1))))
        XCTAssertNil(rogXPCUnsigned(NSNumber(value: 1.5)))
        XCTAssertNil(rogXPCUnsigned(NSNumber(value: true)))
        XCTAssertNil(rogXPCUnsigned("1"))
    }

    func testSuccessfulResultPacketRequiresAllNumericFieldsAndUInt32Bounds() {
        XCTAssertNil(ROGBridgeXPCResult(dictionary: [
            ROGBridgeXPCKey.rawValue: NSNumber(value: 1)
        ]))
        XCTAssertNil(ROGBridgeXPCResult(dictionary: [
            ROGBridgeXPCKey.rawValue: NSNumber(value: 1),
            ROGBridgeXPCKey.requestID: NSNumber(value: 1),
            ROGBridgeXPCKey.evaluationStatus: NSNumber(value: UInt64(UInt32.max) + 1),
            ROGBridgeXPCKey.objectType: NSNumber(value: 1)
        ]))
        XCTAssertNotNil(ROGBridgeXPCResult(dictionary: [
            ROGBridgeXPCKey.rawValue: NSNumber(value: UInt64.max),
            ROGBridgeXPCKey.requestID: NSNumber(value: 1),
            ROGBridgeXPCKey.evaluationStatus: NSNumber(value: UInt32.max),
            ROGBridgeXPCKey.objectType: NSNumber(value: 2)
        ]))
    }
}
