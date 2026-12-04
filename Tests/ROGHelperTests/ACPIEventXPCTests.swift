import Foundation
import XCTest
import ROGBridgeProtocol
import ROGXPCProtocol
@testable import ROGACPIBridgeKit

/// A local anonymous listener simulates the daemon accepting a client endpoint.
/// This exercises NSXPC endpoint serialization and repeated reverse messages,
/// but never opens a real kernel channel or sends firmware events.
private final class EventWireService: NSObject, NSXPCListenerDelegate, ROGBridgeXPCService, @unchecked Sendable {
    private let lock = NSLock()
    private var peerConnections: [NSXPCConnection] = []
    private var reverseConnection: NSXPCConnection?
    private var eventProxy: ROGATKEventSinkProtocol?
    private let eventBatches: [[UInt32]]

    init(eventBatches: [[UInt32]]) {
        self.eventBatches = eventBatches
        super.init()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
        connection.exportedObject = self
        lock.lock()
        peerConnections.append(connection)
        lock.unlock()
        connection.resume()
        return true
    }

    func stop() {
        lock.lock()
        let peers = peerConnections
        peerConnections.removeAll()
        let reverse = reverseConnection
        reverseConnection = nil
        eventProxy = nil
        lock.unlock()
        peers.forEach { $0.invalidate() }
        reverse?.invalidate()
    }

    func bridgeStatus(withReply reply: @escaping ([String: Any]) -> Void) {
        reply(ROGBridgeXPCStatus(
            abi: UInt64(ROG_ACPI_BRIDGE_ABI),
            firmwareProfile: rogReviewedFirmwareProfile,
            supportsThermalModeWrite: false,
            supportsATKEvents: true,
            supportsATKEventPolling: true,
            supportsATKEventInitialization: true).dictionary)
    }

    func drainATKEvents(withReply reply: @escaping ([String: Any]) -> Void) {
        var payload = ROGBridgeXPCResult(requestID: 0, evaluationStatus: 0,
                                         objectType: ROG_ACPI_OBJECT_NONE.rawValue,
                                         rawValue: 0).dictionary
        payload[ROGBridgeXPCKey.eventCodes] = [NSNumber(value: UInt32(174))]
        reply(payload)
    }

    func subscribeATKEvents(endpoint: NSXPCListenerEndpoint,
                            withReply reply: @escaping ([String: Any]) -> Void) {
        let connection = NSXPCConnection(listenerEndpoint: endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: ROGATKEventSinkProtocol.self)
        lock.lock()
        reverseConnection = connection
        lock.unlock()
        connection.resume()
        guard let sink = connection.remoteObjectProxy as? ROGATKEventSinkProtocol else {
            lock.lock()
            reverseConnection = nil
            lock.unlock()
            connection.invalidate()
            reply(ROGBridgeXPCResult(failure: .daemonInternalError,
                                     detail: "fixture cannot resolve event sink").dictionary)
            return
        }
        lock.lock()
        eventProxy = sink
        lock.unlock()
        reply(ROGBridgeXPCResult(requestID: 0, evaluationStatus: 0,
                                 objectType: ROG_ACPI_OBJECT_NONE.rawValue,
                                 rawValue: 1).dictionary)
        // The first batch can race the subscription reply; give the client
        // listener time to accept the reverse connection before delivery.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let proxy = self.eventProxy
            let batches = self.eventBatches
            self.lock.unlock()
            for codes in batches {
                proxy?.receiveATKEvents(codes.map { NSNumber(value: $0) })
            }
        }
    }

    func queryCapability(withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func requestThermalMode(_ mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryFanSpeed(_ channel: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryFactoryFanCurve(_ channel: UInt32, mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func requestFanCurve(_ channel: UInt32, mode: UInt32, factoryRequestID: UInt64,
                         percentages: [NSNumber], withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryControl(_ control: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func setControl(_ control: UInt32, value: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }

    private func refuse(_ reply: @escaping ([String: Any]) -> Void) {
        reply(ROGBridgeXPCResult(failure: .daemonNotConfigured,
                                 detail: "test fixture has no hardware").dictionary)
    }
}

private final class EventBatchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[UInt32]] = []

    func append(_ codes: [UInt32]) {
        lock.lock()
        batches.append(codes)
        lock.unlock()
    }

    func snapshot() -> [[UInt32]] {
        lock.lock()
        defer { lock.unlock() }
        return batches
    }
}

private final class EventDrainFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var drains = 0

    func drain() -> [UInt32] {
        lock.lock()
        drains += 1
        let current = drains
        lock.unlock()
        return current.isMultiple(of: 2) ? [] : [174]
    }
}

final class ACPIEventXPCTests: XCTestCase {
    func testKernelATKTransportPollsQuerySelectorAndNeverInvokesAsyncRegistration() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = projectRoot.appendingPathComponent(
            "Sources/ROGACPIBridgeKit/ROGIOKitTransport.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        XCTAssertTrue(source.contains("ROG_ACPI_QUERY_ATK_EVENT"))
        XCTAssertFalse(source.contains("ROG_ACPI_REGISTER_ATK_EVENT"))
        XCTAssertFalse(source.contains("ROG_ACPI_UNREGISTER_ATK_EVENT"))
        XCTAssertFalse(source.contains("IOConnectCallAsyncMethod"))
    }

    func testATKEventPollerDrainsRepeatedNonemptyBatches() {
        let fixture = EventDrainFixture()
        let received = expectation(description: "repeated polled ATK events")
        received.expectedFulfillmentCount = 2
        let observed = ROGATKEventPoller(
            interval: .milliseconds(20),
            leeway: .milliseconds(5),
            drain: { fixture.drain() },
            handler: { codes in
                XCTAssertEqual(codes, [174])
                received.fulfill()
            })
        observed.start()
        wait(for: [received], timeout: 2)
        observed.stop()
    }

    func testAnonymousXPCEndpointDeliversRepeatedATKEventBatches() throws {
        let expected: [[UInt32]] = [[174, 196], [107], [0x38]]
        let service = EventWireService(eventBatches: expected)
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        let transport = ROGXPCTransport(connection: connection, firmwareReplyTimeout: 5)
        defer { transport.invalidate(); service.stop(); listener.invalidate() }

        XCTAssertNoThrow(try transport.handshake(timeout: 5))
        let metadata = try transport.metadata()
        XCTAssertTrue(metadata.supportsATKEventPolling)
        XCTAssertTrue(metadata.supportsATKEventInitialization)
        XCTAssertEqual(try transport.drainATKEvents(), [174])

        let received = EventBatchBox()
        let allBatches = expectation(description: "all reverse ATK event batches")
        allBatches.expectedFulfillmentCount = expected.count
        XCTAssertNoThrow(try transport.subscribeATKEvents { codes in
            received.append(codes)
            allBatches.fulfill()
        })
        wait(for: [allBatches], timeout: 5)
        XCTAssertEqual(received.snapshot(), expected)
    }

    func testATKEventPollingFlagIsStrictAndAbsentForLegacyBridges() throws {
        let current = ROGBridgeXPCStatus(
            abi: UInt64(ROG_ACPI_BRIDGE_ABI),
            firmwareProfile: rogReviewedFirmwareProfile,
            supportsThermalModeWrite: false,
            supportsATKEvents: true,
            supportsATKEventPolling: true,
            supportsATKEventInitialization: true)
        XCTAssertEqual(ROGBridgeXPCStatus(dictionary: current.dictionary), current)

        var legacy = current.dictionary
        legacy.removeValue(forKey: ROGBridgeXPCKey.supportsATKEventPolling)
        legacy.removeValue(forKey: ROGBridgeXPCKey.supportsATKEventInitialization)
        let parsedLegacy = try XCTUnwrap(ROGBridgeXPCStatus(dictionary: legacy))
        XCTAssertTrue(parsedLegacy.supportsATKEvents)
        XCTAssertFalse(parsedLegacy.supportsATKEventPolling)
        XCTAssertFalse(parsedLegacy.supportsATKEventInitialization)

        for invalid: Any in [NSNumber(value: 1), "true", NSNumber(value: 1.5)] {
            var malformed = current.dictionary
            malformed[ROGBridgeXPCKey.supportsATKEventPolling] = invalid
            XCTAssertNil(ROGBridgeXPCStatus(dictionary: malformed))
            malformed = current.dictionary
            malformed[ROGBridgeXPCKey.supportsATKEventInitialization] = invalid
            XCTAssertNil(ROGBridgeXPCStatus(dictionary: malformed))
        }
    }
}
