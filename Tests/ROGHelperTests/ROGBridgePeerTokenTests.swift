import Foundation
import XCTest
@testable import ROGHelperd

final class ROGBridgePeerTokenTests: XCTestCase {
    func testAcceptedAnonymousConnectionBindsAuditTokenToPIDAndEUID() throws {
        let accepted = expectation(description: "listener accepted")
        let completed = expectation(description: "remote reply")
        var captured: (Int32, uid_t, audit_token_t)? = nil

        let listener = NSXPCListener.anonymous()
        let delegate = AnonymousListenerDelegate { connection in
            let (token, error) = ROGBridgePeerInspector.token(from: connection)
            XCTAssertNil(error)
            if let token {
                captured = (connection.processIdentifier, connection.effectiveUserIdentifier, token)
            }
            accepted.fulfill()
        }
        listener.delegate = delegate
        listener.resume()

        let client = NSXPCConnection(listenerEndpoint: listener.endpoint)
        client.remoteObjectInterface = NSXPCInterface(with: AnonymousPeerService.self)
        client.resume()
        let proxy = client.remoteObjectProxyWithErrorHandler { error in
            XCTFail("anonymous XPC failed: \(error)")
            completed.fulfill()
        } as! AnonymousPeerService
        proxy.ping { completed.fulfill() }

        wait(for: [accepted, completed], timeout: 5)
        let value = try XCTUnwrap(captured)
        XCTAssertEqual(Int32(bitPattern: value.2.val.5), value.0)
        XCTAssertEqual(value.2.val.1, value.1)
        XCTAssertFalse(tokenWords(value.2).allSatisfy { $0 == UInt32.max })
        client.invalidate()
        listener.invalidate()
    }

    func testCachedTokenIsStillReadableAfterClientDisconnects() throws {
        let accepted = expectation(description: "listener accepted")
        let completed = expectation(description: "remote reply")
        var retainedConnection: NSXPCConnection?

        let listener = NSXPCListener.anonymous()
        let delegate = AnonymousListenerDelegate { connection in
            retainedConnection = connection
            accepted.fulfill()
        }
        listener.delegate = delegate
        listener.resume()

        var client: NSXPCConnection? = NSXPCConnection(listenerEndpoint: listener.endpoint)
        client?.remoteObjectInterface = NSXPCInterface(with: AnonymousPeerService.self)
        client?.resume()
        let proxy = client?.remoteObjectProxyWithErrorHandler { error in
            XCTFail("anonymous XPC failed: \(error)")
            completed.fulfill()
        } as! AnonymousPeerService?
        proxy?.ping { completed.fulfill() }
        wait(for: [accepted, completed], timeout: 5)
        client?.invalidate()
        client = nil

        let first = try XCTUnwrap(ROGBridgePeerInspector.token(from: XCTUnwrap(retainedConnection)).0)
        Thread.sleep(forTimeInterval: 0.1)
        let second = try XCTUnwrap(ROGBridgePeerInspector.token(from: XCTUnwrap(retainedConnection)).0)
        XCTAssertEqual(tokenWords(first), tokenWords(second))
        listener.invalidate()
    }

    private func tokenWords(_ token: audit_token_t) -> [UInt32] {
        withUnsafeBytes(of: token) { data in
            stride(from: 0, to: data.count, by: MemoryLayout<UInt32>.size).map {
                data.loadUnaligned(fromByteOffset: $0, as: UInt32.self)
            }
        }
    }
}

@objc private protocol AnonymousPeerService {
    func ping(_ reply: @escaping () -> Void)
}

private final class AnonymousPeerServer: NSObject, AnonymousPeerService {
    func ping(_ reply: @escaping () -> Void) { reply() }
}

private final class AnonymousListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let inspect: (NSXPCConnection) -> Void

    init(inspect: @escaping (NSXPCConnection) -> Void) {
        self.inspect = inspect
    }

    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        inspect(connection)
        connection.exportedInterface = NSXPCInterface(with: AnonymousPeerService.self)
        connection.exportedObject = AnonymousPeerServer()
        connection.resume()
        return true
    }
}
