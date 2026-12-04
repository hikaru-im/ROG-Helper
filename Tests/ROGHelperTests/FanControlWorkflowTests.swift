import Foundation
import XCTest
@testable import ROGACPIBridgeKit
@testable import ROGHelper

@MainActor
final class FanControlWorkflowTests: XCTestCase {
    private func prepared(writable: Bool = true) async throws
        -> (FakeHardwareSession, ROGAppModel, [ROGFanChannel: ROGFanCurveDraft]) {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(.init(rawValue: 0x10003, requestID: 1)),
                                                     canWrite: true, canWriteFanCurves: writable)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refresh()
        var drafts: [ROGFanChannel: ROGFanCurveDraft] = [:]
        for channel in ROGFanChannel.allCases {
            let factory = try ROGFactoryFanCurve(channel: channel, mode: .balanced,
                bytes: [55,62,66,70,74,78,78,78,1,9,18,27,36,60,60,60],
                requestID: UInt64(channel.rawValue) + 10, sampledAt: Date())
            await session.configureFactoryCurve(channel, result: .success(factory))
            drafts[channel] = try ROGFanCurveDraft(factory: factory)
        }
        await model.refreshFactoryFanCurves()
        return (session, model, drafts)
    }

    func testSuccessfulPairRecordsTwoSubmissionsWithoutChangingPerformanceModeOrReapplying() async throws {
        let (session, model, drafts) = try await prepared()
        await model.submitFanCurveDrafts(drafts)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertEqual(attempts.map(\.channel), [.cpu, .gpu])
        for channel in ROGFanChannel.allCases {
            guard case .submitted = model.fanSubmissionStates[channel] else { return XCTFail("missing submission") }
        }
        XCTAssertTrue(model.factoryFanCurves.isEmpty)
        XCTAssertNil(model.lastSubmittedMode)
        let modes = await session.attemptedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
        await model.submitFanCurveDrafts(drafts)
        let repeated = await session.attemptedFanCurveWrites()
        XCTAssertEqual(repeated.count, 2)
    }

    func testCPUFailureStopsGPUAndNeverRetriesOrAutomaticallyRestores() async throws {
        for error in [ROGACPIBridgeError.queryFailed(-1), .timedOut] {
            let (session, model, drafts) = try await prepared()
            await session.configureFanCurveWrite(.cpu, result: .failure(error))
            await model.submitFanCurveDrafts(drafts)
            let attempts = await session.attemptedFanCurveWrites()
            let modes = await session.attemptedPerformanceModes()
            XCTAssertEqual(attempts.map(\.channel), [.cpu])
            XCTAssertEqual(model.fanSubmissionStates[.gpu], .notAttempted)
            guard case .uncertain = model.fanSubmissionStates[.cpu] else { return XCTFail("failure must be uncertain") }
            XCTAssertTrue(modes.isEmpty)
            XCTAssertEqual(model.acpiRequestTimedOut, error == .timedOut)
            XCTAssertEqual(model.canReadFanSpeeds, error != .timedOut)
        }
    }

    func testGPUFailurePreservesCPUReceiptAndReportsPartialUnknownState() async throws {
        let (session, model, drafts) = try await prepared()
        await session.configureFanCurveWrite(.gpu, result: .failure(ROGACPIBridgeError.queryFailed(-1)))
        await model.submitFanCurveDrafts(drafts)
        guard case .submitted = model.fanSubmissionStates[.cpu],
              case .uncertain = model.fanSubmissionStates[.gpu] else { return XCTFail("partial states lost") }
        XCTAssertTrue(model.errorMessage?.contains("可能部分改变") == true)
        let modes = await session.attemptedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
    }

    func testCPUOnlySuccessDispatchesOneRequestAndInvalidatesBothSnapshots() async throws {
        let (session, model, drafts) = try await prepared()
        await model.submitCPUFanCurveDraft(drafts)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertEqual(attempts.map(\.channel), [.cpu])
        guard case .submitted = model.fanSubmissionStates[.cpu] else { return XCTFail("missing CPU submission") }
        XCTAssertEqual(model.fanSubmissionStates[.gpu], .notAttempted)
        XCTAssertTrue(model.factoryFanCurves.isEmpty)
        XCTAssertTrue(model.actionMessage?.contains("GPU 未派发") == true)
        let modes = await session.attemptedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
    }

    func testCPUOnlyFailureStopsWithoutGPUAndNeverAutoRestores() async throws {
        let (session, model, drafts) = try await prepared()
        await session.configureFanCurveWrite(.cpu, result: .failure(ROGACPIBridgeError.queryFailed(-1)))
        await model.submitCPUFanCurveDraft(drafts)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertEqual(attempts.map(\.channel), [.cpu])
        guard case .uncertain = model.fanSubmissionStates[.cpu] else { return XCTFail("missing uncertain CPU state") }
        XCTAssertEqual(model.fanSubmissionStates[.gpu], .notAttempted)
        XCTAssertTrue(model.factoryFanCurves.isEmpty)
        let modes = await session.attemptedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
    }

    func testCPUOnlyRejectsMissingOrStaleCPUWithoutAnyHardwareWrite() async throws {
        let (session, model, drafts) = try await prepared()
        await model.submitCPUFanCurveDraft([:])
        var noCPU = drafts
        noCPU.removeValue(forKey: .cpu)
        await model.submitCPUFanCurveDraft(noCPU)
        model.selectFactoryCurveMode(.silent)
        await model.submitCPUFanCurveDraft(drafts)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertTrue(attempts.isEmpty)
    }

    func testGPUOnlySuccessDispatchesOneRequestAndInvalidatesBothSnapshots() async throws {
        let (session, model, drafts) = try await prepared()
        await model.submitGPUFanCurveDraft(drafts)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertEqual(attempts.map(\.channel), [.gpu])
        XCTAssertEqual(model.fanSubmissionStates[.cpu], .notAttempted)
        guard case .submitted = model.fanSubmissionStates[.gpu] else { return XCTFail("missing GPU submission") }
        XCTAssertTrue(model.factoryFanCurves.isEmpty)
        XCTAssertTrue(model.actionMessage?.contains("CPU 未派发") == true)
        let modes = await session.attemptedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
    }

    func testGPUOnlyFailureStopsWithoutCPUAndNeverAutoRestores() async throws {
        let (session, model, drafts) = try await prepared()
        await session.configureFanCurveWrite(.gpu, result: .failure(ROGACPIBridgeError.queryFailed(-1)))
        await model.submitGPUFanCurveDraft(drafts)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertEqual(attempts.map(\.channel), [.gpu])
        XCTAssertEqual(model.fanSubmissionStates[.cpu], .notAttempted)
        guard case .uncertain = model.fanSubmissionStates[.gpu] else { return XCTFail("missing uncertain GPU state") }
        XCTAssertTrue(model.factoryFanCurves.isEmpty)
        let modes = await session.attemptedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
    }

    func testGPUOnlyRejectsMissingOrStaleGPUWithoutAnyHardwareWrite() async throws {
        let (session, model, drafts) = try await prepared()
        await model.submitGPUFanCurveDraft([:])
        var noGPU = drafts
        noGPU.removeValue(forKey: .gpu)
        await model.submitGPUFanCurveDraft(noGPU)
        model.selectFactoryCurveMode(.silent)
        await model.submitGPUFanCurveDraft(drafts)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertTrue(attempts.isEmpty)
    }

    func testMissingCapabilityOrStaleSnapshotNeverCallsHardwareWrite() async throws {
        for writable in [false, true] {
            let (session, model, drafts) = try await prepared(writable: writable)
            if writable { model.selectFactoryCurveMode(.silent) }
            await model.submitFanCurveDrafts(drafts)
            let attempts = await session.attemptedFanCurveWrites()
            XCTAssertTrue(attempts.isEmpty)
        }
        let (session, model, drafts) = try await prepared()
        await session.configurePerformanceCapability(.success(.init(rawValue: 0x10003, requestID: 2)),
                                                     canWrite: false, canWriteFanCurves: true)
        await model.refreshPerformanceCapability()
        await model.submitFanCurveDrafts(drafts)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertTrue(attempts.isEmpty)
    }

    func testInFlightCurveBatchExcludesAllOtherACPIRequestsButNotKeyboardWrites() async throws {
        let (session, model, drafts) = try await prepared()
        await session.configureFanCurveWrite(.cpu, result: .success(100), delay: 100_000_000)
        let task = Task { await model.submitFanCurveDrafts(drafts) }
        for _ in 0..<100 {
            if !(await session.attemptedFanCurveWrites()).isEmpty { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(model.isSubmittingFanCurves)
        let probeCount = await session.queriedPerformanceCapabilityCount()
        await model.refreshFanSpeeds()
        await model.refreshFactoryFanCurves()
        await model.refreshPerformanceCapability()
        await model.submitPerformanceMode(.silent)
        await model.submitPerformanceMode(.turbo)
        await model.setBrightness(2)
        let modes = await session.attemptedPerformanceModes()
        let speeds = await session.queriedFans()
        let curves = await session.queriedFactoryCurves()
        let probes = await session.queriedPerformanceCapabilityCount()
        let lights = await session.writtenLevels()
        XCTAssertTrue(modes.isEmpty)
        XCTAssertTrue(speeds.isEmpty)
        XCTAssertEqual(curves.count, 2)
        XCTAssertEqual(probes, probeCount)
        XCTAssertEqual(lights, [2])
        _ = await task.value
    }

    func testSleepIgnoresLateWriteSuccessButLatchesLateTimeoutAndNeverStartsGPU() async throws {
        for timedOut in [false, true] {
            let (session, model, drafts) = try await prepared()
            await session.configureFanCurveWrite(.cpu,
                result: timedOut ? .failure(ROGACPIBridgeError.timedOut) : .success(100), delay: 100_000_000)
            let task = Task { await model.submitFanCurveDrafts(drafts) }
            for _ in 0..<100 {
                if !(await session.attemptedFanCurveWrites()).isEmpty { break }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            model.notePerformanceSessionBreak("测试休眠")
            _ = await task.value
            for channel in ROGFanChannel.allCases {
                guard case .invalidated = model.fanSubmissionStates[channel] else { return XCTFail("late result revived state") }
            }
            let attempts = await session.attemptedFanCurveWrites()
            XCTAssertEqual(attempts.count, 1)
            XCTAssertEqual(model.acpiRequestTimedOut, timedOut)
            XCTAssertFalse(model.fanCurveWriteAuthorized)
        }
    }

    func testRestoreInvalidatesCurveRecordsAtDispatchEvenWhenThermalCallFails() async throws {
        let (session, model, drafts) = try await prepared()
        await model.submitFanCurveDrafts(drafts)
        await session.configurePerformanceWrite(.failure(ROGACPIBridgeError.queryFailed(-1)), delay: 100_000_000)
        let task = Task { await model.submitPerformanceMode(.balanced) }
        for _ in 0..<100 {
            if !(await session.attemptedPerformanceModes()).isEmpty { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        for channel in ROGFanChannel.allCases {
            guard case .invalidated = model.fanSubmissionStates[channel] else { return XCTFail("not invalidated at dispatch") }
        }
        _ = await task.value
        XCTAssertNil(model.lastSubmittedMode)
        XCTAssertNotNil(model.errorMessage)
        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertEqual(attempts.count, 2)
    }

    func testRestoreIsGlobalExplicitModeRequestNotFactoryCurveUploadAndZeroReturnIsNotSuccess() async throws {
        for value: UInt64 in [0, 1] {
            let (session, model, _) = try await prepared()
            await session.configurePerformanceWrite(.success(.init(requestID: 200, mode: 2, firmwareValue: value, submittedAt: Date())))
            await model.submitPerformanceMode(.silent)
            let modes = await session.attemptedPerformanceModes()
            let curves = await session.attemptedFanCurveWrites()
            XCTAssertEqual(modes, [2])
            XCTAssertTrue(curves.isEmpty)
            if value == 0 {
                XCTAssertNil(model.lastSubmittedMode)
                XCTAssertNotNil(model.errorMessage)
            } else {
                XCTAssertEqual(model.lastSubmittedMode, .silent)
                XCTAssertEqual(model.actionMessage, "性能模式已恢复：静音")
            }
        }
    }
}
