import Foundation
import XCTest
@testable import ROGHelper

final class ShortcutMonitorTests: XCTestCase {
    func testDecodesReportWithIncludedReportID() throws {
        let date = Date(timeIntervalSince1970: 123)
        let event = try XCTUnwrap(ROGShortcutEventDecoder.decode(
            reportID: 0x5a, bytes: [0x5a, 0x6b, 0, 0, 0, 0], at: date))
        XCTAssertEqual(event.reportID, 0x5a)
        XCTAssertEqual(event.code, 0x6b)
        XCTAssertEqual(event.report, [0x5a, 0x6b, 0, 0, 0, 0])
        XCTAssertEqual(event.receivedAt, date)
        XCTAssertTrue(event.summary.contains("0x6B（107）"))
    }

    func testDecodesReportWhoseIDIsProvidedSeparately() throws {
        let event = try XCTUnwrap(ROGShortcutEventDecoder.decode(
            reportID: 0x5a, bytes: [0xc4, 0, 0, 0, 0]))
        XCTAssertEqual(event.code, 196)
        XCTAssertEqual(event.report, [0x5a, 0xc4, 0, 0, 0, 0])
    }

    func testIgnoresReleaseNoiseAndUnrelatedReports() {
        XCTAssertNil(ROGShortcutEventDecoder.decode(reportID: 0x5a, bytes: [0x5a, 0]))
        XCTAssertNil(ROGShortcutEventDecoder.decode(reportID: 0x5a, bytes: [0x5a, 236]))
        XCTAssertNil(ROGShortcutEventDecoder.decode(reportID: 0x5d, bytes: [0x5d, 0x6b]))
        XCTAssertNil(ROGShortcutEventDecoder.decode(reportID: 0, bytes: [0x6b, 0, 0, 0, 0]))
        XCTAssertNil(ROGShortcutEventDecoder.decode(reportID: 0x5a, bytes: []))
    }

    @MainActor
    func testModelKeepsBoundedEventHistoryAndLabelsMappings() async {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        model.setShortcutMonitoring(true)
        for code in 1...25 {
            model.recordShortcutEvent(ROGShortcutEvent(
                reportID: 0x5a, code: UInt8(code), report: [0x5a, UInt8(code)], receivedAt: Date()))
        }
        model.recordShortcutEvent(ROGShortcutEvent(
            reportID: 0x5a, code: 107, report: [0x5a, 107, 0, 0, 0, 0], receivedAt: Date()))
        XCTAssertEqual(model.shortcutEvents.count, 20)
        XCTAssertEqual(model.shortcutMonitorSummary, "HID 回退")
        XCTAssertTrue(model.latestShortcutSummary.contains("参考映射：Fn + F10 / 触控板"))
        let writes = await session.writtenLevels()
        XCTAssertTrue(writes.isEmpty, "Input monitoring must not perform HID writes")
    }

    func testProfileUsesDedicatedReadOnlyInputInterface() {
        guard case let .hidInputReports(usagePage, usage, reportID) = GA503QRProfile.profile.backends.shortcuts else {
            return XCTFail("Expected HID input-report shortcut backend")
        }
        XCTAssertEqual(usagePage, 0xff31)
        XCTAssertEqual(usage, 0x76)
        XCTAssertEqual(reportID, 0x5a)
    }

    func testProfileDeclaresShortcutActionsAndBoundaries() {
        let actions = GA503QRProfile.profile.capabilities.shortcuts.actions
        XCTAssertEqual(actions[196], .adjustBrightness(delta: 1))
        XCTAssertEqual(actions[197], .adjustBrightness(delta: -1))
        XCTAssertEqual(actions[174], .cyclePerformanceMode,
                       "Performance mode remains read-only until its ACPI write path is verified")
        XCTAssertEqual(actions[107], .toggleTouchpad,
                       "Touchpad remains read-only until its toggle path is verified")
        XCTAssertEqual(actions[179], .customFnF4)
        XCTAssertEqual(actions[56], .customRog)
        XCTAssertEqual(actions[16], .adjustDisplayBrightness(delta: -1),
                       "Display brightness is observed but has no verified macOS write path")
        XCTAssertEqual(actions[32], .adjustDisplayBrightness(delta: 1))
        XCTAssertEqual(actions[108], .sleep)
        XCTAssertEqual(actions[124], .toggleMicrophoneMute)
        XCTAssertEqual(actions[136], .toggleAirplane)
    }

    func testProfileIncludesAllObservedShortcutMappings() {
        let names = GA503QRProfile.profile.capabilities.shortcuts.eventNames
        XCTAssertEqual(names[16], "Fn + F7 / 屏幕亮度降低")
        XCTAssertEqual(names[32], "Fn + F8 / 屏幕亮度增加")
        XCTAssertEqual(names[108], "Fn + F11 / 休眠")
        XCTAssertEqual(names[124], "关闭麦克风按键")
        XCTAssertEqual(names[136], "Fn + F12 / 飞行模式")
        XCTAssertFalse(names.values.contains { $0.contains("F6") },
                       "Fn + F6 has no input report on this device")
    }

    @MainActor
    func testVerifiedBrightnessEventsAdjustLastWrittenLevel() async {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refresh()
        await model.setBrightness(2)
        await model.handleShortcutEvent(ROGShortcutEvent(
            reportID: 0x5a, code: 197, report: [0x5a, 197], receivedAt: Date()))
        await model.handleShortcutEvent(ROGShortcutEvent(
            reportID: 0x5a, code: 196, report: [0x5a, 196], receivedAt: Date()))
        XCTAssertEqual(model.lastWrittenBrightness, 2)
        let writes = await session.writtenLevels()
        XCTAssertEqual(writes, [2, 1, 2])
    }

    @MainActor
    func testVerifiedNonBrightnessEventsRemainReadOnly() async {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refresh()
        await model.setBrightness(2)
        for code in [16, 32, 56, 107, 108, 124, 136, 174, 179] {
            await model.handleShortcutEvent(ROGShortcutEvent(
                reportID: 0x5a, code: UInt8(code), report: [0x5a, UInt8(code)], receivedAt: Date()))
        }
        XCTAssertEqual(model.lastWrittenBrightness, 2)
        let writes = await session.writtenLevels()
        XCTAssertEqual(writes, [2])
    }
}
