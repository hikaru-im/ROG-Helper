import AppKit
import XCTest
import ROGACPIBridgeKit
import ROGBridgeProtocol
import ROGXPCProtocol
@testable import ROGHelper

private final class FanTransport: ROGACPITransport {
    var supportsRead = true
    var queries: [ROGFanChannel] = []
    var writes = 0

    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanCurveReadUnavailable
    }

    func metadata() throws -> ROGACPIBridgeMetadata {
        ROGACPIBridgeMetadata(abi: UInt64(ROG_ACPI_BRIDGE_ABI), supportsThermalModeWrite: false,
                              firmwareProfile: rogReviewedFirmwareProfile, supportsFanSpeedRead: supportsRead)
    }
    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.bridgeUnavailable
    }
    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        writes += 1
        throw ROGACPIBridgeError.permissionDenied
    }
    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        queries.append(channel)
        return (fanReply(0x10017), MemoryLayout<ROGACPIReply>.size)
    }
}

private func fanReply(_ value: UInt64) -> ROGACPIReply {
    var reply = ROGACPIReply()
    reply.magic = ROG_ACPI_BRIDGE_MAGIC
    reply.abi = ROG_ACPI_BRIDGE_ABI
    reply.requestID = 17
    reply.objectType = ROG_ACPI_OBJECT_INTEGER.rawValue
    reply.rawValue = value
    return reply
}

private func fanReading(_ channel: ROGFanChannel, rpm: UInt32 = 2300) -> ROGFanSpeedReading {
    ROGFanSpeedReading(channel: channel, rpm: rpm, rawValue: 0x10000 + UInt64(rpm / 100),
                       requestID: 17, sampledAt: Date(timeIntervalSince1970: 123))
}

final class FanReadingTests: XCTestCase {
    func testProfileHasOnlyCPUAndGPU() {
        XCTAssertEqual(Set(GA503QRProfile.profile.capabilities.fan.channels.keys), [.cpu, .gpu])
        XCTAssertEqual(Set(GA503QRProfile.fanReadMethods.keys), [.cpu, .gpu])
        XCTAssertNil(ROGFanChannel(rawValue: 2))
    }

    func testRPMScaleAndZeroArePreserved() throws {
        for (raw, rpm): (UInt64, UInt32) in [(0x10000, 0), (0x10017, 2300), (0x10078, 12000)] {
            let reading = try ROGACPIBridgeClient.decodeFanSpeed(fanReply(raw), byteCount: 32,
                                                                 channel: .gpu, at: Date(timeIntervalSince1970: 123))
            XCTAssertEqual(reading, ROGFanSpeedReading(channel: .gpu, rpm: rpm, rawValue: raw,
                                                       requestID: 17, sampledAt: Date(timeIntervalSince1970: 123)))
        }
    }

    func testMissingPresenceFlagsOverflowAndECSentinelAreRejected() {
        for raw: UInt64 in [0, 23, 0x10079, 0x1028f, 0x1ffff, 0x30017, 0xffffffff, 0x100010017, UInt64.max] {
            XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFanSpeed(fanReply(raw), byteCount: 32,
                                                                       channel: .cpu, at: Date()))
        }
    }

    func testEnvelopeEvaluationAndObjectErrorsAreNotZeroRPM() {
        var reply = fanReply(0x10000)
        reply.evaluationStatus = 1
        XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFanSpeed(reply, byteCount: 32, channel: .cpu, at: Date()))
        reply.evaluationStatus = 0
        reply.objectType = ROG_ACPI_OBJECT_BUFFER.rawValue
        XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFanSpeed(reply, byteCount: 32, channel: .cpu, at: Date()))
        reply = fanReply(0x10000)
        XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFanSpeed(reply, byteCount: 31, channel: .cpu, at: Date()))
        reply.magic = 0
        XCTAssertThrowsError(try ROGACPIBridgeClient.decodeFanSpeed(reply, byteCount: 32, channel: .cpu, at: Date()))
    }

    func testOldBridgeNeverReceivesNewSelector() throws {
        let transport = FanTransport()
        transport.supportsRead = false
        let client = try ROGACPIBridgeClient(transport: transport)
        XCTAssertThrowsError(try client.queryFanSpeed(.cpu)) { error in
            XCTAssertEqual(error as? ROGACPIBridgeError, .fanReadUnavailable)
        }
        XCTAssertTrue(transport.queries.isEmpty)
        XCTAssertEqual(transport.writes, 0)
    }

    func testReadOnlyClientCanReadWithoutAnyWrite() throws {
        let transport = FanTransport()
        let client = try ROGACPIBridgeClient(transport: transport)
        XCTAssertFalse(client.canRequestThermalMode)
        XCTAssertEqual(try client.queryFanSpeed(.cpu).rpm, 2300)
        XCTAssertEqual(try client.queryFanSpeed(.gpu).channel, .gpu)
        XCTAssertEqual(transport.queries, [.cpu, .gpu])
        XCTAssertEqual(transport.writes, 0)
    }

    func testXPCStatusIsBackwardCompatibleAndAdvertisesReadSeparately() throws {
        let old: [String: Any] = ["abi": NSNumber(value: 2), "firmwareProfile": rogReviewedFirmwareProfile,
                                  "supportsThermalModeWrite": true]
        XCTAssertFalse(try XCTUnwrap(ROGBridgeXPCStatus(dictionary: old)).supportsFanSpeedRead)
        let new = ROGBridgeXPCStatus(abi: 2, firmwareProfile: rogReviewedFirmwareProfile,
                                    supportsThermalModeWrite: false, supportsFanSpeedRead: true)
        XCTAssertEqual(ROGBridgeXPCStatus(dictionary: new.dictionary), new)
    }

    @MainActor
    func testManualReadKeepsChannelsSeparateAndDoesNotWrite() async {
        let session = FakeHardwareSession()
        await session.configureFan(.cpu, result: .success(fanReading(.cpu)))
        await session.configureFan(.gpu, result: .success(fanReading(.gpu, rpm: 0)))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refresh()
        let automaticQueries = await session.queriedFans()
        XCTAssertTrue(automaticQueries.isEmpty)
        await model.refreshFanSpeeds()
        XCTAssertEqual(model.fanReadings[.cpu]?.rpm, 2300)
        XCTAssertEqual(model.fanReadings[.gpu]?.rpm, 0)
        let queries = await session.queriedFans()
        let modes = await session.submittedPerformanceModes()
        XCTAssertEqual(queries, [.cpu, .gpu])
        XCTAssertTrue(modes.isEmpty)
        XCTAssertTrue(model.fanSpeedSummary(.cpu).contains("最近采样"))
    }

    @MainActor
    func testFailureClearsOldSampleWithoutHidingOtherFan() async {
        let session = FakeHardwareSession()
        await session.configureFan(.cpu, result: .success(fanReading(.cpu)))
        await session.configureFan(.gpu, result: .success(fanReading(.gpu)))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshFanSpeeds()
        await session.configureFan(.cpu, result: .failure(ROGACPIBridgeError.bridgeUnavailable))
        await model.refreshFanSpeeds()
        XCTAssertNil(model.fanReadings[.cpu])
        XCTAssertNotNil(model.fanErrors[.cpu])
        XCTAssertEqual(model.fanReadings[.gpu]?.rpm, 2300)
    }

    @MainActor
    func testTimeoutStopsBatchAndFurtherSamplesForSession() async {
        let session = FakeHardwareSession()
        await session.configureFan(.cpu, result: .failure(ROGACPIBridgeError.timedOut))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshFanSpeeds()
        await model.refreshFanSpeeds()
        let queries = await session.queriedFans()
        XCTAssertEqual(queries, [.cpu])
        XCTAssertFalse(model.canReadFanSpeeds)
        XCTAssertNotNil(model.fanErrors[.gpu])
    }

    @MainActor
    func testSleepDiscardsInFlightSampleAndStopsBatch() async throws {
        let session = FakeHardwareSession()
        await session.configureFan(.cpu, result: .success(fanReading(.cpu)), delay: 100_000_000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        let task = Task { await model.refreshFanSpeeds() }
        for _ in 0..<100 {
            if !(await session.queriedFans()).isEmpty { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let started = await session.queriedFans()
        XCTAssertEqual(started, [.cpu])
        model.notePerformanceSessionBreak("系统休眠")
        await task.value
        XCTAssertTrue(model.fanReadings.isEmpty)
        let queries = await session.queriedFans()
        XCTAssertEqual(queries, [.cpu])
        XCTAssertFalse(model.isReadingFans)
    }

    @MainActor
    func testGUIOffersReadAndGatedCurveEditorWithoutAutomaticWrite() {
        _ = NSApplication.shared
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: FakeHardwareSession())
        let controller = MainWindowController(model: model)
        XCTAssertTrue(controller.fanReadButton.isEnabled)
        XCTAssertNotNil(controller.fanReadButton.action)
        XCTAssertFalse(controller.fanButton.isEnabled)
        XCTAssertNotNil(controller.fanButton.action)
        XCTAssertEqual(controller.fanButton.action, controller.fanDraftButton.action)
    }

    @MainActor
    func testFanPanelSnapshotWithFixtureReadings() async throws {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        await session.configureFan(.cpu, result: .success(fanReading(.cpu)))
        await session.configureFan(.gpu, result: .success(fanReading(.gpu, rpm: 0)))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshFanSpeeds()
        let controller = MainWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: 720, height: 1100))
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(controller.fanReadButton.isEnabled)
        if let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("fans-fixture.png"))
            await session.configureFan(.cpu, result: .failure(ROGACPIBridgeError.fanReadUnavailable))
            await session.configureFan(.gpu, result: .failure(ROGACPIBridgeError.fanReadUnavailable))
            await model.refreshFanSpeeds()
            window.setContentSize(NSSize(width: 620, height: 1100))
            view.layoutSubtreeIfNeeded()
            let errorBitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: errorBitmap)
            try XCTUnwrap(errorBitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("fans-error.png"))
        }
    }
}
