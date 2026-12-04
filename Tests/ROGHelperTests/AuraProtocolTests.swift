import XCTest
@testable import ROGHelper

final class AuraProtocolTests: XCTestCase {
    func testKeyboardBrightnessMatchesGHelperCommand() {
        let report = AuraProtocol.brightness(level: 2)
        XCTAssertEqual(report.count, 17)
        XCTAssertEqual(Array(report.prefix(5)), [0x5a, 0xba, 0xc5, 0xc4, 0x02])
        XCTAssertTrue(report.dropFirst(5).allSatisfy { $0 == 0 })
    }

    func testKeyboardInitializationMatchesGHelperPayload() {
        XCTAssertEqual(AuraProtocol.initializeKeyboard(),
                       [0x5a] + Array("ASUS Tech.Inc.".utf8))
    }

    func testFeatureReportIsZeroPaddedToDeviceCapacity() throws {
        let report = AuraProtocol.brightness(level: 1)
        let payload = try AuraProtocol.paddedFeatureReport(report, deviceCapacity: 64)
        XCTAssertEqual(payload.count, 64)
        XCTAssertEqual(Array(payload.prefix(report.count)), report)
        XCTAssertTrue(payload.dropFirst(report.count).allSatisfy { $0 == 0 })
    }

    func testFeatureReportLargerThanDeviceCapacityIsRejected() {
        XCTAssertThrowsError(
            try AuraProtocol.paddedFeatureReport(
                AuraProtocol.brightness(level: 1), deviceCapacity: 16)
        ) { error in
            XCTAssertEqual(
                error as? AuraProtocolError,
                .reportExceedsDeviceCapacity(report: 17, capacity: 16))
        }
    }

    func testBrightnessStateUsesFirmwareReport() {
        let report = [UInt8](arrayLiteral:
            0x5a, 0xba, 0xc5, 0xc4, 0x03, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)
        XCTAssertEqual(AuraProtocol.brightness(from: report), 3)
    }

    func testAuraProbeResponseIdentifiesSingleZoneFirmware() throws {
        let report = [UInt8](arrayLiteral:
            0x5d, 0x05, 0x20, 0x31, 0x00, 0x1a, 0x01, 0x03,
            0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x16, 0x15,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xff, 0x00, 0x00, 0xeb, 0x00, 0x00, 0x00, 0x00)
        let capability = try XCTUnwrap(AuraProtocol.capability(from: report))
        XCTAssertEqual(capability.backlightType, .singleZone)
        XCTAssertEqual(capability.rawBacklightType, 0x00)
        XCTAssertTrue(capability.hasOneZoneRedEffect)
        XCTAssertEqual(capability.supportedEffects,
                       [.singleStatic, .singleBreathing])
    }

    func testAuraStateReadsStaticAndBreathingModes() {
        var staticReport = [UInt8](repeating: 0, count: 32)
        staticReport[0] = 0x5d
        staticReport[1] = 0xb4
        staticReport[7] = 0xeb
        XCTAssertEqual(AuraProtocol.state(from: staticReport),
                       AuraState(effect: .singleStatic, speed: 2))

        var breathingReport = staticReport
        breathingReport[9] = 0x01
        XCTAssertEqual(AuraProtocol.state(from: breathingReport),
                       AuraState(effect: .singleBreathing, speed: 2))
    }

    func testSingleZoneEffectMessagesMatchGHelperShape() throws {
        let staticReport = try XCTUnwrap(AuraProtocol.effect(.singleStatic).first)
        XCTAssertEqual(staticReport[0], 0x5d)
        XCTAssertEqual(staticReport[1], 0xb3)
        XCTAssertEqual(staticReport[3], 0x00)
        XCTAssertEqual(Array(staticReport[4...7]), [0xff, 0x00, 0x00, 0xeb])

        let breathing = try XCTUnwrap(AuraProtocol.effect(.singleBreathing, speed: 3).first)
        XCTAssertEqual(breathing[3], 0x01)
        XCTAssertEqual(breathing[7], 0xf5)
        XCTAssertEqual(breathing[9], 0x01)
        XCTAssertEqual(breathing[10], 0xff)
        XCTAssertEqual(AuraProtocol.set, [0x5d, 0xb5, 0x00, 0x00, 0x00])
        XCTAssertEqual(AuraProtocol.apply, [0x5d, 0xb4])
    }
}
