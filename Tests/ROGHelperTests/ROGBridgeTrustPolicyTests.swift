import Foundation
import XCTest
import ROGBridgePeer
@testable import ROGHelperd

final class ROGBridgeTrustPolicyTests: XCTestCase {
    private let exactHash = "0123456789abcdef0123456789abcdef01234567"

    private func policy(_ text: String) throws -> (ROGBridgeTrustPolicy, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rog-trust-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("allow")
        try text.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (ROGBridgeTrustPolicy(requiredIdentifier: "com.hikaru.rog-helper",
                                     allowListURL: url), url)
    }

    private func identity(identifier: String? = "com.hikaru.rog-helper",
                          cdhash: String? = nil,
                          pid: Int32 = 4242,
                          uid: UInt32 = 501,
                          tokenError: String? = nil) -> ROGBridgePeerIdentity {
        ROGBridgePeerIdentity(pid: pid, uid: uid, identifier: identifier, cdhash: cdhash,
                              tokenError: tokenError, copyStatus: tokenError == nil ? 0 : nil,
                              signingStatus: tokenError == nil ? 0 : nil,
                              requirementSatisfied: tokenError == nil)
    }

    func testExactCdhashIsTheOnlyWriteGate() throws {
        let (policy, _) = try policy("# comment\n\(exactHash)\n")
        XCTAssertEqual(policy.decision(for: identity(cdhash: exactHash)),
                       .fullAccess(cdhash: exactHash))
        XCTAssertEqual(policy.decision(for: identity(cdhash: "abcdefabcdefabcdefabcdefabcdefabcdefabcd")),
                       .readOnly(reason: "cdhash abcdefabcdefabcdefabcdefabcdefabcdefabcd 不在允许清单中；App 重新构建后需重新运行安装脚本"))
    }

    func testRuntimeAuditTokenSelectorHasExpectedABI() {
        XCTAssertTrue(ROGXPCConnectionAuditTokenSelectorIsUsable())
    }

    func testWildcardCannotGrantWrites() throws {
        let (policy, _) = try policy("*\n\(exactHash)\n")
        guard case .denied(let reason) = policy.decision(for: identity(cdhash: exactHash)) else {
            return XCTFail("wildcard unexpectedly authorized writes")
        }
        XCTAssertTrue(reason.contains("通配符"))
    }

    func testMissingTokenAndIdentityMismatchFailClosed() throws {
        let (policy, _) = try policy("\(exactHash)\n")
        XCTAssertTrue(policy.decision(for: identity(cdhash: exactHash, tokenError: "no token")).isDenied)
        XCTAssertTrue(policy.decision(for: identity(identifier: "not-us", cdhash: exactHash)).isDenied)
        XCTAssertTrue(policy.decision(for: identity(cdhash: nil)).isDenied)

        var token = audit_token_t(val: (getuid(), geteuid(), 20, getuid(),
                                         20, UInt32(getpid()), 0, 0))
        let valid = ROGBridgePeerInspector.identity(
            pid: getpid(), uid: geteuid(), token: token, tokenError: nil, policy: policy)
        XCTAssertNil(valid.tokenError)

        token.val.5 = UInt32(bitPattern: getpid() &+ 1)
        let wrongPID = ROGBridgePeerInspector.identity(
            pid: getpid(), uid: geteuid(), token: token, tokenError: nil, policy: policy)
        XCTAssertNotNil(wrongPID.tokenError)
        XCTAssertTrue(policy.decision(for: wrongPID).isDenied)

        token.val = (getuid(), geteuid() &+ 1, 20, getuid(),
                     20, UInt32(getpid()), 0, 0)
        let wrongEUID = ROGBridgePeerInspector.identity(
            pid: getpid(), uid: geteuid(), token: token, tokenError: nil, policy: policy)
        XCTAssertNotNil(wrongEUID.tokenError)
        XCTAssertTrue(policy.decision(for: wrongEUID).isDenied)
    }

    func testMalformedAllowListNeverFallsBackToAnotherLine() throws {
        for text in [
            "\(exactHash) trailing\n",
            "\(exactHash) \(exactHash)\n",
            "\(exactHash.uppercased())\n",
            "require-os-check on off\n",
            "require-os-check\n",
            "require-os-check on\nrequire-os-check off\n",
            "# only a comment\n",
            ""
        ] {
            let (policy, _) = try policy(text)
            let decision = policy.decision(for: identity(cdhash: exactHash))
            guard case .denied = decision else {
                XCTFail("malformed allow-list granted a write: \(text.debugDescription)")
                continue
            }
        }
    }

    func testOSCheckIsParsedStrictlyButDoesNotReplaceCdhash() throws {
        let (policy, _) = try policy("require-os-check off\n\(exactHash)\n")
        XCTAssertFalse(try policy.loadAllowList().requiresOSCodeCheck)
        XCTAssertEqual(policy.decision(for: identity(cdhash: exactHash)),
                       .fullAccess(cdhash: exactHash))
    }

    func testAdHocExactRequirementIsAcceptedAndMalformedIsRejected() {
        XCTAssertNil(ROGXPCCodeSigningRequirementSyntaxError(
            "identifier \"com.hikaru.rog-helper\" and cdhash H\"\(exactHash)\""
        ).map { String(cString: $0) })

        let malformedError = ROGXPCCodeSigningRequirementSyntaxError(
            "cdhash H\"not-hex\""
        )
        XCTAssertNotNil(malformedError)
    }
}
