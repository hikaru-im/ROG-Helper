import Foundation
import XCTest
import ROGXPCProtocol
@testable import ROGACPIBridgeKit
@testable import ROGHelper

/// Anonymous local endpoint only; never uses the installed daemon or IOKit.
private final class HandshakeService: NSObject, NSXPCListenerDelegate, ROGBridgeXPCService, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    private var heldReplies: [([String: Any]) -> Void] = []
    private let response: ROGBridgeXPCStatus?

    init(response: ROGBridgeXPCStatus? = nil) { self.response = response }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
        connection.exportedObject = self
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.resume()
        return true
    }

    func stop() {
        lock.lock()
        let active = connections
        connections.removeAll()
        heldReplies.removeAll()
        lock.unlock()
        active.forEach { $0.invalidate() }
    }

    func bridgeStatus(withReply reply: @escaping ([String: Any]) -> Void) {
        if let response { reply(response.dictionary) }
        else {
            lock.lock()
            heldReplies.append(reply)
            lock.unlock()
        }
    }

    private func refuse(_ reply: ([String: Any]) -> Void) {
        XCTFail("a handshake dispatched a firmware operation")
        reply(ROGBridgeXPCResult(failure: .daemonNotConfigured, detail: "no hardware in fixture").dictionary)
    }
    func queryCapability(withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func requestThermalMode(_ mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryFanSpeed(_ channel: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryFactoryFanCurve(_ channel: UInt32, mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func requestFanCurve(_ channel: UInt32, mode: UInt32, factoryRequestID: UInt64,
                         percentages: [NSNumber], withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryControl(_ control: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func setControl(_ control: UInt32, value: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func drainATKEvents(withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func subscribeATKEvents(endpoint: NSXPCListenerEndpoint,
                            withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
}

private final class HandshakeEndpoint {
    let service: HandshakeService
    let listener = NSXPCListener.anonymous()
    let transport: ROGXPCTransport

    init(response: ROGBridgeXPCStatus? = nil) {
        service = HandshakeService(response: response)
        listener.delegate = service
        listener.resume()
        transport = ROGXPCTransport(connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
    }

    deinit { transport.invalidate(); service.stop(); listener.invalidate() }
}

final class XPCHandshakeSafetyTests: XCTestCase {
    func testAnonymousHandshakeTimeoutReachesChannelCallerWithoutDirectFallback() throws {
        let endpoint = HandshakeEndpoint()
        let located = ROGXPCLocator.locate(transport: endpoint.transport, handshakeTimeout: 0.1)
        for uid: uid_t in [501, 0] {
            var directCalls = 0
            XCTAssertThrowsError(try ROGBridgeChannel.make(located: located, effectiveUserID: uid, makeDirect: {
                directCalls += 1
                throw ROGACPIBridgeError.bridgeUnavailable
            })) {
                XCTAssertEqual($0 as? ROGACPIBridgeError, .timedOut)
            }
            XCTAssertEqual(directCalls, 0, "timeout must not fall back to another firmware path")
        }
    }

    func testAnonymousReadOnlyHandshakeStillProvidesMetadataWithoutGrantingWrite() throws {
        let endpoint = HandshakeEndpoint(response: .init(abi: 2, firmwareProfile: rogReviewedFirmwareProfile,
            supportsThermalModeWrite: false, supportsFanSpeedRead: true, supportsFactoryFanCurveRead: true))
        let located = ROGXPCLocator.locate(transport: endpoint.transport)
        let transport = try ROGBridgeChannel.make(located: located, effectiveUserID: 501, makeDirect: {
            XCTFail("a valid XPC handshake fell back to IOKit")
            throw ROGACPIBridgeError.bridgeUnavailable
        })
        let client = try ROGACPIBridgeClient(transport: transport)
        XCTAssertFalse(client.canRequestThermalMode)
        XCTAssertFalse(client.canRequestFanCurve)
        XCTAssertTrue(client.metadata.supportsFanSpeedRead)
        XCTAssertTrue(client.metadata.supportsFactoryFanCurveRead)
    }

    func testAnonymousExplicitRefusalRemainsARefusalNotATimeout() throws {
        let endpoint = HandshakeEndpoint(response: .init(failure: .daemonNotAuthorized, detail: "fixture denied"))
        let located = ROGXPCLocator.locate(transport: endpoint.transport)
        XCTAssertThrowsError(try ROGBridgeChannel.make(located: located, effectiveUserID: 501, makeDirect: {
            XCTFail("unprivileged refused client fell back to IOKit")
            throw ROGACPIBridgeError.bridgeUnavailable
        })) {
            XCTAssertEqual($0 as? ROGACPIBridgeError, .daemonRejected("fixture denied"))
        }
    }

    func testAbsentDaemonStillAllowsRootRecoveryButNotUnprivilegedFallback() throws {
        for uid: uid_t in [501, 0] {
            var directCalls = 0
            XCTAssertThrowsError(try ROGBridgeChannel.make(located: .absent, effectiveUserID: uid, makeDirect: {
                directCalls += 1
                // Sentinel only, never creates a real IOKit channel.
                throw ROGACPIBridgeError.bridgeUnavailable
            })) {
                XCTAssertEqual($0 as? ROGACPIBridgeError, uid == 0 ? .bridgeUnavailable : .daemonUnavailable)
            }
            XCTAssertEqual(directCalls, uid == 0 ? 1 : 0)
        }
    }

    @MainActor
    func testActualHandshakeTimeoutLocksModelAcrossSleepAndManualRefresh() async throws {
        let endpoint = HandshakeEndpoint()
        let located = ROGXPCLocator.locate(transport: endpoint.transport, handshakeTimeout: 0.1)
        var failure: ROGACPIBridgeError?
        XCTAssertThrowsError(try ROGBridgeChannel.make(located: located, effectiveUserID: 501)) {
            failure = $0 as? ROGACPIBridgeError
        }
        let error = try XCTUnwrap(failure)
        XCTAssertEqual(error, .timedOut)
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.failure(error), canWrite: true)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refreshPerformanceCapability()
        XCTAssertTrue(model.acpiRequestTimedOut)
        XCTAssertFalse(model.canCheckInstallationHealth)
        XCTAssertFalse(model.canSubmitPerformanceMode)
        XCTAssertFalse(model.canReadFanSpeeds)
        XCTAssertFalse(model.canReadFactoryFanCurves)
        model.notePerformanceSessionBreak("系统休眠/唤醒")
        await model.refreshPerformanceCapability()
        await model.refreshInstallationHealth()
        await model.refreshFanSpeeds()
        await model.refreshFactoryFanCurves()
        await model.submitPerformanceMode(.balanced)
        await model.submitPerformanceMode(.balanced)
        let probes = await session.queriedPerformanceCapabilityCount()
        let fanReads = await session.queriedFans()
        let curveReads = await session.queriedFactoryCurves()
        let writes = await session.attemptedPerformanceModes()
        XCTAssertEqual(probes, 1)
        XCTAssertTrue(fanReads.isEmpty)
        XCTAssertTrue(curveReads.isEmpty)
        XCTAssertTrue(writes.isEmpty)
        XCTAssertTrue(model.acpiRequestTimedOut)
    }
}
