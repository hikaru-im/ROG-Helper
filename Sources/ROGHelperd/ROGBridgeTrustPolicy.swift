import Foundation
import Security
import ROGBridgePeer
import ROGXPCProtocol

/// What this daemon may serve for one connection. The decision comes from the
/// peer's code signature and uid, never from anything the client sends.
enum ROGBridgeTrustDecision: Equatable, Sendable {
    case fullAccess(cdhash: String)
    case readOnly(reason: String)
    case denied(reason: String)

    var isDenied: Bool {
        if case .denied = self { return true }
        return false
    }

    var allowsWrite: Bool {
        if case .fullAccess = self { return true }
        return false
    }

    var reason: String? {
        switch self {
        case .fullAccess: return nil
        case .readOnly(let reason), .denied(let reason): return reason
        }
    }
}

/// A validated, connection-bound peer identity. The token is captured once at
/// accept time; uid comes from audit_token_to_euid, which is token word 1.
struct ROGBridgePeerIdentity: Equatable, Sendable {
    let pid: Int32
    let uid: UInt32
    let identifier: String?
    /// Present only after the token-backed code object satisfies the configured
    /// identifier requirement. Missing always means denial.
    let cdhash: String?
    let tokenError: String?
    let copyStatus: OSStatus?
    let signingStatus: OSStatus?
    let requirementSatisfied: Bool

    var description: String {
        "pid \(pid) uid \(uid) identifier \(identifier ?? "<none>") cdhash \(cdhash ?? "<none>")"
    }

    var diagnostics: String {
        if let tokenError {
            return "audit-token error=\(tokenError)"
        }
        let copy = copyStatus.map { String(format: "0x%08x", $0) } ?? "<none>"
        let signing = signingStatus.map { String(format: "0x%08x", $0) } ?? "<not attempted>"
        return "SecCodeCopyGuest status=\(copy) "
            + "SecCodeCopySigningInformation status=\(signing) "
            + "requirement=\(requirementSatisfied ? "satisfied" : "not satisfied")"
    }

    static func transportFailure(pid: Int32, uid: UInt32, reason: String) -> Self {
        ROGBridgePeerIdentity(pid: pid, uid: uid, identifier: nil, cdhash: nil,
                              tokenError: reason, copyStatus: nil, signingStatus: nil,
                              requirementSatisfied: false)
    }
}

/// Parsed allow-list. Exact cdhashes are the only write gate.
struct ROGBridgeAllowList: Equatable, Sendable {
    var cdhashes: Set<String>
    /// Requests an additional OS check on every XPC message. This is defence in
    /// depth; exact-build authorization still comes only from the cdhash set.
    var requiresOSCodeCheck: Bool

    func contains(_ cdhash: String) -> Bool {
        cdhashes.contains(cdhash.lowercased())
    }
}

enum ROGBridgeAllowListError: Error, Equatable {
    case unreadable
    case empty
    case malformed(line: Int, reason: String)
    case invalidCdhash(line: Int, value: String)
    case invalidOSCheck(line: Int, value: String)
    case duplicateKey(line: Int, key: String)

    var message: String {
        switch self {
        case .unreadable: return "允许清单不可读"
        case .empty: return "允许清单没有授权条目"
        case .malformed(let line, let reason): return "允许清单第 \(line) 行格式错误：\(reason)"
        case .invalidCdhash(let line, let value):
            return "允许清单第 \(line) 行 cdhash 无效：\(value)"
        case .invalidOSCheck(let line, let value):
            return "允许清单第 \(line) 行 require-os-check 无效：\(value)"
        case .duplicateKey(let line, let key):
            return "允许清单第 \(line) 行重复配置：\(key)"
        }
    }
}

struct ROGBridgeTrustPolicy: Sendable {
    static let defaultIdentifier = rogBridgeXPCClientIdentifier
    static let defaultAllowListPath = "/Library/PrivilegedHelperTools/com.hikaru.rog-helper.bridge.allow"

    /// If a wildcard is attempted in the file, it invalidates the whole list.
    /// There is deliberately no fallback to "unknown build can write".
    static let forbiddenWildcard = "*"

    let requiredIdentifier: String
    let allowListURL: URL

    static var standard: ROGBridgeTrustPolicy {
        ROGBridgeTrustPolicy(requiredIdentifier: defaultIdentifier,
                             allowListURL: URL(fileURLWithPath: defaultAllowListPath))
    }

    /// For an ad-hoc App, the designated requirement is its exact cdhash.
    /// Identifier-only requirements are weaker and would miss a replaced build.
    func connectionRequirement(for identity: ROGBridgePeerIdentity) -> String? {
        guard let cdhash = identity.cdhash else { return nil }
        return "identifier \"\(requiredIdentifier)\" and cdhash H\"\(cdhash)\""
    }

    static func connectionRequirementSyntaxError() -> String? {
        let sample = "identifier \"\(defaultIdentifier)\" and cdhash H\"0123456789abcdef0123456789abcdef01234567\""
        guard let error = ROGXPCCodeSigningRequirementSyntaxError(sample) else { return nil }
        return String(cString: error)
    }

    func decision(for identity: ROGBridgePeerIdentity) -> ROGBridgeTrustDecision {
        // uid 0 and ordinary user accounts are the only sane callers; every low
        // uid on macOS belongs to a system service.
        if identity.uid != 0 && identity.uid < 500 {
            return .denied(reason: "系统账号 uid=\(identity.uid) 不允许使用本服务（pid \(identity.pid)）")
        }
        guard identity.tokenError == nil else {
            return .denied(reason: "无法从当前 XPC 连接取得有效 audit token（pid \(identity.pid) uid \(identity.uid)）：\(identity.tokenError ?? "unknown")")
        }
        guard identity.identifier == requiredIdentifier else {
            return .denied(reason: "调用者标识 \(identity.identifier ?? "<none>")，要求 \(requiredIdentifier)（pid \(identity.pid)）")
        }
        guard let cdhash = identity.cdhash else {
            return .denied(reason: "调用者签名未通过 identifier+cdhash 校验（pid \(identity.pid) uid \(identity.uid)）")
        }
        let allowList: ROGBridgeAllowList
        do {
            allowList = try loadAllowList()
        } catch let error as ROGBridgeAllowListError {
            return .denied(reason: "\(error.message)；写入保持关闭")
        } catch {
            return .denied(reason: "允许清单读取失败；写入保持关闭")
        }
        guard allowList.contains(cdhash) else {
            return .readOnly(reason: "cdhash \(cdhash) 不在允许清单中；App 重新构建后需重新运行安装脚本")
        }
        return .fullAccess(cdhash: cdhash)
    }

    /// The allow-list format is intentionally small and strict:
    /// - `# ...` comments or blank lines
    /// - one exact lowercase 40-hex cdhash per line
    /// - exactly `require-os-check on|off` (accepted, not used for authorization)
    /// Anything else is a refusal. In particular, wildcards never grant writes.
    func loadAllowList() throws -> ROGBridgeAllowList {
        let text: String
        do {
            text = try String(contentsOf: allowListURL, encoding: .utf8)
        } catch {
            throw ROGBridgeAllowListError.unreadable
        }

        var parsedCdhashes = Set<String>()
        var sawOSCheck = false
        var requiresOSCheck = false

        for (index, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            let lineNumber = index + 1
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }

            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if parts[0] == "require-os-check" {
                guard !sawOSCheck else {
                    throw ROGBridgeAllowListError.duplicateKey(line: lineNumber, key: "require-os-check")
                }
                sawOSCheck = true
                guard parts.count == 2, ["on", "off"].contains(parts[1].lowercased()) else {
                    throw ROGBridgeAllowListError.invalidOSCheck(
                        line: lineNumber, value: parts.dropFirst().joined(separator: " "))
                }
                requiresOSCheck = parts[1].lowercased() == "on"
                continue
            }

            guard parts.count == 1 else {
                throw ROGBridgeAllowListError.malformed(line: lineNumber, reason: "每行最多一个 cdhash")
            }
            let candidate = parts[0]
            if candidate == Self.forbiddenWildcard {
                throw ROGBridgeAllowListError.malformed(line: lineNumber,
                                                        reason: "不允许通配符 *；写入需要精确 cdhash")
            }
            guard candidate.utf8.count == 40,
                  candidate.utf8.allSatisfy({ byte in
                      (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                          || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
                  }) else {
                throw ROGBridgeAllowListError.invalidCdhash(line: lineNumber, value: candidate)
            }
            parsedCdhashes.insert(candidate)
        }

        guard !parsedCdhashes.isEmpty else { throw ROGBridgeAllowListError.empty }
        return ROGBridgeAllowList(cdhashes: parsedCdhashes,
                                  requiresOSCodeCheck: requiresOSCheck)
    }
}

/// Reads a peer's signing identity from its connection audit token. A bare PID
/// is not sufficient: PID reuse and the gap between accept and inspection make
/// that a different identity than the message sender.
enum ROGBridgePeerInspector {
    static func applyCodeSigningRequirement(
        _ expression: String,
        to connection: NSXPCConnection
    ) -> String? {
        var error: UnsafePointer<CChar>?
        let accepted = expression.withCString { text in
            ROGXPCConnectionApplyCodeSigningRequirement(
                Unmanaged.passUnretained(connection).toOpaque(), text, &error
            )
        }
        guard !accepted else { return nil }
        return error.map { String(cString: $0) } ?? "code-signing requirement rejected"
    }

    static func requirement(_ policy: ROGBridgeTrustPolicy) -> SecRequirement? {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(("identifier \"\(policy.requiredIdentifier)\"") as CFString, [],
                                             &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    static func token(from connection: NSXPCConnection) -> (audit_token_t?, String?) {
        var values = [UInt32](repeating: 0, count: 8)
        var failure: UnsafePointer<CChar>?
        let ok = values.withUnsafeMutableBufferPointer { buffer in
            ROGXPCConnectionCopyAuditToken(Unmanaged.passUnretained(connection).toOpaque(),
                                           buffer.baseAddress, &failure)
        }
        guard ok else {
            return (nil, failure.map { String(cString: $0) } ?? "audit token unavailable")
        }
        let token = audit_token_t(val: (values[0], values[1], values[2], values[3],
                                         values[4], values[5], values[6], values[7]))
        return (token, nil)
    }

    static func identity(pid: Int32, uid: UInt32, token: audit_token_t?,
                         tokenError: String?, policy: ROGBridgeTrustPolicy) -> ROGBridgePeerIdentity {
        guard tokenError == nil, let token else {
            return .transportFailure(pid: pid, uid: uid,
                                     reason: tokenError ?? "audit token unavailable")
        }
        let tokenPID = Int32(bitPattern: token.val.5)
        let tokenUID = UInt32(audit_token_to_euid(token))
        guard tokenPID == pid, tokenUID == uid else {
            return .transportFailure(
                pid: pid, uid: uid,
                reason: "audit token 身份不一致（token pid \(tokenPID) uid \(tokenUID)）")
        }

        let tokenData = withUnsafeBytes(of: token) { Data($0) }
        guard tokenData.count == MemoryLayout<audit_token_t>.size else {
            return .transportFailure(pid: pid, uid: uid, reason: "audit token 长度错误")
        }
        let attributes: [String: Any] = [kSecGuestAttributeAudit as String: tokenData]
        var code: SecCode?
        let copyStatus = SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code)
        guard copyStatus == errSecSuccess, let code else {
            return ROGBridgePeerIdentity(pid: pid, uid: uid, identifier: nil, cdhash: nil,
                                         tokenError: nil, copyStatus: copyStatus,
                                         signingStatus: nil, requirementSatisfied: false)
        }
        let (information, signingStatus) = signingInformation(of: code)
        let identifier = information?[kSecCodeInfoIdentifier as String] as? String
        let satisfied = requirement(policy).map { SecCodeCheckValidity(code, [], $0) == errSecSuccess } ?? false
        return ROGBridgePeerIdentity(pid: pid, uid: uid, identifier: identifier,
                                     cdhash: satisfied ? cdhash(in: information) : nil,
                                     tokenError: nil, copyStatus: copyStatus,
                                     signingStatus: signingStatus, requirementSatisfied: satisfied)
    }

    /// Diagnostic only: inspect an already-running PID. Never use this result to
    /// authorize an XPC connection.
    static func diagnosticIdentity(pid: Int32, uid: UInt32,
                                   policy: ROGBridgeTrustPolicy) -> ROGBridgePeerIdentity {
        let attributes: [String: Any] = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        var code: SecCode?
        let copyStatus = SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code)
        guard copyStatus == errSecSuccess, let code else {
            return ROGBridgePeerIdentity(pid: pid, uid: uid, identifier: nil, cdhash: nil,
                                         tokenError: nil, copyStatus: copyStatus,
                                         signingStatus: nil, requirementSatisfied: false)
        }
        let (information, signingStatus) = signingInformation(of: code)
        let identifier = information?[kSecCodeInfoIdentifier as String] as? String
        let satisfied = requirement(policy).map { SecCodeCheckValidity(code, [], $0) == errSecSuccess } ?? false
        return ROGBridgePeerIdentity(pid: pid, uid: uid, identifier: identifier,
                                     cdhash: satisfied ? cdhash(in: information) : nil,
                                     tokenError: nil, copyStatus: copyStatus,
                                     signingStatus: signingStatus, requirementSatisfied: satisfied)
    }

    private static func signingInformation(of code: SecCode) -> ([String: Any]?, OSStatus?) {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            return (nil, nil)
        }
        var information: CFDictionary?
        let status = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                                  &information)
        guard status == errSecSuccess, let information else { return (nil, status) }
        return (information as? [String: Any], status)
    }

    private static func cdhash(in information: [String: Any]?) -> String? {
        if let unique = information?[kSecCodeInfoUnique as String] as? Data, !unique.isEmpty {
            return unique.map { String(format: "%02x", $0) }.joined()
        }
        if let hashes = information?[kSecCodeInfoCdHashes as String] as? [Data], let first = hashes.first {
            return first.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }
}
