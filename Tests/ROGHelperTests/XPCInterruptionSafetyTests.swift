import AppKit
import XCTest
import ROGXPCProtocol
@testable import ROGACPIBridgeKit
@testable import ROGHelper

/// Anonymous endpoint; no daemon identity checks, IOKit or firmware operations.
private final class InterruptingService: NSObject, NSXPCListenerDelegate, ROGBridgeXPCService, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    private var heldReplies: [([String: Any]) -> Void] = []
    private var calls = 0
    private let busyReply: Bool

    init(busyReply: Bool) { self.busyReply = busyReply }
    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return calls }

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
        heldReplies.removeAll()
        lock.unlock()
        active.forEach { $0.invalidate() }
    }

    func bridgeStatus(withReply reply: @escaping ([String: Any]) -> Void) {
        reply(ROGBridgeXPCStatus(abi: 2, firmwareProfile: rogReviewedFirmwareProfile,
            supportsThermalModeWrite: true, supportsFanSpeedRead: true,
            supportsFactoryFanCurveRead: true, supportsFanCurveWrite: true).dictionary)
    }

    private func respond(_ reply: @escaping ([String: Any]) -> Void) {
        lock.lock()
        calls += 1
        if !busyReply { heldReplies.append(reply) }
        let active = connections
        lock.unlock()
        if busyReply { reply(ROGBridgeXPCResult(failure: .daemonBusy, detail: "fixture busy").dictionary) }
        else { active.forEach { $0.invalidate() } }
    }

    func queryCapability(withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
    func requestThermalMode(_ mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
    func queryFanSpeed(_ channel: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
    func queryFactoryFanCurve(_ channel: UInt32, mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
    func requestFanCurve(_ channel: UInt32, mode: UInt32, factoryRequestID: UInt64,
                         percentages: [NSNumber], withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
    func queryControl(_ control: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
    func setControl(_ control: UInt32, value: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
    func drainATKEvents(withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
    func subscribeATKEvents(endpoint: NSXPCListenerEndpoint,
                            withReply reply: @escaping ([String: Any]) -> Void) { respond(reply) }
}

private final class InterruptingEndpoint {
    let service: InterruptingService
    let listener = NSXPCListener.anonymous()
    let transport: ROGXPCTransport

    init(busyReply: Bool = false) {
        service = InterruptingService(busyReply: busyReply)
        listener.delegate = service
        listener.resume()
        transport = ROGXPCTransport(connection: NSXPCConnection(listenerEndpoint: listener.endpoint),
                                    firmwareReplyTimeout: 1)
    }
    deinit { transport.invalidate(); service.stop(); listener.invalidate() }
}

final class XPCInterruptionSafetyTests: XCTestCase {
    func testAnonymousInterruptionAfterEveryFirmwareRequestIsUnknownNotDaemonAbsent() throws {
        let factory = try ROGFactoryFanCurve(channel: .cpu, mode: .balanced,
            bytes: [30,40,50,60,70,80,90,100,1,10,20,30,40,60,80,100], requestID: 1, sampledAt: Date())
        let request = try ROGFanCurveWriteRequest(draft: ROGFanCurveDraft(factory: factory))
        for operation in 0..<5 {
            let endpoint = InterruptingEndpoint()
            _ = try endpoint.transport.handshake()
            XCTAssertThrowsError(try dispatch(operation, through: endpoint.transport, request: request)) {
                XCTAssertEqual($0 as? ROGACPIBridgeError, .connectionInterrupted)
            }
            XCTAssertEqual(endpoint.service.requestCount, 1)
            // No new request or metadata reuse is permitted on this transport.
            for next in 0..<5 {
                XCTAssertThrowsError(try dispatch(next, through: endpoint.transport, request: request)) {
                    XCTAssertEqual($0 as? ROGACPIBridgeError, .connectionInterrupted)
                }
            }
            XCTAssertThrowsError(try endpoint.transport.metadata()) {
                XCTAssertEqual($0 as? ROGACPIBridgeError, .connectionInterrupted)
            }
            XCTAssertThrowsError(try endpoint.transport.handshake()) {
                XCTAssertEqual($0 as? ROGACPIBridgeError, .connectionInterrupted)
            }
            XCTAssertEqual(endpoint.service.requestCount, 1)
        }
    }

    func testTypedBusyRepliesDoNotCloseTransportOrBecomeConnectionFailures() throws {
        let factory = try ROGFactoryFanCurve(channel: .cpu, mode: .balanced,
            bytes: [30,40,50,60,70,80,90,100,1,10,20,30,40,60,80,100], requestID: 1, sampledAt: Date())
        let request = try ROGFanCurveWriteRequest(draft: ROGFanCurveDraft(factory: factory))
        let endpoint = InterruptingEndpoint(busyReply: true)
        _ = try endpoint.transport.handshake()
        for _ in 0..<2 {
            for operation in 0..<5 {
                XCTAssertThrowsError(try dispatch(operation, through: endpoint.transport, request: request)) {
                    XCTAssertEqual($0 as? ROGACPIBridgeError, .busy)
                }
                XCTAssertTrue(try endpoint.transport.metadata().supportsThermalModeWrite)
            }
        }
        XCTAssertEqual(endpoint.service.requestCount, 10)
    }

    func testOnlyTimeoutAndInterruptedReplyRequireSessionStop() {
        XCTAssertTrue(ROGACPIBridgeError.timedOut.requiresACPISessionStop)
        XCTAssertTrue(ROGACPIBridgeError.connectionInterrupted.requiresACPISessionStop)
        for error in [ROGACPIBridgeError.busy, .daemonUnavailable, .daemonRejected("fixture"),
                      .fanCurveWriteUnavailable, .staleFanCurveBaseline, .queryFailed(-1)] {
            XCTAssertFalse(error.requiresACPISessionStop)
        }
    }

    private func dispatch(_ operation: Int, through transport: ROGXPCTransport,
                          request: ROGFanCurveWriteRequest) throws {
        switch operation {
        case 0: _ = try transport.queryThermalCapability()
        case 1: _ = try transport.queryFanSpeed(.cpu)
        case 2: _ = try transport.queryFactoryFanCurve(.cpu, mode: .balanced)
        case 3: _ = try transport.requestThermalMode(0)
        default: _ = try transport.requestFanCurve(request)
        }
    }

    @MainActor
    func testInterruptedCPUReadStopsBatchAndClosesSession() async {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(.init(rawValue: 0x10003, requestID: 1)), canWrite: true)
        await session.configureFan(.cpu, result: .failure(ROGACPIBridgeError.connectionInterrupted))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshPerformanceCapability()
        await model.refreshFanSpeeds()
        let reads = await session.queriedFans()
        XCTAssertEqual(reads, [.cpu])
        XCTAssertTrue(model.fanErrors[.gpu]?.hasPrefix("未派发") == true)
        XCTAssertFalse(model.canReadFanSpeeds)
        XCTAssertFalse(model.canReadFactoryFanCurves)
        XCTAssertFalse(model.canSubmitPerformanceMode)
        XCTAssertFalse(model.canSubmitPerformanceMode)
        XCTAssertFalse(model.canCheckInstallationHealth)
        XCTAssertTrue(model.performanceCapabilitySummary.contains("连接中断"))
    }

    @MainActor
    private func prepared(_ source: String, delay: UInt64 = 0) async throws
        -> (FakeHardwareSession, ROGAppModel, [ROGFanChannel: ROGFanCurveDraft]) {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(.init(rawValue: 0x10003, requestID: 1)),
                                                     canWrite: true, canWriteFanCurves: true)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refresh()
        var drafts: [ROGFanChannel: ROGFanCurveDraft] = [:]
        for channel in ROGFanChannel.allCases {
            let factory = try ROGFactoryFanCurve(channel: channel, mode: .balanced,
                bytes: [30,40,50,60,70,80,90,100,1,10,20,30,40,60,80,100],
                requestID: UInt64(channel.rawValue) + 10, sampledAt: Date())
            drafts[channel] = try ROGFanCurveDraft(factory: factory)
            await session.configureFactoryCurve(channel, result: .success(factory))
        }
        await model.refreshFactoryFanCurves()
        switch source {
        case "speed": await session.configureFan(.cpu, result: .failure(ROGACPIBridgeError.connectionInterrupted), delay: delay)
        case "curve": await session.configureFactoryCurve(.cpu, result: .failure(ROGACPIBridgeError.connectionInterrupted), delay: delay)
        case "capability":
            await session.configurePerformanceCapability(.failure(ROGACPIBridgeError.connectionInterrupted))
            await session.configurePerformanceProbe(delayNanoseconds: delay)
        case "write", "restore":
            await session.configurePerformanceWrite(.failure(ROGACPIBridgeError.connectionInterrupted), delay: delay)
        default:
            await session.configureFanCurveWrite(source == "gpu" ? .gpu : .cpu,
                result: .failure(ROGACPIBridgeError.connectionInterrupted), delay: delay)
        }
        return (session, model, drafts)
    }

    @MainActor
    private func trigger(_ source: String, model: ROGAppModel,
                         drafts: [ROGFanChannel: ROGFanCurveDraft]) async {
        switch source {
        case "speed": await model.refreshFanSpeeds()
        case "curve": await model.refreshFactoryFanCurves()
        case "capability": await model.refreshPerformanceCapability()
        case "write": await model.submitPerformanceMode(.balanced)
        case "restore": await model.submitPerformanceMode(.balanced)
        case "cpu": await model.submitCPUFanCurveDraft(drafts)
        case "gpu": await model.submitGPUFanCurveDraft(drafts)
        default: await model.submitFanCurveDrafts(drafts)
        }
    }

    @MainActor
    func testEveryInterruptedModelEntryStaysClosedAcrossSleepRefreshAndRestoreButAllowsHID() async throws {
        for source in ["speed", "curve", "capability", "write", "restore", "pair", "cpu", "gpu"] {
            let (session, model, drafts) = try await prepared(source)
            await trigger(source, model: model, drafts: drafts)
            XCTAssertEqual(model.acpiSessionStopReason, .connectionInterrupted, source)
            XCTAssertFalse(model.acpiRequestTimedOut, "interruption is not a timeout")
            XCTAssertNil(model.acpiTimeoutNotice)
            XCTAssertTrue(model.acpiSafetyNotice?.contains("结果未知") == true)
            let probes = await session.queriedPerformanceCapabilityCount()
            let speeds = await session.queriedFans()
            let curves = await session.queriedFactoryCurves()
            let modes = await session.attemptedPerformanceModes()
            let writes = await session.attemptedFanCurveWrites()
            if source == "curve" {
                XCTAssertEqual(curves.count, 3, "CPU failure must not dispatch GPU")
                XCTAssertTrue(model.factoryFanCurveErrors[.gpu]?.hasPrefix("未派发") == true)
            }
            if source == "pair" { XCTAssertEqual(writes.map(\.channel), [.cpu]) }
            model.notePerformanceSessionBreak("系统休眠/唤醒")
            await model.refresh()
            await model.refreshInstallationHealth()
            await model.refreshFanSpeeds()
            await model.refreshFactoryFanCurves()
            await model.submitPerformanceMode(.silent)
            await model.submitPerformanceMode(.silent)
            await model.submitFanCurveDrafts(drafts)
            await model.submitCPUFanCurveDraft(drafts)
            await model.submitGPUFanCurveDraft(drafts)
            let nextProbes = await session.queriedPerformanceCapabilityCount()
            let nextSpeeds = await session.queriedFans()
            let nextCurves = await session.queriedFactoryCurves()
            let nextModes = await session.attemptedPerformanceModes()
            let nextWrites = await session.attemptedFanCurveWrites()
            XCTAssertEqual(nextProbes, probes, source)
            XCTAssertEqual(nextSpeeds, speeds, source)
            XCTAssertEqual(nextCurves.count, curves.count, source)
            XCTAssertEqual(nextModes, modes, source)
            XCTAssertEqual(nextWrites, writes, source)
            XCTAssertFalse(model.canReadFanSpeeds)
            XCTAssertFalse(model.canCheckInstallationHealth)
            await model.setBrightness(2)
            let levels = await session.writtenLevels()
            XCTAssertEqual(levels, [2], "independent HID control must remain usable")
        }
    }

    @MainActor
    func testLateInterruptionAfterSleepStillLatchesEveryEntryPoint() async throws {
        for source in ["speed", "curve", "capability", "write", "restore", "pair", "cpu", "gpu"] {
            let (_, model, drafts) = try await prepared(source, delay: 100_000_000)
            let task = Task { await trigger(source, model: model, drafts: drafts) }
            for _ in 0..<100 {
                if model.isReadingFans || model.isReadingFactoryCurves || model.isSubmittingFanCurves
                    || model.isSubmittingPerformanceMode || model.isRefreshingPerformanceCapability { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertNil(model.acpiSessionStopReason, source)
            model.notePerformanceSessionBreak("测试休眠")
            _ = await task.value
            XCTAssertEqual(model.acpiSessionStopReason, .connectionInterrupted, source)
            XCTAssertFalse(model.canReadFanSpeeds)
            XCTAssertNil(model.lastSubmittedMode)
            XCTAssertTrue(model.factoryFanCurves.isEmpty)
        }
    }

    @MainActor
    func testInterruptedGUIUsesAccurateRedWarningAndDisabledControls() async throws {
        _ = NSApplication.shared
        let (_, model, drafts) = try await prepared("speed")
        await trigger("speed", model: model, drafts: drafts)
        let controller = MainWindowController(model: model)
        XCTAssertFalse(controller.fanReadButton.isEnabled)
        XCTAssertFalse(controller.factoryCurveReadButton.isEnabled)
        XCTAssertFalse(controller.installationCheckButton.isEnabled)
        XCTAssertTrue(controller.installationSummaryLabel.stringValue.contains("连接已中断"))
        XCTAssertEqual(controller.installationSummaryLabel.textColor, .systemRed)
        XCTAssertTrue(controller.fanReadButton.toolTip?.contains("请求结果未知") == true)
        XCTAssertFalse(controller.fanReadButton.toolTip?.contains("已超时") == true)
        if let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let window = try XCTUnwrap(controller.window)
            window.appearance = NSAppearance(named: .aqua)
            for width in [620, 720] {
                window.setContentSize(NSSize(width: width, height: 1450))
                let view = try XCTUnwrap(window.contentView)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: directory).appendingPathComponent("acpi-interrupted-\(width).png"))
            }
        }
    }
}
