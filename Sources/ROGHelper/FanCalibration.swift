import Foundation
import ROGACPIBridgeKit

/// Per-fan maximum RPM, ported from G-Helper `FanSensorControl`
/// (`fan_max_*`, `GetDefaultMax`, `INADEQUATE_MAX`). It only scales the
/// percentage shown next to RPM; no firmware request depends on it.
@MainActor
final class FanMaxStore {
    /// G-Helper's GA503 default is 64 for both fans (×100 RPM).
    static let defaultRPM: UInt32 = 6400
    /// G-Helper keeps a measurement only when 30 < value < 104 (×100 RPM).
    static let acceptedRange: ClosedRange<UInt32> = 3100...10300
    static let inadequateRPM: UInt32 = 10400

    private let defaults: UserDefaults?
    private var stored: [ROGFanChannel: UInt32] = [:]

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        for channel in ROGFanChannel.allCases {
            let value = defaults?.integer(forKey: Self.key(channel)) ?? 0
            if value > 0, value <= Int(Self.inadequateRPM) { stored[channel] = UInt32(value) }
        }
    }

    static var standard: FanMaxStore { FanMaxStore(defaults: .standard) }

    /// True once a calibration or a higher live reading has replaced the default.
    func isMeasured(_ channel: ROGFanChannel) -> Bool { stored[channel] != nil }

    func maximumRPM(_ channel: ROGFanChannel) -> UInt32 { stored[channel] ?? Self.defaultRPM }

    /// Like G-Helper `FormatFan`: rounded share of the maximum, capped at 100.
    func percent(_ reading: ROGFanSpeedReading) -> Int {
        let maximum = Double(maximumRPM(reading.channel))
        return min(100, Int((Double(reading.rpm) / maximum * 100).rounded()))
    }

    /// Like G-Helper `FormatFan`: a plausible higher reading raises the maximum.
    func raiseIfNeeded(_ reading: ROGFanSpeedReading) {
        guard reading.rpm > maximumRPM(reading.channel), reading.rpm <= Self.inadequateRPM else { return }
        set(reading.channel, rpm: reading.rpm)
    }

    func set(_ channel: ROGFanChannel, rpm: UInt32) {
        stored[channel] = rpm
        defaults?.set(Int(rpm), forKey: Self.key(channel))
    }

    /// G-Helper clears the stored maxima when a calibration starts.
    func reset() {
        stored.removeAll()
        for channel in ROGFanChannel.allCases { defaults?.removeObject(forKey: Self.key(channel)) }
    }

    private static func key(_ channel: ROGFanChannel) -> String {
        "fanMaxRPM.\(channel == .cpu ? "cpu" : "gpu")"
    }
}

/// G-Helper's stop rule: one sample per second, finished after 15 samples
/// in a row without a new maximum on any fan.
struct FanMaxSampler {
    static let quietSamplesToFinish = 15
    /// G-Helper has no limit; this only ends a sample run that never settles.
    static let maximumSamples = 90

    private(set) var maximum: [ROGFanChannel: UInt32] = [:]
    private(set) var quietSamples = 0
    private(set) var samples = 0

    var isFinished: Bool {
        quietSamples >= Self.quietSamplesToFinish || samples >= Self.maximumSamples
    }

    mutating func observe(_ readings: [ROGFanChannel: UInt32]) {
        var raised = false
        for (channel, rpm) in readings where rpm > (maximum[channel] ?? 0) {
            maximum[channel] = rpm
            raised = true
        }
        samples += 1
        quietSamples = raised ? 0 : quietSamples + 1
    }
}

extension ROGAppModel {
    var canCalibrateFans: Bool { canSubmitFanCurveDrafts }

    var fanMaxSummary: String {
        let values = ROGFanChannel.allCases.map { "\($0 == .cpu ? "CPU" : "GPU") \(fanMax.maximumRPM($0))" }
        let measured = ROGFanChannel.allCases.allSatisfy(fanMax.isMeasured)
        return "最高转速 " + values.joined(separator: " · ") + " RPM" + (measured ? "" : "（默认值）")
    }

    /// G-Helper `StartCalibration` → `Timer_Elapsed` → `FinishCalibration`:
    /// switch to Turbo, set both fans to 100 %, sample RPM every second until
    /// 15 samples bring no new maximum, store the maxima, then reapply the
    /// performance mode. The mode is reapplied on every exit path.
    func calibrateFans() async {
        await waitForFanPoll()
        guard canCalibrateFans else {
            reportFanCalibration(status: fanCalibrationStatus,
                action: "未开始校准：\(acpiSafetyNotice ?? "风扇写入未授权或另一项操作尚未结束。")")
            return
        }
        let returnMode = targetPerformanceMode
        let generation = currentACPISessionGeneration
        beginFanCalibration()
        var failure: String?
        do {
            try await runFanCalibration(generation: generation)
        } catch {
            noteFanCalibrationFailure(error)
            failure = error.localizedDescription
        }
        endFanCalibration()
        await submitPerformanceMode(returnMode)
        let restored = lastSubmittedMode == returnMode && errorMessage == nil
        let tail = restored ? "已恢复为\(returnMode.displayName)" : "未能恢复性能模式，请手动选择"
        if let failure {
            reportFanCalibration(status: "校准失败：\(failure)", error: "风扇校准失败：\(failure)；\(tail)。")
        } else if restored {
            reportFanCalibration(status: fanMaxSummary, action: "风扇校准完成：\(fanMaxSummary)；\(tail)。")
        } else {
            reportFanCalibration(status: fanMaxSummary)
        }
    }

    private func runFanCalibration(generation: UInt64) async throws {
        try checkCalibrationSession(generation)
        let turbo = try await session.requestThermalMode(UInt32(PerformanceMode.turbo.rawValue))
        try checkCalibrationSession(generation)
        guard turbo.requestID != 0, turbo.mode == UInt32(PerformanceMode.turbo.rawValue),
              turbo.firmwareValue == 1 else { throw ROGACPIBridgeError.malformedResponse }
        noteCalibrationModeSubmitted(.turbo, at: turbo.submittedAt)

        setFanCalibrationStatus("正在将两路风扇设为 100%…")
        var requests: [ROGFanCurveWriteRequest] = []
        for channel in ROGFanChannel.allCases {
            let factory = try await session.factoryFanCurve(channel, mode: .turbo)
            try checkCalibrationSession(generation)
            guard factory.channel == channel, factory.mode == .turbo else { throw ROGACPIBridgeError.malformedResponse }
            var draft = try ROGFanCurveDraft(factory: factory)
            try draft.updatePercentages(Array(repeating: 100, count: 8))
            requests.append(try ROGFanCurveWriteRequest(draft: draft))
        }
        try recordCalibrationCurveIntent(requests)
        for request in requests {
            do {
                let submitted = try await session.requestFanCurve(request)
                try checkCalibrationSession(generation)
                guard submitted.request == request, submitted.requestID != 0 else {
                    throw ROGACPIBridgeError.malformedResponse
                }
                recordCalibrationCurveSubmission(submitted)
            } catch {
                recordCalibrationCurveUncertain(request, error)
                throw error
            }
        }

        var sampler = FanMaxSampler()
        while !sampler.isFinished {
            try await Task.sleep(for: fanCalibrationSampleInterval)
            try checkCalibrationSession(generation)
            var tick: [ROGFanChannel: UInt32] = [:]
            for channel in ROGFanChannel.allCases {
                let reading = try await session.fanSpeed(channel)
                try checkCalibrationSession(generation)
                guard reading.channel == channel else { throw ROGACPIBridgeError.malformedResponse }
                tick[channel] = reading.rpm
                noteCalibrationReading(reading)
            }
            sampler.observe(tick)
            let cpu = sampler.maximum[.cpu] ?? 0
            let gpu = sampler.maximum[.gpu] ?? 0
            setFanCalibrationStatus("正在测量：CPU \(cpu) · GPU \(gpu) RPM"
                + "（\(sampler.quietSamples)/\(FanMaxSampler.quietSamplesToFinish) 秒无新高）")
        }
        // G-Helper clears the old maxima first, so an implausible measurement
        // falls back to the default. Clearing only on success keeps the old
        // values when a run is interrupted.
        fanMax.reset()
        for (channel, rpm) in sampler.maximum where FanMaxStore.acceptedRange.contains(rpm) {
            fanMax.set(channel, rpm: rpm)
        }
    }
}

enum FanCalibrationError: LocalizedError, Equatable {
    case interrupted

    var errorDescription: String? { "睡眠、断线或会话中断，测量已停止" }
}
