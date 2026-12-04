import XCTest
import ROGACPIBridgeKit
import ROGBridgeProtocol
@testable import ROGHelper

/// Model-level behaviour of the performance control: authorization gating, the
/// Fn+F5 cycle, and invalidation on sleep. It drives the shared fake session, so
/// no firmware call is ever made.
/// File scope, so a main-actor test never sends the non-Sendable test case.
private func authorizedPerformanceSession(requestID: UInt64) async -> FakeHardwareSession {
    let session = FakeHardwareSession()
    await session.configurePerformanceCapability(.success(
        ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY),
                                requestID: requestID)),
        canWrite: true)
    return session
}

final class PerformanceControlTests: XCTestCase {

    @MainActor
    func testSubmitIsRefusedWithoutChannelAuthorization() async {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 31)))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshPerformanceCapability()
        XCTAssertFalse(model.performanceWriteAuthorized)
        XCTAssertFalse(model.canSubmitPerformanceMode)
        XCTAssertFalse(model.availability(of: .performance).isAvailable)

        await model.submitPerformanceMode(.silent)
        let modes = await session.submittedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
        XCTAssertNil(model.lastSubmittedMode)
        XCTAssertEqual(model.shortcutFeedback?.tone, .failure)
    }

    @MainActor
    func testFirstCycleStartsFromTheBalancedTarget() async {
        let session = await authorizedPerformanceSession(requestID: 32)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshPerformanceCapability()
        XCTAssertTrue(model.canSubmitPerformanceMode)
        XCTAssertTrue(model.availability(of: .performance).isAvailable)
        XCTAssertEqual(model.targetPerformanceMode, .balanced)

        await model.cyclePerformanceMode()
        let modes = await session.submittedPerformanceModes()
        XCTAssertEqual(modes, [UInt32(PerformanceMode.turbo.rawValue)])
        XCTAssertEqual(model.lastSubmittedMode, .turbo)
        XCTAssertEqual(model.targetPerformanceMode, .turbo)
    }

    @MainActor
    func testCycleFollowsTheReviewedUIOrderAndOnlyRecordsSubmissions() async {
        let session = await authorizedPerformanceSession(requestID: 33)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshPerformanceCapability()

        await model.submitPerformanceMode(.balanced)
        XCTAssertEqual(model.lastSubmittedMode, .balanced)
        XCTAssertEqual(model.performanceCapabilitySummary, "当前会话已恢复：均衡")

        await model.cyclePerformanceMode()
        XCTAssertEqual(model.lastSubmittedMode, .turbo)
        await model.cyclePerformanceMode()
        XCTAssertEqual(model.lastSubmittedMode, .silent)
        await model.cyclePerformanceMode()
        XCTAssertEqual(model.lastSubmittedMode, .balanced)

        let modes = await session.submittedPerformanceModes()
        XCTAssertEqual(modes, [0, 1, 2, 0])
    }

    @MainActor
    func testFailedWriteKeepsNoSubmittedRecord() async {
        let session = await authorizedPerformanceSession(requestID: 34)
        await session.configurePerformanceWrite(.failure(ROGACPIBridgeError.busy))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshPerformanceCapability()

        await model.submitPerformanceMode(.turbo)
        XCTAssertNil(model.lastSubmittedMode)
        XCTAssertNil(model.lastSubmittedModeAt)
        XCTAssertEqual(model.shortcutFeedback?.tone, .failure)
        XCTAssertEqual(model.performanceCapabilitySummary, "目标档位：均衡")
    }

    @MainActor
    func testSleepInvalidatesTheReceiptButKeepsTheSavedTarget() async {
        let session = await authorizedPerformanceSession(requestID: 35)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshPerformanceCapability()
        await model.submitPerformanceMode(.silent)
        XCTAssertEqual(model.lastSubmittedMode, .silent)

        model.notePerformanceSessionBreak("系统休眠")
        XCTAssertNil(model.lastSubmittedMode)
        XCTAssertNil(model.lastSubmittedModeAt)
        XCTAssertEqual(model.targetPerformanceMode, .silent)
        XCTAssertEqual(model.performanceCapabilitySummary, "目标档位：静音")

        // The next Fn+F5 press resumes from the persisted target.
        await model.cyclePerformanceMode()
        let modes = await session.submittedPerformanceModes()
        XCTAssertEqual(modes, [2, 0])
    }

    @MainActor
    func testSummaryDistinguishesEveryChannelFailure() async {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        let cases: [(ROGACPIBridgeError, String)] = [
            (.daemonUnavailable, "性能 helper 未安装或未启动"),
            (.daemonRejected("cdhash 未列入允许清单"), "helper 拒绝：cdhash 未列入允许清单"),
            (.bridgeUnavailable, "ACPI bridge 未加载"),
            (.incompatibleBridge, "ACPI bridge 不匹配"),
            (.openFailed(Int32(bitPattern: 0xe00002c7)), "需要授权：普通用户无法打开 ACPI bridge")
        ]
        for (error, expected) in cases {
            await session.configurePerformanceCapability(.failure(error))
            await model.refreshPerformanceCapability()
            XCTAssertEqual(model.performanceCapabilitySummary, expected, "unexpected summary for \(error)")
        }
    }

    func testOptionalDeviceProbeNeverSwallowsUncertainACPISessionFailures() {
        XCTAssertEqual(try ROGDeviceControlProbePolicy.optional { 80 }, 80)
        XCTAssertNil(try ROGDeviceControlProbePolicy.optional {
            throw ROGACPIBridgeError.busy
        } as Int?)
        for failure in [ROGACPIBridgeError.timedOut, .connectionInterrupted] {
            XCTAssertThrowsError(try ROGDeviceControlProbePolicy.optional {
                throw failure
            } as Int?) { error in
                XCTAssertEqual(error as? ROGACPIBridgeError, failure)
            }
        }
    }
}
