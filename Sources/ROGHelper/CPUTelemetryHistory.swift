import Foundation

struct CPUTelemetrySample {
    let date: Date
    let snapshot: CPUTelemetrySnapshot?
}

struct CPUTelemetryHistory {
    static let duration: TimeInterval = 60
    private(set) var samples: [CPUTelemetrySample] = []

    mutating func append(_ snapshot: CPUTelemetrySnapshot?, at date: Date) {
        // Wall clock changes must not draw time backwards. Missing samples stay
        // in the series so outages are represented by gaps after recovery.
        if let previous = samples.last, date < previous.date { samples.removeAll() }
        samples.append(CPUTelemetrySample(date: date, snapshot: snapshot))
        samples.removeAll { date.timeIntervalSince($0.date) > Self.duration }
        if samples.count > 61 { samples.removeFirst(samples.count - 61) }
    }
}
