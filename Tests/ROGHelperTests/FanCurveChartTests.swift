import AppKit
import ROGACPIBridgeKit
import XCTest
@testable import ROGHelper

final class FanCurveChartTests: XCTestCase {
    private let floor = [1, 9, 18, 27, 36, 60, 60, 60]

    func testMovePushesNeighboursAndKeepsFactoryFloor() {
        let base = [10, 20, 30, 40, 50, 60, 70, 80]
        XCTAssertEqual(FanCurveEditRule.move(base, floor: floor, index: 3, to: 75),
                       [10, 20, 30, 75, 75, 75, 75, 80])
        XCTAssertEqual(FanCurveEditRule.move(base, floor: floor, index: 5, to: 15),
                       [10, 20, 30, 40, 50, 60, 70, 80], "cannot go below the factory point")
        XCTAssertEqual(FanCurveEditRule.move(base, floor: floor, index: 4, to: 36),
                       [10, 20, 30, 36, 36, 60, 70, 80])
        XCTAssertEqual(FanCurveEditRule.move(base, floor: floor, index: 7, to: 140).last, 100)
        XCTAssertEqual(FanCurveEditRule.move(base, floor: floor, index: 9, to: 50), base)
    }

    func testShiftClampsEveryPoint() {
        let base = [10, 20, 30, 40, 50, 60, 70, 80]
        XCTAssertEqual(FanCurveEditRule.shift(base, floor: floor, by: 30), [40, 50, 60, 70, 80, 90, 100, 100])
        XCTAssertEqual(FanCurveEditRule.shift(base, floor: floor, by: -100), floor)
    }

    func testRuleOutputIsAlwaysAcceptedByDraftValidation() throws {
        let factory = try ROGFactoryFanCurve(channel: .cpu, mode: .balanced,
            bytes: [55, 62, 66, 70, 74, 78, 78, 78] + floor.map(UInt8.init),
            requestID: 1, sampledAt: Date())
        var draft = try ROGFanCurveDraft(factory: factory)
        var values = draft.percentages.map(Int.init)
        for step in 0..<200 {
            let index = (step * 5) % 8
            let target = (step * 37) % 120 - 10
            values = step.isMultiple(of: 7)
                ? FanCurveEditRule.shift(values, floor: floor, by: target % 20 - 10)
                : FanCurveEditRule.move(values, floor: floor, index: index, to: target)
            XCTAssertNoThrow(try draft.updatePercentages(values), "step \(step): \(values)")
        }
    }

    @MainActor
    func testChartEditUpdatesFieldsAndDraft() throws {
        _ = NSApplication.shared
        let factories = try Dictionary(uniqueKeysWithValues: ROGFanChannel.allCases.map { channel in
            (channel, try ROGFactoryFanCurve(channel: channel, mode: .balanced,
                bytes: [55, 62, 66, 70, 74, 78, 78, 78] + floor.map(UInt8.init),
                requestID: 10 + UInt64(channel.rawValue), sampledAt: Date()))
        })
        let controller = FanCurveDraftEditorController(factoryCurves: factories)
        let edited = FanCurveEditRule.move(floor, floor: floor, index: 6, to: 85)
        try XCTUnwrap(controller.chartView.onEdit)(edited)
        XCTAssertEqual(controller.percentageFields.map(\.stringValue), edited.map(String.init))
        XCTAssertEqual(controller.drafts[.cpu]?.percentages.map(Int.init), edited)
        XCTAssertEqual(controller.chartView.draft?.percentages.map(Int.init), edited)
        XCTAssertTrue(controller.chartView.inputIsValid)
        XCTAssertEqual(controller.chartView.state.percentages, edited)
        XCTAssertEqual(controller.drafts[.gpu]?.percentages.map(Int.init), floor, "other channel untouched")
    }
}
