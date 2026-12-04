import Foundation
import XCTest
@testable import ROGACPIBridgeKit
@testable import ROGHelper

@MainActor
final class FanWriteAuditTests: XCTestCase {
    private func request(_ channel: ROGFanChannel = .gpu) throws -> ROGFanCurveWriteRequest {
        let duties: [UInt8] = channel == .cpu
            ? [1, 9, 18, 27, 36, 60, 60, 60]
            : [1, 10, 19, 28, 37, 65, 65, 65]
        let factory = try ROGFactoryFanCurve(
            channel: channel, mode: .balanced,
            bytes: [55, 62, 66, 70, 74, 78, 78, 78] + duties,
            requestID: 400, sampledAt: Date(timeIntervalSince1970: 10))
        return try ROGFanCurveWriteRequest(draft: ROGFanCurveDraft(factory: factory))
    }

    private func temporaryURL() throws -> (directory: URL, file: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rog-fan-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (directory, directory.appendingPathComponent("audit.json"))
    }

    func testDispatchedIntentSurvivesReloadAndRequiresRestore() throws {
        let urls = try temporaryURL()
        let first = ROGFanWriteAuditStore(fileURL: urls.file)
        try first.beginWrite(try request(), at: Date(timeIntervalSince1970: 100))
        XCTAssertTrue(first.hasUnresolvedWrite)

        let reloaded = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertTrue(reloaded.hasUnresolvedWrite)
        XCTAssertEqual(reloaded.outstanding.map(\.channel), [ROGFanChannel.gpu.rawValue])
        XCTAssertTrue(reloaded.unresolvedSummary?.contains("GPU") == true)
        XCTAssertTrue(reloaded.unresolvedSummary?.contains("切换性能模式") == true)
    }

    func testPairIntentIsPersistedAsOneBatchBeforeDispatch() throws {
        let urls = try temporaryURL()
        let audit = ROGFanWriteAuditStore(fileURL: urls.file)
        let cpu = try request(.cpu)
        let gpu = try request(.gpu)
        try audit.beginWrites([cpu, gpu], at: Date(timeIntervalSince1970: 99))

        XCTAssertEqual(audit.outstanding.map(\.channel), [ROGFanChannel.cpu.rawValue,
                                                         ROGFanChannel.gpu.rawValue])
        let reloaded = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertEqual(reloaded.outstanding.map(\.channel), [ROGFanChannel.cpu.rawValue,
                                                            ROGFanChannel.gpu.rawValue])
        XCTAssertTrue(reloaded.outstanding.allSatisfy { $0.state == .dispatched })

        XCTAssertThrowsError(try audit.beginWrites([cpu, cpu], at: Date()))
    }

    func testSubmissionRemainsUnresolvedAndExplicitRestoreClearsIntentOnlyAfterReceipt() throws {
        let urls = try temporaryURL()
        let audit = ROGFanWriteAuditStore(fileURL: urls.file)
        let request = try request()
        try audit.beginWrite(request, at: Date(timeIntervalSince1970: 100))
        try audit.recordSubmission(ROGFanCurveSubmission(request: request, requestID: 77,
                                                        submittedAt: Date(timeIntervalSince1970: 101)))
        XCTAssertTrue(audit.hasUnresolvedWrite)
        XCTAssertEqual(audit.outstanding.first?.state, .submitted)

        try audit.beginRestore(mode: .balanced, at: Date(timeIntervalSince1970: 102))
        XCTAssertTrue(audit.hasUnresolvedWrite)
        try audit.recordRestoreSubmission(mode: .balanced, at: Date(timeIntervalSince1970: 103))
        XCTAssertFalse(audit.hasUnresolvedWrite)
        XCTAssertEqual(audit.lastRestore?.state, .submitted)

        let reloaded = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertFalse(reloaded.hasUnresolvedWrite)
        XCTAssertEqual(reloaded.lastRestore?.mode, PerformanceMode.balanced.rawValue)
        XCTAssertEqual(reloaded.lastRestore?.detail, "性能模式已提交")
    }

    func testCorruptFileFailsClosedAndCannotBeOverwrittenByNewWrite() throws {
        let urls = try temporaryURL()
        try Data("not-json".utf8).write(to: urls.file)
        let audit = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertNotNil(audit.loadError)
        XCTAssertTrue(audit.hasUnresolvedWrite)
        XCTAssertThrowsError(try audit.beginWrite(try request(), at: Date()))
        XCTAssertTrue(audit.unresolvedSummary?.contains("无法读取") == true)
    }

    func testMalformedKnownShapeFailsClosed() throws {
        let urls = try temporaryURL()
        let data = Data("""
        {"version":1,"outstanding":[{"channel":99,"sourceMode":0,"factoryRequestID":1,
        "requestID":null,"state":"dispatched","updatedAt":0,"detail":null}]}
        """.utf8)
        try data.write(to: urls.file)
        let audit = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertNotNil(audit.loadError)
        XCTAssertTrue(audit.hasUnresolvedWrite)
    }

    func testCorruptFileCanOnlyRecoverThroughBackedUpExplicitRestore() throws {
        let urls = try temporaryURL()
        let original = Data("not-json-private-evidence".utf8)
        try original.write(to: urls.file)
        let audit = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertNotNil(audit.loadError)

        try audit.beginRestore(mode: .balanced,
                               at: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(audit.loadError)
        XCTAssertTrue(audit.hasUnresolvedWrite)
        XCTAssertEqual(audit.lastRestore?.state, .dispatched)

        let backups = try FileManager.default.contentsOfDirectory(
            at: urls.directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(".unreadable-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: backups[0]), original)
        XCTAssertTrue(audit.lastRestore?.detail?.contains("诊断备份") == true)

        try audit.recordRestoreSubmission(mode: .balanced,
                                          at: Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertFalse(audit.hasUnresolvedWrite)
        XCTAssertFalse(ROGFanWriteAuditStore(fileURL: urls.file).hasUnresolvedWrite)
        XCTAssertEqual(try Data(contentsOf: backups[0]), original)
    }

    func testDispatchedRestoreWithoutReceiptRemainsAmbiguousAndSurvivesReload() throws {
        let urls = try temporaryURL()
        let audit = ROGFanWriteAuditStore(fileURL: urls.file)
        try audit.beginWrite(try request(), at: Date(timeIntervalSince1970: 1))
        try audit.beginRestore(mode: .silent, at: Date(timeIntervalSince1970: 2))
        XCTAssertTrue(audit.hasUnresolvedWrite)
        let reloaded = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertTrue(reloaded.hasUnresolvedWrite)
        XCTAssertEqual(reloaded.lastRestore?.state, .dispatched)

        try reloaded.beginRestore(mode: .balanced, at: Date(timeIntervalSince1970: 3))
        XCTAssertTrue(reloaded.hasUnresolvedWrite)
        XCTAssertEqual(reloaded.lastRestore?.mode, PerformanceMode.balanced.rawValue)
        try reloaded.recordRestoreUncertain(mode: .balanced, detail: "测试超时",
                                            at: Date(timeIntervalSince1970: 4))
        XCTAssertTrue(ROGFanWriteAuditStore(fileURL: urls.file).hasUnresolvedWrite)
    }

    func testRestoreDispatchAndUncertainRestoreRemainClosedWithoutCurveIntent() throws {
        let urls = try temporaryURL()
        let audit = ROGFanWriteAuditStore(fileURL: urls.file)
        try audit.beginRestore(mode: .silent, at: Date(timeIntervalSince1970: 1))

        let dispatched = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertTrue(dispatched.hasUnresolvedWrite)
        XCTAssertTrue(dispatched.unresolvedSummary?.contains("结果未知") == true)

        try dispatched.recordRestoreUncertain(mode: .silent, detail: "测试超时",
                                              at: Date(timeIntervalSince1970: 2))
        let uncertain = ROGFanWriteAuditStore(fileURL: urls.file)
        XCTAssertTrue(uncertain.hasUnresolvedWrite)
        XCTAssertTrue(uncertain.unresolvedSummary?.contains("结果不确定") == true)
    }

    func testAutomaticRestoreAllowsSubmittedCurveButBlocksUnfinishedWrites() throws {
        let urls = try temporaryURL()
        let audit = ROGFanWriteAuditStore(fileURL: urls.file)
        let request = try request()
        try audit.beginWrite(request, at: Date(timeIntervalSince1970: 1))
        XCTAssertTrue(audit.blocksAutomaticRestore)

        try audit.recordSubmission(ROGFanCurveSubmission(
            request: request, requestID: 71, submittedAt: Date(timeIntervalSince1970: 2)))
        XCTAssertFalse(audit.blocksAutomaticRestore)

        try audit.beginRestore(mode: .balanced, at: Date(timeIntervalSince1970: 3))
        XCTAssertTrue(audit.blocksAutomaticRestore)
        try audit.recordRestoreSubmission(mode: .balanced, at: Date(timeIntervalSince1970: 4))
        XCTAssertFalse(audit.blocksAutomaticRestore)
    }
}

@MainActor
final class FanWriteGateTests: XCTestCase {
    private func prepared(audit: ROGFanWriteAuditStore) async throws
        -> (FakeHardwareSession, ROGAppModel, [ROGFanChannel: ROGFanCurveDraft]) {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(
            .success(.init(rawValue: 0x10003, requestID: 1)),
            canWrite: true, canWriteFanCurves: true)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                fanWriteAudit: audit)
        await model.refresh()
        var drafts: [ROGFanChannel: ROGFanCurveDraft] = [:]
        for channel in ROGFanChannel.allCases {
            let duties: [UInt8] = channel == .cpu
                ? [1, 9, 18, 27, 36, 60, 60, 60]
                : [1, 10, 19, 28, 37, 65, 65, 65]
            let factory = try ROGFactoryFanCurve(
                channel: channel, mode: .balanced,
                bytes: [55, 62, 66, 70, 74, 78, 78, 78] + duties,
                requestID: 100 + UInt64(channel.rawValue), sampledAt: Date())
            await session.configureFactoryCurve(channel, result: .success(factory))
            drafts[channel] = try ROGFanCurveDraft(factory: factory)
        }
        await model.refreshFactoryFanCurves()
        return (session, model, drafts)
    }

    private func auditFile(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rog-fan-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("audit.json")
    }

    /// Like G-Helper: a custom curve record never locks later writes, and any
    /// mode selection returns to the factory curves and clears the record.
    func testCurveRecordDoesNotLockWritesAndModeSelectionClearsIt() async throws {
        let file = try auditFile("record")
        let firstAudit = ROGFanWriteAuditStore(fileURL: file)
        let (_, first, drafts) = try await prepared(audit: firstAudit)
        await first.submitGPUFanCurveDraft(drafts)
        XCTAssertTrue(firstAudit.hasUnresolvedWrite)

        let (session, model, nextDrafts) = try await prepared(
            audit: ROGFanWriteAuditStore(fileURL: file))
        XCTAssertTrue(model.fanSubmissionStates.isEmpty)
        XCTAssertTrue(model.canSubmitFanCurveDrafts)
        XCTAssertTrue(model.canSubmitPerformanceMode)
        XCTAssertTrue(model.canSubmitGPUFanCurveDraft(nextDrafts))

        await model.submitPerformanceMode(.silent)
        let modes = await session.attemptedPerformanceModes()
        XCTAssertEqual(modes, [UInt32(PerformanceMode.silent.rawValue)])
        XCTAssertFalse(ROGFanWriteAuditStore(fileURL: file).hasUnresolvedWrite)
        XCTAssertTrue(model.canSubmitPerformanceMode)
    }

    func testAuditPersistenceFailurePreventsAnyFanDispatch() async throws {
        let invalidURL = URL(fileURLWithPath: "/dev/null/rog-fan-audit.json")
        let audit = ROGFanWriteAuditStore(fileURL: invalidURL)
        let (session, model, drafts) = try await prepared(audit: audit)

        await model.submitFanCurveDrafts(drafts)

        let attempts = await session.attemptedFanCurveWrites()
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertTrue(model.errorMessage?.contains("未发送") == true)
    }

    /// A lost reply stops the current helper session, but the persisted record
    /// does not lock the next session.
    func testInterruptedWriteStopsSessionButNotNextLaunch() async throws {
        for operation in ["pair", "mode"] {
            let file = try auditFile(operation)
            let audit = ROGFanWriteAuditStore(fileURL: file)
            let (session, model, drafts) = try await prepared(audit: audit)
            if operation == "pair" {
                await session.configureFanCurveWrite(.cpu, result: .failure(ROGACPIBridgeError.connectionInterrupted))
                await model.submitFanCurveDrafts(drafts)
            } else {
                await session.configurePerformanceWrite(.failure(ROGACPIBridgeError.connectionInterrupted))
                await model.submitPerformanceMode(.balanced)
            }
            XCTAssertEqual(model.acpiSessionStopReason, .connectionInterrupted)
            XCTAssertFalse(model.canSubmitPerformanceMode, "same session must not follow a lost reply")
            let reloaded = ROGFanWriteAuditStore(fileURL: file)
            XCTAssertTrue(reloaded.hasUnresolvedWrite)
            if operation == "pair" {
                XCTAssertEqual(reloaded.outstanding.first { $0.fanChannel == .cpu }?.state, .uncertain)
                XCTAssertEqual(reloaded.outstanding.first { $0.fanChannel == .gpu }?.state, .dispatched)
                let attempts = await session.attemptedFanCurveWrites()
                XCTAssertEqual(attempts.map(\.channel), [.cpu])
            } else {
                XCTAssertEqual(reloaded.lastRestore?.state, .uncertain)
            }
            let (nextSession, nextModel, _) = try await prepared(audit: reloaded)
            XCTAssertTrue(nextModel.canSubmitPerformanceMode)
            XCTAssertTrue(nextModel.canSubmitFanCurveDrafts)
            await nextModel.submitPerformanceMode(.turbo)
            let modes = await nextSession.attemptedPerformanceModes()
            XCTAssertEqual(modes, [UInt32(PerformanceMode.turbo.rawValue)])
            XCTAssertFalse(ROGFanWriteAuditStore(fileURL: file).hasUnresolvedWrite)
        }
    }

    func testCorruptAuditIsBackedUpByModeSelection() async throws {
        let file = try auditFile("corrupt")
        try Data("not-json".utf8).write(to: file)
        let (session, model, _) = try await prepared(audit: ROGFanWriteAuditStore(fileURL: file))
        XCTAssertTrue(model.canSubmitPerformanceMode)
        await model.submitPerformanceMode(.balanced)
        let attempts = await session.attemptedPerformanceModes()
        XCTAssertEqual(attempts, [UInt32(PerformanceMode.balanced.rawValue)])
        XCTAssertFalse(ROGFanWriteAuditStore(fileURL: file).hasUnresolvedWrite)
        let backups = try FileManager.default.contentsOfDirectory(
            at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(".unreadable-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: backups[0]), Data("not-json".utf8))
    }

    func testSleepDuringModeRequestKeepsDispatchedRecord() async throws {
        let file = try auditFile("sleep")
        let (session, model, _) = try await prepared(audit: ROGFanWriteAuditStore(fileURL: file))
        await session.configurePerformanceWrite(
            .success(.init(requestID: 900, mode: 0, firmwareValue: 1, submittedAt: Date())),
            delay: 100_000_000)
        let request = Task { await model.submitPerformanceMode(.balanced) }
        for _ in 0..<100 {
            if !(await session.attemptedPerformanceModes()).isEmpty { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        model.notePerformanceSessionBreak("测试休眠")
        _ = await request.value
        XCTAssertEqual(ROGFanWriteAuditStore(fileURL: file).lastRestore?.state, .dispatched)
        XCTAssertNil(model.lastSubmittedMode)
    }
}
