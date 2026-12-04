import AppKit
import XCTest
@testable import ROGACPIBridgeKit
@testable import ROGHelper

private let observedTemperatures: [[UInt8]] = [
    [55, 62, 66, 70, 74, 78, 78, 78],
    [55, 62, 66, 70, 74, 78, 82, 82],
    [58, 62, 66, 70, 74, 78, 78, 78]
]
private let observedDuties: [[UInt8]] = [
    [1, 9, 18, 27, 36, 60, 60, 60], [1, 10, 19, 28, 37, 65, 65, 65],
    [1, 5, 9, 14, 18, 23, 31, 31], [1, 5, 10, 14, 19, 24, 33, 33],
    [14, 27, 31, 36, 45, 69, 69, 69], [14, 28, 33, 37, 47, 74, 74, 74]
]

private func observedFactory(_ channel: ROGFanChannel = .cpu, mode: ROGFanCurveMode = .balanced,
                             temperatures: [UInt8]? = nil, percentages: [UInt8]? = nil) throws -> ROGFactoryFanCurve {
    let index = mode == .balanced ? 0 : (mode == .silent ? 1 : 2)
    return try ROGFactoryFanCurve(channel: channel, mode: mode,
                                  bytes: (temperatures ?? observedTemperatures[index])
                                    + (percentages ?? observedDuties[index * 2 + Int(channel.rawValue)]),
                                  requestID: 29 + UInt64(channel.rawValue), sampledAt: Date(timeIntervalSince1970: 123))
}

final class FanCurveDraftTests: XCTestCase {
    func testAllSixObservedCurvesGenerateIndependentOfflineDraftsWithoutChangingRawData() throws {
        for mode in ROGFanCurveMode.allCases {
            for channel in ROGFanChannel.allCases {
                let factory = try observedFactory(channel, mode: mode)
                let original = factory.bytes
                let draft = try ROGFanCurveDraft(factory: factory)
                XCTAssertEqual(draft.factory, factory)
                XCTAssertEqual(draft.factory.bytes, original)
                XCTAssertEqual(draft.percentages, factory.percentages)
                XCTAssertFalse(draft.writeEnabled)
                XCTAssertEqual(draft.bytes.count, 16)
                XCTAssertFalse(draft.temperatureChanges.isEmpty)
                XCTAssertTrue(zip(draft.temperatures, draft.temperatures.dropFirst()).allSatisfy({ $0 < $1 }))
                XCTAssertTrue(zip(draft.temperatures, factory.temperatures).allSatisfy({ $0 <= $1 }))
                XCTAssertEqual(draft.temperatures.last, factory.temperatures.last)
            }
        }
        XCTAssertEqual(try ROGFanCurveDraft(factory: observedFactory()).temperatures,
                       [55, 62, 66, 70, 74, 76, 77, 78])
        XCTAssertEqual(try ROGFanCurveDraft(factory: observedFactory(mode: .silent)).temperatures,
                       [55, 62, 66, 70, 74, 78, 81, 82])
    }

    func testStrictlyIncreasingGridRemainsUnchangedAndNoZeroDutyIsInserted() throws {
        let factory = try observedFactory(temperatures: [30, 40, 50, 60, 70, 80, 90, 100])
        let draft = try ROGFanCurveDraft(factory: factory)
        XCTAssertEqual(draft.bytes, factory.bytes)
        XCTAssertTrue(draft.temperatureChanges.isEmpty)
        XCTAssertEqual(draft.percentages.first, 1)
    }

    func testExpansionAtRangeBoundaryNeverWrapsOrMovesAnyPointToHigherTemperature() throws {
        for end: UInt8 in [7, 10, 78, 100] {
            let factory = try observedFactory(temperatures: [UInt8](repeating: end, count: 8))
            let draft = try ROGFanCurveDraft(factory: factory)
            XCTAssertEqual(draft.temperatures, (Int(end) - 7...Int(end)).map(UInt8.init))
        }
        for end: UInt8 in [0, 1, 6] {
            XCTAssertThrowsError(try ROGFanCurveDraft(factory: observedFactory(temperatures: [UInt8](repeating: end, count: 8))))
        }
    }

    func testUnsupportedBaselinesAreRejectedRatherThanSilentlyRepaired() throws {
        for temperatures: [UInt8] in [[55, 62, 61, 70, 74, 78, 78, 78], [30, 40, 50, 60, 70, 80, 90, 101]] {
            XCTAssertThrowsError(try ROGFanCurveDraft(factory: observedFactory(temperatures: temperatures)))
        }
        for duties: [UInt8] in [[1, 9, 8, 27, 36, 60, 60, 60], [UInt8](repeating: 0, count: 8)] {
            XCTAssertThrowsError(try ROGFanCurveDraft(factory: observedFactory(percentages: duties)))
        }
    }

    func testPercentageValidationIsAtomicAndNeverEnablesWriting() throws {
        var draft = try ROGFanCurveDraft(factory: observedFactory())
        let initial = draft
        let invalid = [[], [1, 9], [1, 9, 18, 27, 36, 60, 60, 101],
                       [-1, 9, 18, 27, 36, 60, 60, 60], [1, 9, 18, 27, 36, 70, 60, 60],
                       [0, 9, 18, 27, 36, 60, 60, 60]]
        for values in invalid {
            XCTAssertThrowsError(try draft.updatePercentages(values))
            XCTAssertEqual(draft, initial)
        }
        try draft.updatePercentages([5, 15, 20, 30, 40, 70, 70, 80])
        XCTAssertEqual(draft.percentages, [5, 15, 20, 30, 40, 70, 70, 80])
        XCTAssertEqual(draft.temperatures, initial.temperatures)
        XCTAssertEqual(draft.factory, initial.factory)
        XCTAssertFalse(draft.writeEnabled)
    }

    @MainActor
    func testEditorKeepsChannelsAndInvalidTextSeparateAndResetIsLocal() throws {
        _ = NSApplication.shared
        let controller = FanCurveDraftEditorController(factoryCurves: [
            .cpu: try observedFactory(.cpu), .gpu: try observedFactory(.gpu)
        ])
        XCTAssertEqual(controller.percentageFields.count, 8)
        controller.percentageFields[0].stringValue = "5"
        controller.validateInputs()
        XCTAssertEqual(controller.drafts[.cpu]?.percentages.first, 5)
        XCTAssertEqual(controller.drafts[.gpu]?.percentages.first, 1)
        for invalid in ["", "-1", "1.5", "true", "１", "99999999999999999999999", "101"] {
            controller.percentageFields[0].stringValue = invalid
            controller.validateInputs()
            XCTAssertEqual(controller.drafts[.cpu]?.percentages.first, 5)
            XCTAssertTrue(controller.reviewLabel.stringValue.contains("未接受"))
        }
        controller.channelControl.selectedSegment = 1
        NSApp.sendAction(try XCTUnwrap(controller.channelControl.action), to: controller, from: controller.channelControl)
        XCTAssertEqual(controller.selectedChannel, .gpu)
        controller.percentageFields[0].stringValue = "6"
        controller.validateInputs()
        controller.channelControl.selectedSegment = 0
        NSApp.sendAction(try XCTUnwrap(controller.channelControl.action), to: controller, from: controller.channelControl)
        XCTAssertEqual(controller.percentageFields[0].stringValue, "101")
        XCTAssertTrue(controller.reviewLabel.stringValue.contains("未接受"))
        NSApp.sendAction(try XCTUnwrap(controller.resetButton.action), to: controller, from: controller.resetButton)
        XCTAssertEqual(controller.drafts[.cpu]?.percentages.first, 1)
        XCTAssertEqual(controller.drafts[.gpu]?.percentages.first, 6)
        XCTAssertFalse(controller.applyButton.isEnabled)
        XCTAssertNotNil(controller.applyButton.action)
    }

    @MainActor
    func testInjectedApplyRequiresConfirmationAndKeepsDraftStateSeparateFromSubmission() async throws {
        _ = NSApplication.shared
        var confirmations: [(String, String)] = []
        var submitted: [[ROGFanChannel: ROGFanCurveDraft]] = []
        let context = FanCurveDraftEditorContext(
            canSubmitDrafts: { $0.count == 2 },
            submissionState: { channel in
                channel == .cpu
                    ? .submitted(ROGFanCurveSubmission(
                        request: try! ROGFanCurveWriteRequest(
                            draft: ROGFanCurveDraft(factory: observedFactory(.cpu))),
                        requestID: 700, submittedAt: Date(timeIntervalSince1970: 9)))
                    : .notAttempted
            },
            submitDrafts: { submitted.append($0) },
            confirm: { title, message in
                confirmations.append((title, message))
                return true
            })
        let controller = FanCurveDraftEditorController(
            factoryCurves: [.cpu: try observedFactory(.cpu), .gpu: try observedFactory(.gpu)],
            context: context)
        XCTAssertTrue(controller.applyButton.isEnabled)
        NSApp.sendAction(try XCTUnwrap(controller.applyButton.action), to: controller, from: controller.applyButton)
        for _ in 0..<100 {
            if !submitted.isEmpty { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted[0][.cpu]?.factory.mode, .balanced)
        XCTAssertEqual(confirmations.count, 1)
        let text = try XCTUnwrap(confirmations.first).1
        XCTAssertTrue(text.contains("CPU → GPU"))
        XCTAssertTrue(text.contains("可能只改变一路"))
        XCTAssertTrue(text.contains("不代表曲线已生效"))
        XCTAssertTrue(controller.cpuSubmissionLabel.stringValue.contains("请求 #700"))
        XCTAssertTrue(controller.gpuSubmissionLabel.stringValue.contains("未派发"))
    }

    @MainActor
    func testCancelledConfirmationAndInvalidSnapshotNeverReachInjectedSubmit() async throws {
        _ = NSApplication.shared
        var allowed = true
        var confirmCalls = 0
        var submissions = 0
        let context = FanCurveDraftEditorContext(
            canSubmitDrafts: { _ in allowed },
            submitDrafts: { _ in submissions += 1 },
            confirm: { _, _ in
                confirmCalls += 1
                return false
            })
        let controller = FanCurveDraftEditorController(
            factoryCurves: [.cpu: try observedFactory(.cpu), .gpu: try observedFactory(.gpu)],
            context: context)
        await controller.submitCurrentDrafts()
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertEqual(submissions, 0)
        allowed = false
        controller.refreshFromModel()
        await controller.submitCurrentDrafts()
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertEqual(submissions, 0)
        XCTAssertFalse(controller.applyButton.isEnabled)
    }

    @MainActor
    func testCPUOnlySubmissionRequiresExplicitConfirmationAndNeverIncludesGPU() async throws {
        _ = NSApplication.shared
        var confirmations: [(String, String)] = []
        var submitted: [[ROGFanChannel: ROGFanCurveDraft]] = []
        let context = FanCurveDraftEditorContext(
            canSubmitDrafts: { $0.count == 2 },
            canSubmitCPUDraft: { $0[.cpu] != nil },
            submitCPUDraft: { submitted.append($0) },
            confirm: { title, message in
                confirmations.append((title, message))
                return true
            })
        let controller = FanCurveDraftEditorController(
            factoryCurves: [.cpu: try observedFactory(.cpu), .gpu: try observedFactory(.gpu)],
            context: context)
        XCTAssertTrue(controller.applyCPUButton.isEnabled)
        XCTAssertNotNil(controller.applyCPUButton.action)
        await controller.submitCurrentCPUDraft()
        XCTAssertEqual(submitted.count, 1)
        XCTAssertNotNil(submitted[0][.cpu])
        XCTAssertNotNil(submitted[0][.gpu], "confirmation context keeps both snapshots for invalidation")
        XCTAssertEqual(confirmations.count, 1)
        XCTAssertTrue(confirmations[0].0.contains("仅应用 CPU"))
        XCTAssertTrue(confirmations[0].1.contains("GPU 不会派发"))
        XCTAssertTrue(confirmations[0].1.contains("不代表曲线已生效"))
    }

    @MainActor
    func testCancelledCPUOnlyConfirmationNeverCallsInjectedSubmit() async throws {
        _ = NSApplication.shared
        var submissions = 0
        let context = FanCurveDraftEditorContext(
            canSubmitCPUDraft: { _ in true },
            submitCPUDraft: { _ in submissions += 1 },
            confirm: { _, _ in false })
        let controller = FanCurveDraftEditorController(
            factoryCurves: [.cpu: try observedFactory(.cpu), .gpu: try observedFactory(.gpu)],
            context: context)
        await controller.submitCurrentCPUDraft()
        XCTAssertEqual(submissions, 0)
    }

    @MainActor
    func testGPUOnlySubmissionRequiresExplicitConfirmationAndNeverIncludesCPU() async throws {
        _ = NSApplication.shared
        var confirmations: [(String, String)] = []
        var submitted: [[ROGFanChannel: ROGFanCurveDraft]] = []
        let context = FanCurveDraftEditorContext(
            canSubmitDrafts: { $0.count == 2 },
            canSubmitGPUDraft: { $0[.gpu] != nil },
            submitGPUDraft: { submitted.append($0) },
            confirm: { title, message in
                confirmations.append((title, message))
                return true
            })
        let controller = FanCurveDraftEditorController(
            factoryCurves: [.cpu: try observedFactory(.cpu), .gpu: try observedFactory(.gpu)],
            context: context)
        XCTAssertTrue(controller.applyGPUButton.isEnabled)
        XCTAssertNotNil(controller.applyGPUButton.action)
        await controller.submitCurrentGPUDraft()
        XCTAssertEqual(submitted.count, 1)
        XCTAssertNotNil(submitted[0][.gpu])
        XCTAssertNotNil(submitted[0][.cpu], "confirmation context keeps both snapshots for invalidation")
        XCTAssertEqual(confirmations.count, 1)
        XCTAssertTrue(confirmations[0].0.contains("仅应用 GPU"))
        XCTAssertTrue(confirmations[0].1.contains("CPU 不会派发"))
        XCTAssertTrue(confirmations[0].1.contains("不代表曲线已生效"))
    }

    @MainActor
    func testCancelledGPUOnlyConfirmationNeverCallsInjectedSubmit() async throws {
        _ = NSApplication.shared
        var submissions = 0
        let context = FanCurveDraftEditorContext(
            canSubmitGPUDraft: { _ in true },
            submitGPUDraft: { _ in submissions += 1 },
            confirm: { _, _ in false })
        let controller = FanCurveDraftEditorController(
            factoryCurves: [.cpu: try observedFactory(.cpu), .gpu: try observedFactory(.gpu)],
            context: context)
        await controller.submitCurrentGPUDraft()
        XCTAssertEqual(submissions, 0)
    }

    @MainActor
    func testMissingOrMismatchedChannelCannotReuseOtherFanBaseline() throws {
        _ = NSApplication.shared
        let controller = FanCurveDraftEditorController(factoryCurves: [.cpu: try observedFactory(.gpu)])
        XCTAssertTrue(controller.drafts.isEmpty)
        XCTAssertTrue(controller.percentageFields.isEmpty)
        XCTAssertFalse(controller.resetButton.isEnabled)
    }

    @MainActor
    func testOpeningAndEditingFromMainWindowNeverQueriesOrWritesHardware() async throws {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        let main = MainWindowController(model: model)
        XCTAssertFalse(main.fanDraftButton.isEnabled)
        await session.configureFactoryCurve(.cpu, result: .success(try observedFactory(.cpu)))
        await session.configureFactoryCurve(.gpu, result: .success(try observedFactory(.gpu)))
        await model.refreshFactoryFanCurves()
        XCTAssertTrue(main.fanDraftButton.isEnabled)
        NSApp.sendAction(try XCTUnwrap(main.fanDraftButton.action), to: main, from: main.fanDraftButton)
        let editor = try XCTUnwrap(main.fanDraftEditor)
        defer { editor.close() }
        editor.percentageFields[0].stringValue = "5"
        editor.validateInputs()
        NSApp.sendAction(try XCTUnwrap(main.fanDraftButton.action), to: main, from: main.fanDraftButton)
        XCTAssertTrue(main.fanDraftEditor === editor)
        model.selectFactoryCurveMode(.silent)
        model.notePerformanceSessionBreak("测试休眠")
        XCTAssertFalse(main.fanDraftButton.isEnabled)
        XCTAssertEqual(editor.drafts[.cpu]?.factory.mode, .balanced)
        XCTAssertEqual(editor.drafts[.cpu]?.percentages.first, 5)
        let curves = await session.queriedFactoryCurves()
        let speeds = await session.queriedFans()
        let modes = await session.submittedPerformanceModes()
        XCTAssertEqual(curves.count, 2)
        XCTAssertTrue(speeds.isEmpty)
        XCTAssertTrue(modes.isEmpty)
        XCTAssertNil(model.lastSubmittedMode)
    }

    @MainActor
    func testMainWindowEditorUsesModelSnapshotGateWithoutOpeningHardware() async throws {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(
            .success(ROGACPIBridgeCapability(rawValue: 0x10003, requestID: 1)),
            canWrite: true, canWriteFanCurves: true)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refresh()
        for channel in ROGFanChannel.allCases {
            await session.configureFactoryCurve(channel, result: .success(try observedFactory(channel)))
        }
        await model.refreshFactoryFanCurves()
        let main = MainWindowController(model: model)
        NSApp.sendAction(try XCTUnwrap(main.fanDraftButton.action),
                         to: main, from: main.fanDraftButton)
        let editor = try XCTUnwrap(main.fanDraftEditor)
        defer { editor.close() }

        XCTAssertTrue(editor.applyButton.isEnabled)
        let curveWritesBeforeBreak = await session.attemptedFanCurveWrites()
        let modeWritesBeforeBreak = await session.attemptedPerformanceModes()
        XCTAssertTrue(curveWritesBeforeBreak.isEmpty)
        XCTAssertTrue(modeWritesBeforeBreak.isEmpty)

        model.notePerformanceSessionBreak("测试快照失效")
        editor.refreshFromModel()
        XCTAssertFalse(editor.applyButton.isEnabled)
        XCTAssertTrue(editor.applyButton.toolTip?.contains("未授权") == true
            || editor.applyButton.toolTip?.contains("尚未") == true
            || editor.applyButton.toolTip?.contains("需要") == true)
        let curveWritesAfterBreak = await session.attemptedFanCurveWrites()
        XCTAssertTrue(curveWritesAfterBreak.isEmpty)
    }

    @MainActor
    func testDraftEditorFixtureSnapshots() throws {
        _ = NSApplication.shared
        let context = FanCurveDraftEditorContext(
            canSubmitDrafts: { _ in true },
            submissionState: { channel in
                if channel == .gpu { return .uncertain("固件通道返回超时") }
                return .submitted(ROGFanCurveSubmission(
                    request: try! ROGFanCurveWriteRequest(
                        draft: ROGFanCurveDraft(factory: observedFactory(.cpu))),
                    requestID: 701, submittedAt: Date(timeIntervalSince1970: 9)))
            },
            currentMessage: { "风扇曲线请求停止：测试错误；可能部分改变，不重试、不自动回滚。" },
            submitDrafts: { _ in })
        let controller = FanCurveDraftEditorController(
            factoryCurves: [.cpu: try observedFactory(.cpu), .gpu: try observedFactory(.gpu)],
            context: context)
        guard let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let window = try XCTUnwrap(controller.window)
        window.appearance = NSAppearance(named: .aqua)
        for width in [620, 720] {
            for state in ["ready", "failed"] {
                window.setContentSize(NSSize(width: width, height: 960))
                controller.percentageFields[0].stringValue = state == "failed" ? "-1" : "5"
                controller.validateInputs()
                controller.refreshFromModel()
                XCTAssertEqual(controller.applyButton.isEnabled, state == "ready")
                let view = try XCTUnwrap(window.contentView)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: directory).appendingPathComponent("fan-draft-\(width)-\(state).png"))
            }
        }
    }
}
