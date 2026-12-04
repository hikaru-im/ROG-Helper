import AppKit
import XCTest
import ROGBridgeProtocol
import ROGXPCProtocol
@testable import ROGACPIBridgeKit
@testable import ROGHelper

private let curveFixture: [UInt8] = [30, 40, 50, 60, 70, 80, 90, 100, 0, 10, 20, 30, 40, 60, 80, 100]

private func curveReply(_ bytes: [UInt8] = curveFixture) -> ROGACPIFanCurveReply {
    var reply = ROGACPIFanCurveReply()
    reply.evaluation.magic = ROG_ACPI_BRIDGE_MAGIC
    reply.evaluation.abi = ROG_ACPI_BRIDGE_ABI
    reply.evaluation.requestID = 91
    reply.evaluation.objectType = ROG_ACPI_OBJECT_BUFFER.rawValue
    reply.curveLength = UInt32(bytes.count)
    if bytes.count == 16 { withUnsafeMutableBytes(of: &reply.curve) { $0.copyBytes(from: bytes) } }
    return reply
}

private func curveFixtureValue(_ channel: ROGFanChannel = .cpu, mode: ROGFanCurveMode = .balanced,
                               bytes: [UInt8] = curveFixture) throws -> ROGFactoryFanCurve {
    try ROGFactoryFanCurve(channel: channel, mode: mode, bytes: bytes,
                           requestID: 91, sampledAt: Date(timeIntervalSince1970: 123))
}

private func curveWirePayload(channel: ROGFanChannel = .cpu, mode: ROGFanCurveMode = .balanced) -> [String: Any] {
    ROGBridgeXPCCurveResult(
        evaluation: ROGBridgeXPCResult(requestID: 91, evaluationStatus: 0,
                                       objectType: ROG_ACPI_OBJECT_BUFFER.rawValue, rawValue: 0, mode: mode.rawValue),
        magic: ROG_ACPI_BRIDGE_MAGIC, abi: ROG_ACPI_BRIDGE_ABI,
        channel: channel.rawValue, curveLength: 16, bytes: curveFixture).dictionary
}

private final class CurveTransport: ROGACPITransport {
    var supportsCurve = true
    var queries: [(ROGFanChannel, ROGFanCurveMode)] = []
    var writes = 0
    func metadata() throws -> ROGACPIBridgeMetadata {
        ROGACPIBridgeMetadata(abi: UInt64(ROG_ACPI_BRIDGE_ABI), supportsThermalModeWrite: false,
                              firmwareProfile: rogReviewedFirmwareProfile, supportsFactoryFanCurveRead: supportsCurve)
    }
    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.bridgeUnavailable
    }
    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        writes += 1
        throw ROGACPIBridgeError.permissionDenied
    }
    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanReadUnavailable
    }
    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        queries.append((channel, mode))
        return (curveReply(), MemoryLayout<ROGACPIFanCurveReply>.size)
    }
}

final class FanCurveTests: XCTestCase {
    func testAllSixQueriesUseExplicitFactoryModeRemapping() {
        for channel in ROGFanChannel.allCases {
            for mode in ROGFanCurveMode.allCases {
                var payload = [UInt8](repeating: 255, count: 20)
                XCTAssertEqual(ROGEncodeFactoryFanCurveQuery(UInt64(channel.rawValue), UInt64(mode.rawValue), &payload), 1)
                let selector: UInt8 = mode == .silent ? 1 : (mode == .turbo ? 2 : 0)
                XCTAssertEqual(payload, [channel == .cpu ? 0x24 : 0x25, 0, 0x11, 0, selector] + [UInt8](repeating: 0, count: 15))
            }
        }
    }

    func testValidBufferRetainsExactFactoryValuesAndIdentity() throws {
        let curve = try ROGACPIBridgeClient.decodeFactoryFanCurve(curveReply(), byteCount: 56,
                                                                  channel: .gpu, mode: .silent,
                                                                  at: Date(timeIntervalSince1970: 123))
        XCTAssertEqual(curve, try curveFixtureValue(.gpu, mode: .silent))
        XCTAssertTrue(curve.reviewWarnings.isEmpty)
    }

    func testCurveRepliesRejectWrongSizeLengthReservedAndIntegerFallback() {
        for length: UInt32 in [0, 15, 17, 32, UInt32.max] {
            var reply = curveReply()
            reply.curveLength = length
            XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFactoryFanCurve(reply, byteCount: 56,
                                                                               channel: .cpu, mode: .balanced, at: Date()))
        }
        for size in [0, 32, 55, 57] {
            XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFactoryFanCurve(curveReply(), byteCount: size,
                                                                               channel: .cpu, mode: .balanced, at: Date()))
        }
        for field in ["reserved", "type", "status", "magic", "abi", "raw", "requestID"] {
            var reply = curveReply()
            switch field {
            case "reserved": reply.reserved = 1
            case "type": reply.evaluation.objectType = ROG_ACPI_OBJECT_INTEGER.rawValue
            case "status": reply.evaluation.evaluationStatus = 0xe00002bc
            case "magic": reply.evaluation.magic = 0
            case "abi": reply.evaluation.abi = 99
            case "raw": reply.evaluation.rawValue = 1
            default: reply.evaluation.requestID = 0
            }
            XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFactoryFanCurve(reply, byteCount: 56,
                                                                               channel: .cpu, mode: .balanced, at: Date()), field)
        }
    }

    func testInvalidContentIsNotPresentedAsDefaultCurve() {
        for bytes in [[UInt8](repeating: 0, count: 16), [UInt8](repeating: 255, count: 16),
                      Array(curveFixture.dropLast()), Array(curveFixture.prefix(8)) + [UInt8](repeating: 101, count: 8)] {
            XCTAssertThrowsError(try curveFixtureValue(bytes: bytes))
        }
    }

    func testDuplicateTemperaturesArePreservedButNotWritableBaseline() throws {
        var bytes = curveFixture
        bytes[1] = bytes[0]
        let curve = try curveFixtureValue(bytes: bytes)
        XCTAssertEqual(curve.bytes, bytes)
        XCTAssertFalse(curve.reviewWarnings.isEmpty)
        XCTAssertFalse(ROGFanCurveDraftReview(candidate: bytes, factory: curve).passesOfflineChecks)
    }

    func testOfflineReviewNeverEnablesWritesEvenWhenReferenceFloorPasses() throws {
        let factory = try curveFixtureValue()
        let equal = ROGFanCurveDraftReview(candidate: curveFixture, factory: factory)
        XCTAssertTrue(equal.passesOfflineChecks)
        XCTAssertFalse(equal.writeEnabled)
        var raised = curveFixture
        raised[8] = 5
        XCTAssertTrue(ROGFanCurveDraftReview(candidate: raised, factory: factory).passesOfflineChecks)
        for index in [0, 12, 15] {
            var lowered = curveFixture
            lowered[index] -= 1
            XCTAssertFalse(ROGFanCurveDraftReview(candidate: lowered, factory: factory).passesOfflineChecks)
        }
        var outOfRange = curveFixture
        outOfRange[15] = 101
        XCTAssertFalse(ROGFanCurveDraftReview(candidate: outOfRange, factory: factory).passesOfflineChecks)
        XCTAssertFalse(ROGFanCurveDraftReview(candidate: [], factory: factory).passesOfflineChecks)
    }

    func testOlderChannelIsRefusedBeforeNewSelectorAndReadOnlyChannelCanRead() throws {
        let old = CurveTransport()
        old.supportsCurve = false
        XCTAssertThrowsError(try ROGACPIBridgeClient(transport: old).queryFactoryFanCurve(.cpu, mode: .turbo))
        XCTAssertTrue(old.queries.isEmpty)
        let transport = CurveTransport()
        let client = try ROGACPIBridgeClient(transport: transport)
        for mode in ROGFanCurveMode.allCases {
            for channel in ROGFanChannel.allCases {
                XCTAssertEqual(try client.queryFactoryFanCurve(channel, mode: mode).mode, mode)
            }
        }
        XCTAssertEqual(transport.queries.count, 6)
        XCTAssertEqual(transport.writes, 0)
        XCTAssertFalse(client.canRequestThermalMode)
    }

    func testCurveXPCPacketRoundTripAndLegacyStatusDefault() throws {
        let raw = try ROGXPCTransport.decodeFactoryCurve(curveWirePayload(), channel: .cpu, mode: .balanced)
        let curve = try ROGACPIBridgeClient.decodeFactoryFanCurve(raw.reply, byteCount: raw.byteCount,
                                                                  channel: .cpu, mode: .balanced,
                                                                  at: Date(timeIntervalSince1970: 123))
        XCTAssertEqual(curve, try curveFixtureValue())
        let status = ROGBridgeXPCStatus(abi: 2, firmwareProfile: rogReviewedFirmwareProfile,
                                        supportsThermalModeWrite: false, supportsFactoryFanCurveRead: true)
        XCTAssertEqual(ROGBridgeXPCStatus(dictionary: status.dictionary), status)
        var legacy = status.dictionary
        legacy.removeValue(forKey: ROGBridgeXPCKey.supportsFactoryFanCurveRead)
        XCTAssertFalse(try XCTUnwrap(ROGBridgeXPCStatus(dictionary: legacy)).supportsFactoryFanCurveRead)
    }

    func testCurveXPCRejectsMissingFieldsOversizedNumbersAndWrongRequestIdentity() {
        let valid = curveWirePayload()
        for key in ["magic", "abi", "requestID", "evaluationStatus", "objectType", "rawValue",
                    "channel", "mode", "reserved", "curveLength", "curveBytes"] {
            var missing = valid
            missing.removeValue(forKey: key)
            XCTAssertThrowsError(try ROGXPCTransport.decodeFactoryCurve(missing, channel: .cpu, mode: .balanced), key)
        }
        for (key, value): (String, Any) in [
            ("evaluationStatus", NSNumber(value: UInt64(1) << 32)), ("objectType", NSNumber(value: (UInt64(1) << 32) + 2)),
            ("requestID", NSNumber(value: -1)), ("evaluationStatus", true), ("objectType", NSNumber(value: 2.5)),
            ("channel", NSNumber(value: 1)), ("mode", NSNumber(value: 1)), ("curveLength", NSNumber(value: 32)),
            ("curveBytes", [NSNumber](repeating: 0, count: 15)),
            ("curveBytes", [NSNumber](repeating: 256, count: 16)), ("curveBytes", [Bool](repeating: true, count: 16))
        ] {
            var invalid = valid
            invalid[key] = value
            XCTAssertThrowsError(try ROGXPCTransport.decodeFactoryCurve(invalid, channel: .cpu, mode: .balanced), key)
        }
    }

    @MainActor
    func testChoosingAndReadingFactoryModeNeverSubmitsPerformanceMode() async throws {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        model.selectFactoryCurveMode(.silent)
        let before = await session.queriedFactoryCurves()
        XCTAssertTrue(before.isEmpty)
        await session.configureFactoryCurve(.cpu, result: .success(try curveFixtureValue(.cpu, mode: .silent)))
        await session.configureFactoryCurve(.gpu, result: .success(try curveFixtureValue(.gpu, mode: .silent)))
        await model.refreshFactoryFanCurves()
        XCTAssertEqual(model.factoryFanCurves[.cpu]?.mode, .silent)
        XCTAssertEqual(model.factoryFanCurves[.gpu]?.channel, .gpu)
        let modes = await session.submittedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
        XCTAssertNil(model.lastSubmittedMode)
        model.selectFactoryCurveMode(.turbo)
        XCTAssertTrue(model.factoryFanCurves.isEmpty)
    }

    @MainActor
    func testPerFanFailureClearsStaleValuesButAllowsOtherFan() async throws {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await session.configureFactoryCurve(.cpu, result: .success(try curveFixtureValue(.cpu)))
        await session.configureFactoryCurve(.gpu, result: .success(try curveFixtureValue(.gpu)))
        await model.refreshFactoryFanCurves()
        await session.configureFactoryCurve(.cpu, result: .failure(ROGACPIBridgeError.malformedResponse))
        await model.refreshFactoryFanCurves()
        XCTAssertNil(model.factoryFanCurves[.cpu])
        XCTAssertNotNil(model.factoryFanCurveErrors[.cpu])
        XCTAssertNotNil(model.factoryFanCurves[.gpu])
    }

    @MainActor
    func testTimeoutStopsBatchAndBlocksSpeedAndPerformanceWrites() async {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(ROGACPIBridgeCapability(rawValue: 0x10003, requestID: 1)), canWrite: true)
        await session.configureFactoryCurve(.cpu, result: .failure(ROGACPIBridgeError.timedOut))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshPerformanceCapability()
        await model.refreshFactoryFanCurves()
        await model.refreshFactoryFanCurves()
        await model.refreshFanSpeeds()
        await model.submitPerformanceMode(.silent)
        let curves = await session.queriedFactoryCurves()
        let speeds = await session.queriedFans()
        let writes = await session.submittedPerformanceModes()
        XCTAssertEqual(curves.count, 1)
        XCTAssertTrue(speeds.isEmpty)
        XCTAssertTrue(writes.isEmpty)
        XCTAssertFalse(model.canSubmitPerformanceMode)
    }

    @MainActor
    func testSleepIgnoresLateCurveAndStillLatchesLateTimeout() async throws {
        for timedOut in [false, true] {
            let session = FakeHardwareSession()
            let result: Result<ROGFactoryFanCurve, Error> = timedOut
                ? .failure(ROGACPIBridgeError.timedOut) : .success(try curveFixtureValue())
            await session.configureFactoryCurve(.cpu, result: result, delay: 100_000_000)
            let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
            let task = Task { await model.refreshFactoryFanCurves() }
            for _ in 0..<100 {
                if !(await session.queriedFactoryCurves()).isEmpty { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            let started = await session.queriedFactoryCurves()
            XCTAssertEqual(started.count, 1)
            XCTAssertFalse(model.canReadFanSpeeds)
            model.notePerformanceSessionBreak("系统休眠")
            _ = await task.value
            XCTAssertTrue(model.factoryFanCurves.isEmpty)
            XCTAssertFalse(model.isReadingFactoryCurves)
            XCTAssertEqual(model.acpiRequestTimedOut, timedOut)
            let queries = await session.queriedFactoryCurves()
            XCTAssertEqual(queries.count, 1)
        }
    }

    @MainActor
    func testCurveGUIHasExplicitReadAndGatedEditorActionsAndRendersFixtures() async throws {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        await session.configureFactoryCurve(.cpu, result: .success(try curveFixtureValue(.cpu)))
        await session.configureFactoryCurve(.gpu, result: .success(try curveFixtureValue(.gpu)))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshFactoryFanCurves()
        let controller = MainWindowController(model: model)
        XCTAssertNotNil(controller.factoryCurveReadButton.action)
        XCTAssertTrue(controller.factoryCurveReadButton.isEnabled)
        XCTAssertEqual(controller.factoryCurveModeControl.selectedSegment, 1)
        XCTAssertNotNil(controller.fanButton.action)
        XCTAssertTrue(controller.fanButton.isEnabled)
        if let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let window = try XCTUnwrap(controller.window)
            window.appearance = NSAppearance(named: .aqua)
            for width in [720, 620] {
                window.setContentSize(NSSize(width: width, height: 1450))
                let view = try XCTUnwrap(window.contentView)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: directory).appendingPathComponent("factory-curves-\(width).png"))
            }
        }
    }
}
