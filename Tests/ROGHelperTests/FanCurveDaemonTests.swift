import Foundation
import XCTest
import ROGBridgeProtocol
import ROGXPCProtocol
@testable import ROGACPIBridgeKit
@testable import ROGHelperd

private final class FanWriteClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double = 100
    func now() -> Double { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ delta: Double) { lock.lock(); value += delta; lock.unlock() }
}

/// Offline fixture. Tests inspect/mutate it only between awaited executor calls.
private final class FanWriteKernel: ROGBridgeKernelAccess, @unchecked Sendable {
    var writable = true
    var thermalWritable = true
    var failRead = false
    var failThermal = false
    var writeValue: UInt64 = 1
    var writeError: ROGACPIBridgeError?
    var metadataCalls = 0
    var capabilityReads = 0
    var speedReads = 0
    var reads = 0
    var modes: [UInt32] = []
    var requests: [ROGFanCurveWriteRequest] = []
    var sequence: UInt64 = 100
    func metadata() throws -> ROGACPIBridgeMetadata {
        metadataCalls += 1
        return .init(abi: 2, supportsThermalModeWrite: thermalWritable, firmwareProfile: rogReviewedFirmwareProfile,
                     supportsFactoryFanCurveRead: true, supportsFanCurveWrite: writable)
    }
    private func reply(_ value: UInt64) -> ROGACPIReply {
        sequence += 1
        var raw = ROGACPIReply()
        raw.magic = ROG_ACPI_BRIDGE_MAGIC
        raw.abi = 2
        raw.requestID = sequence
        raw.objectType = 1
        raw.rawValue = value
        return raw
    }
    func queryCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        capabilityReads += 1
        return (reply(0x10003), 32)
    }
    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        modes.append(mode)
        if failThermal { throw ROGACPIBridgeError.queryFailed(-1) }
        return (reply(1), 32)
    }
    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        speedReads += 1
        return (reply(0x10020), 32)
    }
    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        reads += 1
        if failRead { throw ROGACPIBridgeError.queryFailed(-1) }
        var curve = ROGACPIFanCurveReply()
        curve.evaluation = reply(0)
        curve.evaluation.objectType = 2
        curve.curveLength = 16
        let bytes: [UInt8] = [55,62,66,70,74,78,78,78,1,9,18,27,36,60,60,60]
        withUnsafeMutableBytes(of: &curve.curve) { $0.copyBytes(from: bytes) }
        return (curve, 56)
    }
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> (reply: ROGACPIReply, byteCount: Int) {
        requests.append(request)
        if let writeError { throw writeError }
        return (reply(writeValue), 32)
    }
}

final class FanCurveDaemonTests: XCTestCase {
    private let duties: [UInt8] = [1,9,18,27,36,60,60,60]

    func testExpiredXPCReadsNeverReachFirmware() async throws {
        let kernel = FanWriteKernel()
        // A receipt timestamp from the real continuous clock predates this
        // executor by 21 seconds: deterministic simulation of a blocked queue.
        let executor = ROGBridgeExecutor(makeChannel: { kernel },
                                         clock: { ROGFanControlClock.now() + 21 })
        let connection = ROGBridgeConnection(decision: .readOnly(reason: "fixture"), executor: executor)
        for operation in 0..<3 {
            let response: ROGBridgeXPCResult? = await withCheckedContinuation { continuation in
                let reply: ([String: Any]) -> Void = {
                    continuation.resume(returning: ROGBridgeXPCResult(dictionary: $0))
                }
                switch operation {
                case 0: connection.queryCapability(withReply: reply)
                case 1: connection.queryFanSpeed(0, withReply: reply)
                default: connection.queryFactoryFanCurve(0, mode: 0, withReply: reply)
                }
            }
            XCTAssertEqual(try XCTUnwrap(response).failure, .daemonBusy)
        }
        XCTAssertEqual(kernel.capabilityReads, 0)
        XCTAssertEqual(kernel.speedReads, 0)
        XCTAssertEqual(kernel.reads, 0)
        XCTAssertEqual(kernel.metadataCalls, 0)
    }

    private func dispatch(_ operation: Int, through executor: ROGBridgeExecutor,
                          receivedAt: TimeInterval?) async throws {
        switch operation {
        case 0: _ = try await executor.queryCapability(receivedAt: receivedAt)
        case 1: _ = try await executor.queryFanSpeed(.cpu, receivedAt: receivedAt)
        case 2: _ = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced, receivedAt: receivedAt)
        case 3: _ = try await executor.requestThermalMode(0, receivedAt: receivedAt)
        default:
            _ = try await executor.requestFanCurve(.cpu, mode: .balanced,
                factoryRequestID: 1, percentages: duties, receivedAt: receivedAt)
        }
    }

    func testEveryFirmwareOperationRejectsInvalidQueueAgeBeforeOpeningChannel() async throws {
        for receipt in [94.999, 100.001, .nan, .infinity, -.infinity, -Double.greatestFiniteMagnitude] {
            for operation in 0..<5 {
                let executor = ROGBridgeExecutor(makeChannel: {
                    XCTFail("expired/invalid request opened the kernel channel")
                    return FanWriteKernel()
                }, clock: { 100 })
                do {
                    try await dispatch(operation, through: executor, receivedAt: receipt)
                    XCTFail("operation \(operation) accepted timestamp \(receipt)")
                } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .busy) }
            }
        }
    }

    func testNonfiniteDispatchClockFailsClosedEvenWithoutReceiptTimestamp() async throws {
        for now in [Double.nan, .infinity, -.infinity] {
            for operation in 0..<5 {
                let executor = ROGBridgeExecutor(makeChannel: {
                    XCTFail("invalid dispatch clock opened the kernel channel")
                    return FanWriteKernel()
                }, clock: { now })
                do {
                    try await dispatch(operation, through: executor, receivedAt: nil)
                    XCTFail("operation \(operation) accepted nonfinite clock")
                } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .busy) }
            }
        }
    }

    func testExpiredReadsDoNotConsumeThrottleAndFiveSecondBoundaryIsAccepted() async throws {
        for operation in 0..<3 {
            let kernel = FanWriteKernel()
            let executor = ROGBridgeExecutor(makeChannel: { kernel }, clock: { 100 })
            do {
                try await dispatch(operation, through: executor, receivedAt: 94.999)
                XCTFail("expired read accepted")
            } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .busy) }
            try await dispatch(operation, through: executor, receivedAt: 95)
            XCTAssertEqual(kernel.capabilityReads + kernel.speedReads + kernel.reads, 1)
        }
    }

    func testExpiredFactoryReadCannotInvalidateOrReplaceExistingBaseline() async throws {
        let kernel = FanWriteKernel()
        let clock = FanWriteClock()
        let executor = ROGBridgeExecutor(makeChannel: { kernel }, clock: { clock.now() })
        let baseline = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced, receivedAt: 100)
        clock.advance(2)
        do {
            _ = try await executor.queryFactoryFanCurve(.cpu, mode: .turbo, receivedAt: 96)
            XCTFail("expired factory read accepted")
        } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .busy) }
        let ack = try await executor.requestFanCurve(.cpu, mode: .balanced,
            factoryRequestID: baseline.evaluation.requestID, percentages: duties, receivedAt: 102)
        XCTAssertNil(ack.evaluation.failure)
        XCTAssertEqual(kernel.reads, 1)
        XCTAssertEqual(kernel.requests.count, 1)
    }

    func testExecutorReconstructsGridFromItsOwnReadAndNeverAcceptsCallerTemperatureBytes() async throws {
        let kernel = FanWriteKernel()
        let clock = FanWriteClock()
        let executor = ROGBridgeExecutor(makeChannel: { kernel }, clock: { clock.now() })
        let baseline = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced)
        let ack = try await executor.requestFanCurve(.cpu, mode: .balanced,
                                                      factoryRequestID: baseline.evaluation.requestID, percentages: duties)
        XCTAssertNil(ack.evaluation.failure)
        XCTAssertEqual(kernel.requests.count, 1)
        XCTAssertEqual(kernel.requests[0].bytes, [55,62,66,70,74,76,77,78] + duties)
        XCTAssertEqual(ack.factoryRequestID, baseline.evaluation.requestID)
        XCTAssertTrue(kernel.modes.isEmpty)
    }

    func testExecutorRejectsLowerDutyWrongModeAndExpiredReferenceBeforeKernelWrite() async throws {
        let kernel = FanWriteKernel()
        let clock = FanWriteClock()
        let executor = ROGBridgeExecutor(makeChannel: { kernel }, clock: { clock.now() })
        let baseline = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced)
        for mode in [ROGFanCurveMode.silent, .balanced] {
            do {
                _ = try await executor.requestFanCurve(.cpu, mode: mode,
                    factoryRequestID: baseline.evaluation.requestID,
                    percentages: mode == .balanced ? [UInt8](repeating: 0, count: 8) : duties)
                XCTFail("invalid request was accepted")
            } catch {}
        }
        clock.advance(120)
        do {
            _ = try await executor.requestFanCurve(.cpu, mode: .balanced,
                factoryRequestID: baseline.evaluation.requestID, percentages: duties)
            XCTFail("expired baseline accepted")
        } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .staleFanCurveBaseline) }
        XCTAssertTrue(kernel.requests.isEmpty)
    }

    func testAttemptConsumesBaselineOnBothTransportFailureAndZeroFirmwareReturn() async throws {
        for transportFailure in [false, true] {
            let kernel = FanWriteKernel()
            kernel.writeValue = 0
            kernel.writeError = transportFailure ? .queryFailed(-1) : nil
            let clock = FanWriteClock()
            let executor = ROGBridgeExecutor(makeChannel: { kernel }, clock: { clock.now() })
            let baseline = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced)
            if transportFailure {
                do {
                    _ = try await executor.requestFanCurve(.cpu, mode: .balanced,
                        factoryRequestID: baseline.evaluation.requestID, percentages: duties)
                    XCTFail("transport failure accepted")
                } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .queryFailed(-1)) }
            } else {
                let ack = try await executor.requestFanCurve(.cpu, mode: .balanced,
                    factoryRequestID: baseline.evaluation.requestID, percentages: duties)
                XCTAssertEqual(ack.evaluation.failure, .fanCurveWriteRejected)
            }
            clock.advance(2)
            do {
                _ = try await executor.requestFanCurve(.cpu, mode: .balanced,
                    factoryRequestID: baseline.evaluation.requestID, percentages: duties)
                XCTFail("used baseline accepted")
            } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .staleFanCurveBaseline) }
            XCTAssertEqual(kernel.requests.count, 1)
        }
    }

    func testFailedReadInvalidatesPriorBaselineBeforeKernelCall() async throws {
        let kernel = FanWriteKernel()
        let clock = FanWriteClock()
        let executor = ROGBridgeExecutor(makeChannel: { kernel }, clock: { clock.now() })
        let baseline = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced)
        clock.advance(2)
        kernel.failRead = true
        do { _ = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced); XCTFail("failed read accepted") }
        catch {}
        do {
            _ = try await executor.requestFanCurve(.cpu, mode: .balanced,
                factoryRequestID: baseline.evaluation.requestID, percentages: duties)
            XCTFail("stale pre-failure reference accepted")
        } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .staleFanCurveBaseline) }
        XCTAssertTrue(kernel.requests.isEmpty)
    }

    func testThermalRequestInvalidatesBothBaselinesEvenWhenItFails() async throws {
        let kernel = FanWriteKernel()
        kernel.failThermal = true
        let executor = ROGBridgeExecutor(minimumWriteInterval: 0, makeChannel: { kernel })
        let cpu = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced)
        let gpu = try await executor.queryFactoryFanCurve(.gpu, mode: .balanced)
        do { _ = try await executor.requestThermalMode(1); XCTFail("failed thermal call accepted") }
        catch {}
        for (channel, id): (ROGFanChannel, UInt64) in [(.cpu, cpu.evaluation.requestID), (.gpu, gpu.evaluation.requestID)] {
            do {
                _ = try await executor.requestFanCurve(channel, mode: .balanced, factoryRequestID: id, percentages: duties)
                XCTFail("thermal-invalidated reference accepted")
            } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .staleFanCurveBaseline) }
        }
        XCTAssertEqual(kernel.modes, [1])
        XCTAssertTrue(kernel.requests.isEmpty)
    }

    func testOldBridgeAndExpiredQueuedWriteNeverReachFirmware() async throws {
        let kernel = FanWriteKernel()
        let clock = FanWriteClock()
        let executor = ROGBridgeExecutor(makeChannel: { kernel }, clock: { clock.now() })
        do {
            _ = try await executor.requestFanCurve(.cpu, mode: .balanced, factoryRequestID: 1, percentages: duties, receivedAt: 94)
            XCTFail("late queued write accepted")
        } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .busy) }
        XCTAssertEqual(kernel.metadataCalls, 0)
        do {
            _ = try await executor.requestThermalMode(0, receivedAt: 94)
            XCTFail("late queued restore accepted")
        } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .busy) }
        XCTAssertTrue(kernel.modes.isEmpty)
        kernel.writable = false
        do {
            _ = try await executor.requestFanCurve(.cpu, mode: .balanced, factoryRequestID: 1, percentages: duties)
            XCTFail("old bridge accepted")
        } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .fanCurveWriteUnavailable) }
        kernel.writable = true
        kernel.thermalWritable = false
        do {
            _ = try await executor.requestFanCurve(.cpu, mode: .balanced, factoryRequestID: 1, percentages: duties)
            XCTFail("curve accepted without recovery entry")
        } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .fanCurveWriteUnavailable) }
        XCTAssertTrue(kernel.requests.isEmpty)
    }

    func testDeniedAndReadOnlyPeersCannotDispatchFanWrites() async throws {
        let kernel = FanWriteKernel()
        let executor = ROGBridgeExecutor(makeChannel: { kernel })
        for decision in [ROGBridgeTrustDecision.denied(reason: "fixture"), .readOnly(reason: "fixture")] {
            let connection = ROGBridgeConnection(decision: decision, executor: executor)
            let failure: ROGBridgeXPCFailure? = await withCheckedContinuation { continuation in
                connection.requestFanCurve(0, mode: 0, factoryRequestID: 1, percentages: duties.map { NSNumber(value: $0) }) {
                    continuation.resume(returning: ROGBridgeXPCResult(dictionary: $0)?.failure)
                }
            }
            XCTAssertEqual(failure, decision.isDenied ? .daemonNotAuthorized : .daemonNotConfigured)
        }
        XCTAssertEqual(kernel.metadataCalls, 0)
        XCTAssertTrue(kernel.requests.isEmpty)
    }

    func testFullAccessStillRejectsMalformedNumbersBeforeExecutorAndStatusMasksWriteForReadOnly() async throws {
        let kernel = FanWriteKernel()
        let executor = ROGBridgeExecutor(makeChannel: { kernel })
        let allowed = ROGBridgeConnection(decision: .fullAccess(cdhash: "fixture"), executor: executor)
        var values = duties.map { NSNumber(value: $0) }
        values[0] = NSNumber(value: true)
        let failure: ROGBridgeXPCFailure? = await withCheckedContinuation { continuation in
            allowed.requestFanCurve(0, mode: 0, factoryRequestID: 1, percentages: values) {
                continuation.resume(returning: ROGBridgeXPCResult(dictionary: $0)?.failure)
            }
        }
        XCTAssertEqual(failure, .invalidFanCurve)
        XCTAssertEqual(kernel.metadataCalls, 0)
        let reader = ROGBridgeConnection(decision: .readOnly(reason: "fixture"), executor: executor)
        let status: ROGBridgeXPCStatus? = await withCheckedContinuation { continuation in
            reader.bridgeStatus { continuation.resume(returning: ROGBridgeXPCStatus(dictionary: $0)) }
        }
        XCTAssertFalse(try XCTUnwrap(status).supportsFanCurveWrite)
        XCTAssertTrue(kernel.requests.isEmpty)
    }

    func testSleepOrWakeInvalidatesFactoryBaselineButFreshReadStillWrites() async throws {
        let kernel = FanWriteKernel()
        let clock = FanWriteClock()
        let lifecycle = ROGPowerLifecycle()
        let executor = ROGBridgeExecutor(makeChannel: { kernel }, clock: { clock.now() },
                                         powerLifecycle: lifecycle)
        let old = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced)
        lifecycle.invalidate() // production willSleep/wake callback
        clock.advance(2)
        do {
            _ = try await executor.requestFanCurve(.cpu, mode: .balanced,
                factoryRequestID: old.evaluation.requestID, percentages: Array(repeating: 100, count: 8))
            XCTFail("pre-sleep baseline remained writable")
        } catch { XCTAssertEqual(error as? ROGACPIBridgeError, .staleFanCurveBaseline) }
        XCTAssertTrue(kernel.requests.isEmpty)
        let fresh = try await executor.queryFactoryFanCurve(.cpu, mode: .balanced)
        _ = try await executor.requestFanCurve(.cpu, mode: .balanced,
            factoryRequestID: fresh.evaluation.requestID, percentages: Array(repeating: 100, count: 8))
        XCTAssertEqual(kernel.requests.count, 1)
    }

    func testPowerRoutingAcknowledgesSleepMessagesAndBumpsLifecycleBeforeAcknowledging() {
        let lifecycle = ROGPowerLifecycle()
        var tokens: [Int] = []
        rogRouteDaemonPowerMessage(ROGDaemonPowerMessage.canSleep, token: 10, lifecycle: lifecycle) { token in
            XCTAssertEqual(lifecycle.revision, 0); tokens.append(token)
        }
        rogRouteDaemonPowerMessage(ROGDaemonPowerMessage.willSleep, token: 20, lifecycle: lifecycle) { token in
            XCTAssertEqual(lifecycle.revision, 1); tokens.append(token)
        }
        for message in [ROGDaemonPowerMessage.willPowerOn, ROGDaemonPowerMessage.hasPoweredOn] {
            rogRouteDaemonPowerMessage(message, token: 30, lifecycle: lifecycle) { _ in XCTFail("wake ack") }
        }
        rogRouteDaemonPowerMessage(0, token: 40, lifecycle: lifecycle) { _ in XCTFail("unknown ack") }
        XCTAssertEqual(tokens, [10, 20])
        XCTAssertEqual(lifecycle.revision, 3)
    }
}
