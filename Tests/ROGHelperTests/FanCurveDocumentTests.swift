import AppKit
import XCTest
@testable import ROGACPIBridgeKit
@testable import ROGHelper

private func documentFactories(mode: ROGFanCurveMode = .balanced, requestID: UInt64 = 10)
    throws -> [ROGFanChannel: ROGFactoryFanCurve] {
    try Dictionary(uniqueKeysWithValues: ROGFanChannel.allCases.map { channel in
        (channel, try ROGFactoryFanCurve(channel: channel, mode: mode,
            bytes: [55, 62, 66, 70, 74, 78, 78, 78] + [1, 9, 18, 27, 36, 60, 60, 60],
            requestID: requestID + UInt64(channel.rawValue), sampledAt: Date()))
    })
}

private func documentDrafts(mode: ROGFanCurveMode = .balanced) throws -> [ROGFanChannel: ROGFanCurveDraft] {
    try documentFactories(mode: mode).mapValues { factory in
        var draft = try ROGFanCurveDraft(factory: factory)
        try draft.updatePercentages([5, 15, 25, 35, 45, 70, 80, 90])
        return draft
    }
}

final class FanCurveDocumentTests: XCTestCase {
    func testRoundTripAllModesRebasesOnlyOntoNewIdentityAndNeverAuthorizes() throws {
        for mode in ROGFanCurveMode.allCases {
            let drafts = try documentDrafts(mode: mode)
            let data = try ROGFanCurveDraftDocument(drafts: drafts).encoded()
            let json = try XCTUnwrap(String(data: data, encoding: .utf8))
            for excluded in ["requestID", "sampledAt", "authorized", "writeEnabled", "submitted", "calibration"] {
                XCTAssertFalse(json.contains(excluded))
            }
            let factories = try documentFactories(mode: mode, requestID: 900)
            let rebased = try ROGFanCurveDraftDocument(data: data).rebasedDrafts(factoryCurves: factories)
            for channel in ROGFanChannel.allCases {
                XCTAssertEqual(rebased[channel]?.factory, factories[channel])
                XCTAssertEqual(rebased[channel]?.bytes, drafts[channel]?.bytes)
                XCTAssertFalse(try XCTUnwrap(rebased[channel]).writeEnabled)
                XCTAssertNotEqual(rebased[channel]?.factory.requestID, drafts[channel]?.factory.requestID)
            }
        }
    }

    private func changed(_ change: (inout [String: Any]) -> Void) throws -> Data {
        let data = try ROGFanCurveDraftDocument(drafts: documentDrafts()).encoded()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        change(&json)
        return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    func testRejectsUnsupportedShapeIdentityAndExtraAuthorityFields() throws {
        let changes: [(inout [String: Any]) -> Void] = [
            { $0["format"] = "other" }, { $0["version"] = 2 }, { $0["version"] = true },
            { $0["profile"] = "other-model" }, { $0["mode"] = 3 }, { $0["mode"] = -1 },
            { $0["authorized"] = true }, { $0.removeValue(forKey: "mode") },
            { $0["curves"] = [] },
            { json in
                var curves = json["curves"] as! [[String: Any]]
                curves[1] = curves[0]
                json["curves"] = curves
            },
            { json in
                var curves = json["curves"] as! [[String: Any]]
                curves[0]["requestID"] = 100
                json["curves"] = curves
            }
        ]
        for change in changes {
            XCTAssertThrowsError(try ROGFanCurveDraftDocument(data: changed(change)))
        }
        for data in [Data(), Data("null".utf8), Data("[1]".utf8), Data("{".utf8),
                     Data(repeating: 32, count: ROGFanCurveDraftDocument.maximumBytes + 1)] {
            XCTAssertThrowsError(try ROGFanCurveDraftDocument(data: data))
        }
    }

    func testRejectsMalformedArraysNumbersAndBypassedDraftConstraints() throws {
        for value: Any in [true, -1, 256, "5", NSNull(), 1.5] {
            let data = try changed { json in
                var curves = json["curves"] as! [[String: Any]]
                curves[1]["percentages"] = [value, 15, 25, 35, 45, 70, 80, 90]
                json["curves"] = curves
            }
            XCTAssertThrowsError(try ROGFanCurveDraftDocument(data: data))
        }
        for (key, value): (String, Any) in [
            ("percentages", [5, 15]), ("percentages", [0, 15, 25, 35, 45, 70, 80, 90]),
            ("percentages", [5, 15, 25, 35, 45, 90, 80, 90]),
            ("percentages", [5, 15, 25, 35, 45, 70, 80, 101]),
            ("temperatures", [55, 62, 66, 70, 74, 78, 78, 78]),
            ("factoryBytes", [0, 1]), ("channel", 2)
        ] {
            XCTAssertThrowsError(try ROGFanCurveDraftDocument(data: changed { json in
                var curves = json["curves"] as! [[String: Any]]
                curves[1][key] = value
                json["curves"] = curves
            }))
        }
        // Literal floating JSON is not an integer, even when numerically whole.
        let original = try ROGFanCurveDraftDocument(drafts: documentDrafts()).encoded()
        for value in ["1.5", "1.0", "1e0", "true", "18446744073709551615"] {
            let floating = try XCTUnwrap(String(data: original, encoding: .utf8))
                .replacingOccurrences(of: "\"version\" : 1", with: "\"version\" : \(value)")
            XCTAssertThrowsError(try ROGFanCurveDraftDocument(data: Data(floating.utf8)), value)
        }
    }

    func testChangedModeFactoryGridAndMissingChannelCannotBeSilentlyMigrated() throws {
        let document = try ROGFanCurveDraftDocument(drafts: documentDrafts())
        XCTAssertThrowsError(try document.rebasedDrafts(factoryCurves: documentFactories(mode: .silent)))
        var factories = try documentFactories()
        factories.removeValue(forKey: .gpu)
        XCTAssertThrowsError(try document.rebasedDrafts(factoryCurves: factories))
        factories = try documentFactories()
        let old = try XCTUnwrap(factories[.gpu])
        var bytes = old.bytes
        bytes[0] += 1
        factories[.gpu] = try ROGFactoryFanCurve(channel: .gpu, mode: .balanced,
                                               bytes: bytes, requestID: 99, sampledAt: Date())
        XCTAssertThrowsError(try document.rebasedDrafts(factoryCurves: factories))
    }

    func testLocalFileRoundTripAndReadBounds() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("draft.json")
        let data = try ROGFanCurveDraftDocument(drafts: documentDrafts()).encoded()
        try FanCurveDraftFile.write(data, to: url)
        XCTAssertEqual(try FanCurveDraftFile.read(from: url), data)
        XCTAssertThrowsError(try FanCurveDraftFile.read(from: directory))
        try Data(repeating: 32, count: ROGFanCurveDraftDocument.maximumBytes + 1).write(to: url)
        XCTAssertThrowsError(try FanCurveDraftFile.read(from: url))
        XCTAssertThrowsError(try FanCurveDraftFile.write(Data("{}".utf8), to: url))
        XCTAssertEqual(try Data(contentsOf: url).count, ROGFanCurveDraftDocument.maximumBytes + 1)
    }

    @MainActor
    func testImportIsAtomicAndPreservesInvalidTextOnFailure() throws {
        _ = NSApplication.shared
        let controller = FanCurveDraftEditorController(factoryCurves: try documentFactories())
        controller.percentageFields[0].stringValue = "invalid"
        controller.validateInputs()
        controller.refreshFromModel()
        let before = controller.drafts
        let data = try changed { json in
            var curves = json["curves"] as! [[String: Any]]
            curves[1]["percentages"] = [0, 15, 25, 35, 45, 70, 80, 90]
            json["curves"] = curves
        }
        XCTAssertThrowsError(try controller.importDraftData(data))
        XCTAssertEqual(controller.drafts, before)
        XCTAssertEqual(controller.percentageFields[0].stringValue, "invalid")
        XCTAssertFalse(controller.saveDraftButton.isEnabled)
        XCTAssertThrowsError(try controller.exportDraftData())
        XCTAssertFalse(controller.chartView.inputIsValid)
        XCTAssertEqual(controller.chartView.draft, before[.cpu])
        try controller.importDraftData(ROGFanCurveDraftDocument(drafts: documentDrafts()).encoded())
        XCTAssertEqual(controller.percentageFields[0].stringValue, "5")
        XCTAssertTrue(controller.chartView.inputIsValid)
        XCTAssertEqual(controller.chartView.draft?.percentages.last, 90)
        XCTAssertTrue(controller.saveDraftButton.isEnabled)
        XCTAssertTrue(controller.fileMessageLabel.stringValue.contains("未写入硬件"))
    }

    @MainActor
    func testImportedFileCannotReopenStaleAuthorizationOrSubmitWithoutConfirmation() async throws {
        _ = NSApplication.shared
        var allowed = false
        var confirmations = 0
        var submits = 0
        let context = FanCurveDraftEditorContext(
            canSubmitDrafts: { _ in allowed },
            submitDrafts: { _ in submits += 1 },
            confirm: { _, _ in confirmations += 1; return false })
        let controller = FanCurveDraftEditorController(factoryCurves: try documentFactories(), context: context)
        let data = try ROGFanCurveDraftDocument(drafts: documentDrafts()).encoded()
        try controller.importDraftData(data)
        XCTAssertFalse(controller.applyButton.isEnabled)
        await controller.submitCurrentDrafts()
        XCTAssertEqual(confirmations, 0)
        allowed = true
        controller.refreshFromModel()
        XCTAssertTrue(controller.applyButton.isEnabled)
        await controller.submitCurrentDrafts()
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(submits, 0)
        let exported = try ROGFanCurveDraftDocument(data: controller.exportDraftData())
        XCTAssertEqual(try exported.rebasedDrafts(factoryCurves: documentFactories())[.gpu]?.percentages.last, 90)
    }

    func testDocumentCannotTurnIdentityZeroIntoWriteRequest() throws {
        let document = try ROGFanCurveDraftDocument(drafts: documentDrafts())
        let factories = try documentFactories().mapValues { factory in
            try ROGFactoryFanCurve(channel: factory.channel, mode: factory.mode,
                                   bytes: factory.bytes, requestID: 0, sampledAt: .distantPast)
        }
        let drafts = try document.rebasedDrafts(factoryCurves: factories)
        for draft in drafts.values { XCTAssertThrowsError(try ROGFanCurveWriteRequest(draft: draft)) }
    }

    @MainActor
    func testSubmittingFreezesLocalMutationsAndFileActions() async throws {
        _ = NSApplication.shared
        var controller: FanCurveDraftEditorController!
        var checked = false
        let data = try ROGFanCurveDraftDocument(drafts: documentDrafts()).encoded()
        let context = FanCurveDraftEditorContext(
            canSubmitDrafts: { _ in true },
            submitDrafts: { _ in
                checked = true
                XCTAssertFalse(controller.saveDraftButton.isEnabled)
                XCTAssertFalse(controller.importDraftButton.isEnabled)
                XCTAssertFalse(controller.channelControl.isEnabled)
                XCTAssertFalse(controller.percentageFields[0].isEnabled)
                do { _ = try controller.exportDraftData(); XCTFail("export during submission") }
                catch { }
                do { try controller.importDraftData(data); XCTFail("import during submission") }
                catch { }
            }, confirm: { _, _ in true })
        controller = FanCurveDraftEditorController(factoryCurves: try documentFactories(), context: context)
        await controller.submitCurrentDrafts()
        XCTAssertTrue(checked)
        XCTAssertTrue(controller.saveDraftButton.isEnabled)
    }

    @MainActor
    func testComparisonChartAndFileControlsAtNarrowWidths() throws {
        _ = NSApplication.shared
        let controller = FanCurveDraftEditorController(factoryCurves: try documentFactories())
        try controller.importDraftData(ROGFanCurveDraftDocument(drafts: documentDrafts()).encoded())
        guard let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let window = try XCTUnwrap(controller.window)
        let view = try XCTUnwrap(window.contentView)
        for width in [620, 720] {
            for dark in [false, true] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.setContentSize(NSSize(width: width, height: 1000))
                view.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(controller.chartView.bounds.width, 400)
                XCTAssertLessThanOrEqual(controller.chartView.bounds.width, CGFloat(width))
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("fan-document-\(width)-\(dark ? "dark" : "light").png"))
                let scroll = try XCTUnwrap(view.subviews.first as? NSScrollView)
                let documentView = try XCTUnwrap(scroll.documentView)
                documentView.scroll(NSPoint(x: 0, y: documentView.bounds.maxY))
                view.layoutSubtreeIfNeeded()
                for button in [controller.applyCPUButton, controller.applyGPUButton, controller.applyButton,
                               controller.saveDraftButton, controller.importDraftButton] {
                    let rect = button.convert(button.bounds, to: documentView)
                    XCTAssertGreaterThanOrEqual(rect.minX, 0)
                    XCTAssertLessThanOrEqual(rect.maxX, documentView.bounds.width)
                }
                let bottom = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bottom)
                try XCTUnwrap(bottom.representation(using: .png, properties: [:])).write(
                    to: URL(fileURLWithPath: directory).appendingPathComponent("fan-document-bottom-\(width)-\(dark ? "dark" : "light").png"))
                documentView.scroll(.zero)
            }
        }
        controller.percentageFields[0].stringValue = "101"
        controller.validateInputs()
        controller.refreshFromModel()
        view.layoutSubtreeIfNeeded()
        let invalid = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: invalid)
        try XCTUnwrap(invalid.representation(using: .png, properties: [:])).write(
            to: URL(fileURLWithPath: directory).appendingPathComponent("fan-document-invalid.png"))
    }
}
