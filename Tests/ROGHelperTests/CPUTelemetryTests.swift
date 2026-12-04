import XCTest
@testable import ROGHelper

final class CPUTelemetryTests: XCTestCase {
    func testDriverUnitsAndOptionalLoad() throws {
        let metrics = try CPUTelemetryDecoder.metrics([20, 55, 0, 3000, 4000], byteCount: 20, cores: 2, scalarCount: 1)
        XCTAssertEqual(metrics.temperatureCelsius, 55)
        XCTAssertEqual(metrics.packagePowerWatts, 20)
        XCTAssertEqual(metrics.averageFrequencyGHz, 3.5)
        XCTAssertEqual(metrics.maximumFrequencyGHz, 4)
        XCTAssertNil(metrics.loadPercent, "Missing load must never imply idle")
        XCTAssertEqual(try CPUTelemetryDecoder.load([0.25, 0.75], byteCount: 8, coreCount: 2), 50)
    }

    func testMalformedMetricsAreRejected() {
        let valid: [Float] = [20, 55, 0, 3000, 4000]
        for cores: UInt64 in [0, 129, UInt64.max] {
            XCTAssertThrowsError(try CPUTelemetryDecoder.metrics(valid, byteCount: 20, cores: cores, scalarCount: 1))
        }
        for size in [0, 16, 24] {
            XCTAssertThrowsError(try CPUTelemetryDecoder.metrics(valid, byteCount: size, cores: 2, scalarCount: 1))
        }
        XCTAssertThrowsError(try CPUTelemetryDecoder.metrics(valid, byteCount: 20, cores: 2, scalarCount: 0))
        XCTAssertThrowsError(try CPUTelemetryDecoder.metrics([20, 55, 0], byteCount: 20, cores: 2, scalarCount: 1))
        for (index, number): (Int, Float) in [(0, .nan), (0, -1), (1, .infinity), (1, 200), (3, .nan), (4, -1)] {
            var values = valid
            values[index] = number
            XCTAssertThrowsError(try CPUTelemetryDecoder.metrics(values, byteCount: 20, cores: 2, scalarCount: 1))
        }
    }

    func testMalformedLoadIsNotReportedAsZero() {
        for values: [Float] in [[0], [.nan, 0], [0, .infinity], [-1, 0], [0, 2]] {
            XCTAssertThrowsError(try CPUTelemetryDecoder.load(values, byteCount: 8, coreCount: 2))
        }
        XCTAssertThrowsError(try CPUTelemetryDecoder.load([0, 0], byteCount: 4, coreCount: 2))
        XCTAssertEqual(try CPUTelemetryDecoder.load([0, 0], byteCount: 8, coreCount: 2), 0)
    }

    func testHistoryHandlesRapidSamplesAndClockChanges() {
        var history = CPUTelemetryHistory()
        let date = Date(timeIntervalSince1970: 1000)
        for index in 0..<1000 { history.append(nil, at: date.addingTimeInterval(Double(index) / 1000)) }
        XCTAssertEqual(history.samples.count, 61)
        history.append(nil, at: date.addingTimeInterval(-1))
        XCTAssertEqual(history.samples.count, 1)
    }
}
