import Foundation
import XCTest
import ROGBridgeProtocol
import ROGXPCProtocol
@testable import ROGACPIBridgeKit

/// Anonymous local fixture only: verifies NSXPC serialization, not installed
/// helper authorization, kernel transport, or firmware behavior.
private final class CurveWireService: NSObject, NSXPCListenerDelegate, ROGBridgeXPCService, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []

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
        lock.unlock()
        active.forEach { $0.invalidate() }
    }

    func bridgeStatus(withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryCapability(withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func requestThermalMode(_ mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func queryFanSpeed(_ channel: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func requestFanCurve(_ channel: UInt32, mode: UInt32, factoryRequestID: UInt64,
                         percentages: [NSNumber], withReply reply: @escaping ([String: Any]) -> Void) {
        guard let duties = rogXPCFanPercentages(percentages) else { refuse(reply); return }
        reply(ROGBridgeXPCCurveResult(
            evaluation: ROGBridgeXPCResult(requestID: 124, evaluationStatus: 0,
                                           objectType: ROG_ACPI_OBJECT_INTEGER.rawValue, rawValue: 1, mode: mode),
            magic: ROG_ACPI_BRIDGE_MAGIC, abi: ROG_ACPI_BRIDGE_ABI, channel: channel, curveLength: 16,
            bytes: [30, 40, 50, 60, 70, 80, 90, 100] + duties, factoryRequestID: factoryRequestID).dictionary)
    }
    private func refuse(_ reply: ([String: Any]) -> Void) {
        reply(ROGBridgeXPCResult(failure: .daemonNotConfigured, detail: "test fixture has no hardware").dictionary)
    }
    func queryFactoryFanCurve(_ channel: UInt32, mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) {
        reply(ROGBridgeXPCCurveResult(
            evaluation: ROGBridgeXPCResult(requestID: 123, evaluationStatus: 0,
                                           objectType: ROG_ACPI_OBJECT_BUFFER.rawValue, rawValue: 0, mode: mode),
            magic: ROG_ACPI_BRIDGE_MAGIC, abi: ROG_ACPI_BRIDGE_ABI, channel: channel, curveLength: 16,
            bytes: [30, 40, 50, 60, 70, 80, 90, 100, 0, 10, 20, 30, 40, 60, 80, 100]).dictionary)
    }
    func queryControl(_ control: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func setControl(_ control: UInt32, value: UInt32, withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func drainATKEvents(withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
    func subscribeATKEvents(endpoint: NSXPCListenerEndpoint,
                            withReply reply: @escaping ([String: Any]) -> Void) { refuse(reply) }
}

private final class CurveWireReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String: Any]?
    func set(_ value: [String: Any]) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
    func get() -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

final class FanCurveXPCTests: XCTestCase {
    func testAnonymousXPCTransportsEightPercentagesAndStrictWriteAcknowledgement() throws {
        let service = CurveWireService()
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
        connection.resume()
        defer { connection.invalidate(); service.stop(); listener.invalidate() }
        let factory = try ROGFactoryFanCurve(channel: .gpu, mode: .silent,
            bytes: [30,40,50,60,70,80,90,100,0,10,20,30,40,60,80,100], requestID: 123, sampledAt: Date())
        let request = try ROGFanCurveWriteRequest(draft: ROGFanCurveDraft(factory: factory))
        let response = expectation(description: "fan curve write XPC reply")
        let box = CurveWireReplyBox()
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { error in
            box.set(["xpcError": error.localizedDescription])
            response.fulfill()
        } as? ROGBridgeXPCService)
        proxy.requestFanCurve(1, mode: 2, factoryRequestID: 123,
                              percentages: request.bytes.suffix(8).map { NSNumber(value: $0) }) {
            box.set($0)
            response.fulfill()
        }
        wait(for: [response], timeout: 5)
        let packet = try XCTUnwrap(box.get())
        XCTAssertNil(packet["xpcError"])
        let raw = try ROGXPCTransport.decodeFanCurveWrite(packet, request: request)
        let ack = try ROGACPIBridgeClient.decodeFanCurveSubmission(raw.reply, byteCount: raw.byteCount,
                                                                  request: request, at: Date())
        XCTAssertEqual(ack.requestID, 124)
        XCTAssertEqual(ack.request, request)
    }

    func testAnonymousXPCTransportsExactCurvePacket() throws {
        let service = CurveWireService()
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
        connection.resume()
        defer { connection.invalidate(); service.stop(); listener.invalidate() }
        let response = expectation(description: "factory curve XPC reply")
        let box = CurveWireReplyBox()
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { error in
            box.set(["xpcError": error.localizedDescription])
            response.fulfill()
        } as? ROGBridgeXPCService)
        proxy.queryFactoryFanCurve(1, mode: 2) { payload in
            box.set(payload)
            response.fulfill()
        }
        wait(for: [response], timeout: 5)
        let payload = try XCTUnwrap(box.get())
        XCTAssertNil(payload["xpcError"])
        let raw = try ROGXPCTransport.decodeFactoryCurve(payload, channel: .gpu, mode: .silent)
        let curve = try ROGACPIBridgeClient.decodeFactoryFanCurve(raw.reply, byteCount: raw.byteCount,
                                                                  channel: .gpu, mode: .silent, at: Date())
        XCTAssertEqual(curve.requestID, 123)
        XCTAssertEqual(curve.percentages, [0, 10, 20, 30, 40, 60, 80, 100])
    }
}
