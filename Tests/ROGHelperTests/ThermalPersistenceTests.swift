import AppKit
import Foundation
import ROGACPIBridgeKit
import ROGBridgeProtocol
import XCTest
@testable import ROGHelper

@MainActor
final class ThermalPersistenceTests: XCTestCase {
    private func defaults() -> (UserDefaults, String) {
        let suite = "ROGHelperTests.ThermalPersistence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (defaults, suite)
    }

    private func factories(mode: ROGFanCurveMode, requestID: UInt64 = 100)
        throws -> [ROGFanChannel: ROGFactoryFanCurve] {
        try Dictionary(uniqueKeysWithValues: ROGFanChannel.allCases.map { channel in
            (channel, try ROGFactoryFanCurve(
                channel: channel, mode: mode,
                bytes: [55, 62, 66, 70, 74, 78, 78, 78]
                    + [1, 9, 18, 27, 36, 60, 60, 60],
                requestID: requestID + UInt64(channel.rawValue), sampledAt: Date()))
        })
    }

    private func drafts(mode: ROGFanCurveMode) throws -> [ROGFanChannel: ROGFanCurveDraft] {
        try factories(mode: mode).mapValues { factory in
            var draft = try ROGFanCurveDraft(factory: factory)
            try draft.updatePercentages([5, 15, 25, 35, 45, 70, 80, 90])
            return draft
        }
    }

    private func saveCurve(_ mode: PerformanceMode, in store: ThermalPreferenceStore) throws {
        let curveMode = ROGFanCurveMode(rawValue: UInt32(mode.rawValue))!
        let data = try ROGFanCurveDraftDocument(drafts: try drafts(mode: curveMode)).encoded()
        try store.setFanCurveData(data, for: mode)
    }

    private func configureCurves(_ mode: ROGFanCurveMode,
                                 on session: FakeHardwareSession) async throws {
        for (channel, factory) in try factories(mode: mode) {
            await session.configureFactoryCurve(channel, result: .success(factory))
        }
    }

    private func authorizedSession() async -> FakeHardwareSession {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(
            .success(.init(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 1)),
            canWrite: true, canWriteFanCurves: true)
        return session
    }

    func testPreferenceStoreDefaultsToBalancedAndPersistsModeAndCurve() throws {
        let (defaults, _) = defaults()
        let store = ThermalPreferenceStore(defaults: defaults)
        XCTAssertEqual(store.targetMode, .balanced)

        store.setTargetMode(.turbo)
        try saveCurve(.turbo, in: store)

        let reloaded = ThermalPreferenceStore(defaults: defaults)
        XCTAssertEqual(reloaded.targetMode, .turbo)
        let curve = try ROGFanCurveDraftDocument(data: XCTUnwrap(reloaded.fanCurveData(for: .turbo)))
        XCTAssertEqual(curve.curveMode, .turbo)
    }

    func testWindowSelectionShowsBalancedDefaultOrSavedTarget() {
        let defaultModel = ROGAppModel(profile: GA503QRProfile.profile,
                                       session: FakeHardwareSession())
        let defaultWindow = MainWindowController(model: defaultModel)
        XCTAssertEqual(defaultWindow.performanceControl.selectedSegment, 1)

        let (defaults, _) = defaults()
        let store = ThermalPreferenceStore(defaults: defaults)
        store.setTargetMode(.turbo)
        let savedModel = ROGAppModel(profile: GA503QRProfile.profile,
                                     session: FakeHardwareSession(),
                                     thermalPreferenceStore: store)
        let savedWindow = MainWindowController(model: savedModel)
        XCTAssertEqual(savedWindow.performanceControl.selectedSegment, 2)
    }

    func testFirstLaunchRestoresBalancedExactlyOnce() async {
        let (defaults, _) = defaults()
        let store = ThermalPreferenceStore(defaults: defaults)
        let session = await authorizedSession()
        let model = ROGAppModel(
            profile: GA503QRProfile.profile, session: session,
            thermalPreferenceStore: store, automaticThermalRestoreEnabled: true)

        await model.refresh()
        let firstAttempts = await session.attemptedPerformanceModes()
        XCTAssertEqual(firstAttempts, [UInt32(PerformanceMode.balanced.rawValue)])
        XCTAssertEqual(store.targetMode, .balanced)
        XCTAssertEqual(model.thermalProfileRestoreState, .complete)

        await model.restorePersistedThermalProfileIfNeeded()
        let repeatedAttempts = await session.attemptedPerformanceModes()
        XCTAssertEqual(repeatedAttempts, [UInt32(PerformanceMode.balanced.rawValue)])
    }

    func testSavedModeAndCurvesRestoreInModeThenCPUAndGPUOrder() async throws {
        let (defaults, _) = defaults()
        let store = ThermalPreferenceStore(defaults: defaults)
        store.setTargetMode(.turbo)
        try saveCurve(.turbo, in: store)
        let session = await authorizedSession()
        try await configureCurves(.turbo, on: session)
        let model = ROGAppModel(
            profile: GA503QRProfile.profile, session: session,
            thermalPreferenceStore: store, automaticThermalRestoreEnabled: true)

        await model.refresh()

        let modes = await session.attemptedPerformanceModes()
        XCTAssertEqual(modes, [UInt32(PerformanceMode.turbo.rawValue)])
        let queries = await session.queriedFactoryCurves()
        XCTAssertEqual(queries.map(\.0), [.cpu, .gpu])
        XCTAssertEqual(queries.map(\.1), [.turbo, .turbo])
        let writes = await session.attemptedFanCurveWrites()
        XCTAssertEqual(writes.map(\.channel), [.cpu, .gpu])
        XCTAssertEqual(writes.map(\.sourceMode), [.turbo, .turbo])
        XCTAssertEqual(model.thermalProfileRestoreState, .complete)
    }

    func testSuccessfulPairIsPersistedAndReplayedByTheNextLaunch() async throws {
        let (defaults, _) = defaults()
        let store = ThermalPreferenceStore(defaults: defaults)
        let session = await authorizedSession()
        let curveFactories = try factories(mode: .balanced)
        for (channel, factory) in curveFactories {
            await session.configureFactoryCurve(channel, result: .success(factory))
        }
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                thermalPreferenceStore: store)
        await model.refresh()
        await model.refreshFactoryFanCurves()
        let curveDrafts = try curveFactories.mapValues { factory in
            var draft = try ROGFanCurveDraft(factory: factory)
            try draft.updatePercentages([5, 15, 25, 35, 45, 70, 80, 90])
            return draft
        }

        let submitted = await model.submitFanCurveDrafts(curveDrafts)
        XCTAssertTrue(submitted)
        let saved = try XCTUnwrap(store.fanCurveData(for: .balanced))
        let document = try ROGFanCurveDraftDocument(data: saved)
        XCTAssertEqual(document.curveMode, .balanced)

        let nextSession = await authorizedSession()
        try await configureCurves(.balanced, on: nextSession)
        let nextModel = ROGAppModel(
            profile: GA503QRProfile.profile, session: nextSession,
            thermalPreferenceStore: store, automaticThermalRestoreEnabled: true)
        await nextModel.refresh()

        let modes = await nextSession.attemptedPerformanceModes()
        let writes = await nextSession.attemptedFanCurveWrites()
        XCTAssertEqual(modes, [UInt32(PerformanceMode.balanced.rawValue)])
        XCTAssertEqual(writes.map(\.channel), [.cpu, .gpu])
        XCTAssertEqual(nextModel.thermalProfileRestoreState, .complete)
    }

    func testModeFailureSkipsSavedCurves() async throws {
        let (defaults, _) = defaults()
        let store = ThermalPreferenceStore(defaults: defaults)
        store.setTargetMode(.silent)
        try saveCurve(.silent, in: store)
        let session = await authorizedSession()
        await session.configurePerformanceWrite(.failure(ROGACPIBridgeError.busy))
        let model = ROGAppModel(
            profile: GA503QRProfile.profile, session: session,
            thermalPreferenceStore: store, automaticThermalRestoreEnabled: true)

        await model.refresh()

        let modes = await session.attemptedPerformanceModes()
        XCTAssertEqual(modes, [UInt32(PerformanceMode.silent.rawValue)])
        let queries = await session.queriedFactoryCurves()
        let writes = await session.attemptedFanCurveWrites()
        XCTAssertTrue(queries.isEmpty)
        XCTAssertTrue(writes.isEmpty)
        guard case .blocked = model.thermalProfileRestoreState else {
            return XCTFail("mode failure must block curve restore")
        }
    }

    func testCorruptSavedCurveDoesNotDispatchAnyCurveWrite() async {
        let (defaults, _) = defaults()
        defaults.set(Data("not-json".utf8), forKey: "thermal.fanCurve.v1.0")
        let store = ThermalPreferenceStore(defaults: defaults)
        let session = await authorizedSession()
        let model = ROGAppModel(
            profile: GA503QRProfile.profile, session: session,
            thermalPreferenceStore: store, automaticThermalRestoreEnabled: true)

        await model.refresh()

        let modes = await session.attemptedPerformanceModes()
        let writes = await session.attemptedFanCurveWrites()
        XCTAssertEqual(modes, [UInt32(PerformanceMode.balanced.rawValue)])
        XCTAssertTrue(writes.isEmpty)
        guard case .blocked = model.thermalProfileRestoreState else {
            return XCTFail("corrupt curve must block restore")
        }
    }

    func testUnreadableWriteAuditBlocksAutomaticRestore() async throws {
        let (defaults, _) = defaults()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rog-auto-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let auditURL = directory.appendingPathComponent("audit.json")
        try Data("not-json".utf8).write(to: auditURL)

        let store = ThermalPreferenceStore(defaults: defaults)
        let session = await authorizedSession()
        let model = ROGAppModel(
            profile: GA503QRProfile.profile, session: session,
            fanWriteAudit: ROGFanWriteAuditStore(fileURL: auditURL),
            thermalPreferenceStore: store, automaticThermalRestoreEnabled: true)

        await model.refresh()

        let modes = await session.attemptedPerformanceModes()
        XCTAssertTrue(modes.isEmpty)
        guard case .blocked = model.thermalProfileRestoreState else {
            return XCTFail("unreadable audit must block automatic restore")
        }
    }

    func testWakeRearmsOneRestoreAfterSessionBreak() async {
        let (defaults, _) = defaults()
        let store = ThermalPreferenceStore(defaults: defaults)
        let session = await authorizedSession()
        let model = ROGAppModel(
            profile: GA503QRProfile.profile, session: session,
            thermalPreferenceStore: store, automaticThermalRestoreEnabled: true)

        await model.refresh()
        model.notePerformanceSessionBreak("系统唤醒")
        await model.refreshPerformanceCapability()
        await model.restorePersistedThermalProfileIfNeeded()

        let modes = await session.attemptedPerformanceModes()
        XCTAssertEqual(modes, [UInt32(PerformanceMode.balanced.rawValue),
                              UInt32(PerformanceMode.balanced.rawValue)])
    }
}
