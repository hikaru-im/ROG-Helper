import AppKit
import XCTest
import ROGACPIBridgeKit
@testable import ROGHelper

/// In-memory fixtures only; no daemon, kernel or firmware access.
final class ACPISessionSafetyTests: XCTestCase {
    @MainActor
    func testCapabilityProbeExcludesFanReadsAndPerformanceSubmission() async throws {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(.init(rawValue: 0x10003, requestID: 1)), canWrite: true)
        await session.configurePerformanceProbe(delayNanoseconds: 100_000_000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        let task = Task { await model.refreshPerformanceCapability() }
        for _ in 0..<100 {
            if await session.isPerformanceProbeStarted() { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(model.isRefreshingPerformanceCapability)
        XCTAssertFalse(model.canReadFanSpeeds)
        XCTAssertFalse(model.canReadFactoryFanCurves)
        await model.refreshFanSpeeds()
        await model.refreshFactoryFanCurves()
        await model.submitPerformanceMode(.silent)
        _ = await task.value
        let fans = await session.queriedFans()
        let curves = await session.queriedFactoryCurves()
        let writes = await session.attemptedPerformanceModes()
        XCTAssertTrue(fans.isEmpty)
        XCTAssertTrue(curves.isEmpty)
        XCTAssertTrue(writes.isEmpty)
        XCTAssertTrue(model.canReadFanSpeeds)
        XCTAssertTrue(model.canSubmitPerformanceMode)
    }

    @MainActor
    func testBothFanReadKindsExcludeCapabilityRefresh() async throws {
        for curve in [false, true] {
            let session = FakeHardwareSession()
            if curve {
                await session.configureFactoryCurve(.cpu, result: .failure(ROGACPIBridgeError.fanCurveReadUnavailable), delay: 100_000_000)
            } else {
                await session.configureFan(.cpu, result: .failure(ROGACPIBridgeError.fanReadUnavailable), delay: 100_000_000)
            }
            let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
            let task = Task {
                if curve { await model.refreshFactoryFanCurves() }
                else { await model.refreshFanSpeeds() }
            }
            for _ in 0..<100 {
                if model.isReadingFans || model.isReadingFactoryCurves { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(model.isReadingFans || model.isReadingFactoryCurves)
            await model.refreshPerformanceCapability()
            _ = await task.value
            let count = await session.queriedPerformanceCapabilityCount()
            XCTAssertEqual(count, 0)
            XCTAssertTrue(model.canReadFanSpeeds)
        }
    }

    @MainActor
    func testEveryACPITimeoutBlocksAllSubsequentACPIEntryPoints() async {
        for source in ["speed", "curve", "capability", "write"] {
            let session = FakeHardwareSession()
            await session.configurePerformanceCapability(.success(.init(rawValue: 0x10003, requestID: 1)), canWrite: true)
            let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
            await model.refreshPerformanceCapability()
            switch source {
            case "speed":
                await session.configureFan(.cpu, result: .failure(ROGACPIBridgeError.timedOut))
                await model.refreshFanSpeeds()
            case "curve":
                await session.configureFactoryCurve(.cpu, result: .failure(ROGACPIBridgeError.timedOut))
                await model.refreshFactoryFanCurves()
            case "capability":
                await session.configurePerformanceCapability(.failure(ROGACPIBridgeError.timedOut))
                await model.refreshPerformanceCapability()
            default:
                await session.configurePerformanceWrite(.failure(ROGACPIBridgeError.timedOut))
                await model.submitPerformanceMode(.turbo)
            }
            let probesBefore = await session.queriedPerformanceCapabilityCount()
            let fansBefore = await session.queriedFans().count
            let curvesBefore = await session.queriedFactoryCurves().count
            let writesBefore = await session.attemptedPerformanceModes()
            // Neither wake/session invalidation nor explicit refresh clears the latch.
            model.notePerformanceSessionBreak("系统唤醒")
            await model.refreshPerformanceCapability()
            await model.refreshFanSpeeds()
            await model.refreshFactoryFanCurves()
            await model.submitPerformanceMode(.silent)
            let probesAfter = await session.queriedPerformanceCapabilityCount()
            let fansAfter = await session.queriedFans().count
            let curvesAfter = await session.queriedFactoryCurves().count
            let writesAfter = await session.attemptedPerformanceModes()
            XCTAssertEqual(probesAfter, probesBefore, source)
            XCTAssertEqual(fansAfter, fansBefore, source)
            XCTAssertEqual(curvesAfter, curvesBefore, source)
            XCTAssertEqual(writesAfter, writesBefore, source)
            XCTAssertTrue(model.acpiRequestTimedOut, source)
            XCTAssertNotNil(model.acpiTimeoutNotice, source)
            XCTAssertTrue(model.performanceCapabilitySummary.contains("超时"), source)
        }
    }

    @MainActor
    func testSleepDiscardsLateCapabilityAndStillLatchesItsTimeout() async throws {
        for timeout in [false, true] {
            let session = FakeHardwareSession()
            let result: Result<ROGACPIBridgeCapability, Error> = timeout
                ? .failure(ROGACPIBridgeError.timedOut) : .success(.init(rawValue: 0x10003, requestID: 1))
            await session.configurePerformanceCapability(result, canWrite: true)
            await session.configurePerformanceProbe(delayNanoseconds: 100_000_000)
            let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
            let task = Task { await model.refreshPerformanceCapability() }
            for _ in 0..<100 {
                if await session.isPerformanceProbeStarted() { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(model.isRefreshingPerformanceCapability)
            model.notePerformanceSessionBreak("系统休眠")
            _ = await task.value
            XCTAssertNil(model.performanceCapability)
            XCTAssertFalse(model.performanceWriteAuthorized)
            XCTAssertFalse(model.isRefreshingPerformanceCapability)
            XCTAssertEqual(model.acpiRequestTimedOut, timeout)
        }
    }

    @MainActor
    func testSleepDiscardsLateSubmissionAndStillLatchesItsTimeout() async throws {
        for timeout in [false, true] {
            let session = FakeHardwareSession()
            await session.configurePerformanceCapability(.success(.init(rawValue: 0x10003, requestID: 1)), canWrite: true)
            let result: Result<ROGACPIModeRequest, Error> = timeout ? .failure(ROGACPIBridgeError.timedOut)
                : .success(.init(requestID: 2, mode: 1, firmwareValue: 1, submittedAt: Date()))
            await session.configurePerformanceWrite(result, delay: 100_000_000)
            let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
            await model.refreshPerformanceCapability()
            let task = Task { await model.submitPerformanceMode(.turbo) }
            for _ in 0..<100 {
                if !(await session.attemptedPerformanceModes()).isEmpty { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(model.isSubmittingPerformanceMode)
            await model.refreshPerformanceCapability()
            let probes = await session.queriedPerformanceCapabilityCount()
            XCTAssertEqual(probes, 1)
            model.notePerformanceSessionBreak("系统休眠")
            _ = await task.value
            XCTAssertNil(model.lastSubmittedMode)
            XCTAssertNil(model.lastSubmittedModeAt)
            XCTAssertFalse(model.isSubmittingPerformanceMode)
            XCTAssertEqual(model.acpiRequestTimedOut, timeout)
        }
    }

    @MainActor
    func testTimeoutGUIStopsBothReadButtonsAndExplainsWhy() async throws {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        await session.configureFan(.cpu, result: .failure(ROGACPIBridgeError.timedOut))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshFanSpeeds()
        let controller = MainWindowController(model: model)
        XCTAssertFalse(controller.fanReadButton.isEnabled)
        XCTAssertFalse(controller.factoryCurveReadButton.isEnabled)
        XCTAssertTrue(controller.factoryCurveReadButton.toolTip?.contains("超时") == true)
        XCTAssertTrue(model.acpiTimeoutNotice?.contains("不能证明固件已恢复") == true)
        if let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let window = try XCTUnwrap(controller.window)
            window.appearance = NSAppearance(named: .aqua)
            window.setContentSize(NSSize(width: 620, height: 1450))
            let view = try XCTUnwrap(window.contentView)
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("acpi-timeout-620.png"))
        }
    }
}
