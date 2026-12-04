import Foundation
import XCTest
@testable import ROGACPIBridgeKit
@testable import ROGHelper

@MainActor
final class FanCalibrationTests: XCTestCase {
    private func reading(_ channel: ROGFanChannel, _ rpm: UInt32, id: UInt64 = 1) -> ROGFanSpeedReading {
        ROGFanSpeedReading(channel: channel, rpm: rpm, rawValue: 0x10000 + UInt64(rpm / 100),
                           requestID: id, sampledAt: Date())
    }

    private func prepared(cpuRPM: UInt32 = 6200, gpuRPM: UInt32 = 5900) async throws
        -> (FakeHardwareSession, ROGAppModel) {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(.init(rawValue: 0x10003, requestID: 1)),
                                                     canWrite: true, canWriteFanCurves: true)
        for channel in ROGFanChannel.allCases {
            let factory = try ROGFactoryFanCurve(channel: channel, mode: .turbo,
                bytes: [55,62,66,70,74,78,78,78,1,9,18,27,36,60,60,60],
                requestID: UInt64(channel.rawValue) + 10, sampledAt: Date())
            await session.configureFactoryCurve(channel, result: .success(factory))
            await session.configureFan(channel, result: .success(reading(channel, channel == .cpu ? cpuRPM : gpuRPM)))
        }
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        model.fanCalibrationSampleInterval = .milliseconds(1)
        await model.refresh()
        return (session, model)
    }

    func testCalibrationFollowsGHelperAndReturnsToPreviousMode() async throws {
        let (session, model) = try await prepared()
        await model.submitPerformanceMode(.silent)
        XCTAssertTrue(model.canCalibrateFans)

        await model.calibrateFans()

        let modes = await session.attemptedPerformanceModes()
        XCTAssertEqual(modes, [2, 1, 2]) // silent → turbo → silent again
        let curves = await session.queriedFactoryCurves()
        XCTAssertEqual(curves.map(\.1), [.turbo, .turbo])
        let writes = await session.attemptedFanCurveWrites()
        XCTAssertEqual(writes.map(\.channel), [.cpu, .gpu])
        XCTAssertTrue(writes.allSatisfy { Array($0.bytes.suffix(8)) == Array(repeating: 100, count: 8) })
        let fans = await session.queriedFans()
        XCTAssertEqual(fans.count, 2 * (FanMaxSampler.quietSamplesToFinish + 1))
        XCTAssertEqual(model.fanMax.maximumRPM(.cpu), 6200)
        XCTAssertEqual(model.fanMax.maximumRPM(.gpu), 5900)
        XCTAssertEqual(model.lastSubmittedMode, .silent)
        XCTAssertFalse(model.isCalibratingFans)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.fanCalibrationStatus, "最高转速 CPU 6200 · GPU 5900 RPM")
    }

    func testWithoutKnownModeCalibrationReturnsToBalanced() async throws {
        let (session, model) = try await prepared()
        await model.calibrateFans()
        let modes = await session.attemptedPerformanceModes()
        XCTAssertEqual(modes, [1, 0])
        XCTAssertEqual(model.lastSubmittedMode, .balanced)
    }

    func testFailedCurveWriteStillReappliesModeAndKeepsOldMaximum() async throws {
        let (session, model) = try await prepared()
        model.fanMax.set(.cpu, rpm: 7000)
        await session.configureFanCurveWrite(.gpu, result: .failure(ROGACPIBridgeError.queryFailed(-1)))

        await model.calibrateFans()

        let modes = await session.attemptedPerformanceModes()
        XCTAssertEqual(modes, [1, 0])
        let fans = await session.queriedFans()
        XCTAssertTrue(fans.isEmpty)
        XCTAssertEqual(model.fanMax.maximumRPM(.cpu), 7000)
        XCTAssertEqual(model.lastSubmittedMode, .balanced)
        XCTAssertTrue(model.errorMessage?.hasPrefix("风扇校准失败") == true, model.errorMessage ?? "")
        XCTAssertTrue(model.fanCalibrationStatus?.hasPrefix("校准失败") == true)
        XCTAssertTrue(model.canCalibrateFans)
    }

    func testImplausibleMeasurementFallsBackToDefaultLikeGHelper() async throws {
        let (_, model) = try await prepared(cpuRPM: 2000, gpuRPM: 6300)
        model.fanMax.set(.cpu, rpm: 7000)
        await model.calibrateFans()
        XCTAssertEqual(model.fanMax.maximumRPM(.cpu), FanMaxStore.defaultRPM)
        XCTAssertFalse(model.fanMax.isMeasured(.cpu))
        XCTAssertEqual(model.fanMax.maximumRPM(.gpu), 6300)
    }

    func testFanMaxPercentRaiseAndPersistence() throws {
        let suite = "rog-helper-fan-max-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let store = FanMaxStore(defaults: defaults)
        XCTAssertEqual(store.maximumRPM(.cpu), 6400)
        XCTAssertEqual(store.percent(reading(.cpu, 3200)), 50)
        store.raiseIfNeeded(reading(.cpu, 11_000)) // above G-Helper INADEQUATE_MAX
        XCTAssertFalse(store.isMeasured(.cpu))
        store.raiseIfNeeded(reading(.cpu, 6800))
        XCTAssertEqual(store.maximumRPM(.cpu), 6800)
        XCTAssertEqual(store.percent(reading(.cpu, 7000)), 100)
        XCTAssertEqual(FanMaxStore(defaults: defaults).maximumRPM(.cpu), 6800)
        store.reset()
        XCTAssertEqual(FanMaxStore(defaults: defaults).maximumRPM(.cpu), 6400)
    }

    func testSamplerFinishesAfterFifteenSamplesWithoutNewMaximum() {
        var sampler = FanMaxSampler()
        sampler.observe([.cpu: 3000, .gpu: 3000])
        sampler.observe([.cpu: 5000, .gpu: 3000])
        for _ in 0..<14 { sampler.observe([.cpu: 4900, .gpu: 3000]) }
        XCTAssertFalse(sampler.isFinished)
        sampler.observe([.cpu: 5000, .gpu: 3000])
        XCTAssertTrue(sampler.isFinished)
        XCTAssertEqual(sampler.maximum, [.cpu: 5000, .gpu: 3000])
    }
}
