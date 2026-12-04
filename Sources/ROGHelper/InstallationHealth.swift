import Foundation

enum InstallationCheckStatus: String, Sendable {
    case pass = "PASS", warning = "WARN", failure = "FAIL", skipped = "SKIP"
}

struct InstallationCheck: Equatable, Sendable {
    let status: InstallationCheckStatus
    let detail: String
}

struct InstallationHealthReport: Equatable, Sendable {
    let checks: [InstallationCheck]
    let capturedAt: Date
    let output: String

    var failureCount: Int { checks.filter { $0.status == .failure }.count }
    var warningCount: Int { checks.filter { $0.status == .warning }.count }
    var isComplete: Bool { !checks.contains { $0.status == .skipped } }
    var summary: String {
        if failureCount > 0 { return "需要处理：\(failureCount) 项失败，\(warningCount) 项警告" }
        if warningCount > 0 { return "需要处理：\(warningCount) 项警告" }
        return isComplete ? "安装检查通过（含本次能力握手）" : "本地检查通过；能力握手尚未完成"
    }

    static func parseLocal(output: String, exitStatus: Int32, at date: Date) throws -> Self {
        let lines = output.components(separatedBy: .newlines)
        guard lines.first == "ROG-Helper 安装健康检查（只读）" else {
            throw InstallationHealthError.invalidReport
        }
        let checks: [InstallationCheck] = lines.compactMap { line in
            for status in [InstallationCheckStatus.pass, .warning, .failure, .skipped] {
                let prefix = status.rawValue + "  "
                if line.hasPrefix(prefix) {
                    return InstallationCheck(status: status, detail: String(line.dropFirst(prefix.count)))
                }
            }
            return nil
        }
        // Local-only must never silently stand in for the App's own ACPI probe.
        guard checks.filter({ $0.status == .skipped }).map(\.detail)
                == ["ACPI 能力握手：仅本地检查，未调用固件"],
              lines.contains("范围：仅本地安装文件与服务；不代表 ACPI 连接或硬件策略生效。"),
              let footer = lines.last(where: { $0.hasPrefix("结果：") }) else {
            throw InstallationHealthError.invalidReport
        }
        let report = Self(checks: checks, capturedAt: date, output: output)
        let expectedStatus: Int32 = report.failureCount > 0 || report.warningCount > 0 ? 1 : 0
        let expectedFooter = report.failureCount > 0 ? "结果：FAIL（"
            : report.warningCount > 0 ? "结果：需要处理（" : "结果：PASS（"
        guard exitStatus == expectedStatus, footer.hasPrefix(expectedFooter),
              checks.contains(where: { $0.status != .skipped }) else {
            throw InstallationHealthError.invalidReport
        }
        return report
    }

    func completing(with check: InstallationCheck, at date: Date) -> Self {
        Self(checks: checks.filter { $0.status != .skipped } + [check], capturedAt: date,
             output: output + "\nGUI 当前进程能力握手：\n\(check.status.rawValue)  \(check.detail)\n")
    }
}

enum InstallationHealthError: Error, LocalizedError, Equatable {
    case resourceMissing, timedOut, outputTooLarge, invalidReport

    var errorDescription: String? {
        switch self {
        case .resourceMissing:
            return "当前 App 缺少内置健康检查资源；请使用完整打包版本，不会回退执行项目目录脚本。"
        case .timedOut:
            return "本地安装检查超时，未进入 ACPI 握手；可稍后重试。"
        case .outputTooLarge:
            return "健康检查输出超过限制，未进入 ACPI 握手。"
        case .invalidReport:
            return "健康检查报告不完整或退出状态不一致，未进入 ACPI 握手。"
        }
    }
}

protocol InstallationHealthChecking: Sendable {
    func localReport() async throws -> InstallationHealthReport
}

struct UnavailableInstallationHealthChecker: InstallationHealthChecking {
    func localReport() async throws -> InstallationHealthReport {
        throw InstallationHealthError.resourceMissing
    }
}

actor BundledInstallationHealthChecker: InstallationHealthChecking {
    private let appBundle: URL

    init(appBundle: URL) { self.appBundle = appBundle }

    func localReport() async throws -> InstallationHealthReport {
        let script = appBundle.appendingPathComponent(
            "Contents/Resources/Installation/scripts/check-installation.sh")
        let template = script.deletingLastPathComponent()
            .appendingPathComponent("com.hikaru.rog-helper.bridge.plist")
        guard appBundle.pathExtension == "app",
              FileManager.default.fileExists(atPath: script.path),
              FileManager.default.fileExists(atPath: template.path) else {
            throw InstallationHealthError.resourceMissing
        }
        // Do not inherit fixture roots, injected wrappers or a modified PATH
        // from the environment that launched the GUI.
        let environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "ROG_HELPER_APP_BUNDLE": appBundle.path,
            "ROG_EXPECT_OS_CHECK": "on",
            "ROG_HEALTH_STRICT_WARNINGS": "1",
            "ROG_HEALTH_APPLICATION_SUPPORT_ROOT": NSHomeDirectory() + "/Library/Application Support"
        ]
        return try await Task.detached {
            try InstallationHealthProcess.run(script: script, environment: environment)
        }.value
    }
}

enum InstallationHealthProcess {
    // Runs away from the main actor. A private output file avoids pipe
    // deadlocks when a child fills stdout; it is removed on every exit path.
    static func run(script: URL, environment: [String: String],
                    timeout: TimeInterval = 30, outputLimit: Int = 262_144) throws -> InstallationHealthReport {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("rog-local-health-\(UUID())")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let log = directory.appendingPathComponent("output")
        guard manager.createFile(atPath: log.path, contents: nil,
                                 attributes: [.posixPermissions: 0o600]) else {
            throw InstallationHealthError.invalidReport
        }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "--local-only"]
        process.environment = environment
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        while process.isRunning {
            if clock.now >= deadline {
                throw InstallationHealthError.timedOut
            }
            let size = (try manager.attributesOfItem(atPath: log.path)[.size] as? NSNumber)?.intValue ?? 0
            if size > outputLimit {
                throw InstallationHealthError.outputTooLarge
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        process.waitUntilExit()
        let reader = try FileHandle(forReadingFrom: log)
        defer { try? reader.close() }
        let data = try reader.read(upToCount: outputLimit + 1) ?? Data()
        guard data.count <= outputLimit else { throw InstallationHealthError.outputTooLarge }
        guard let output = String(data: data, encoding: .utf8) else {
            throw InstallationHealthError.invalidReport
        }
        return try .parseLocal(output: output, exitStatus: process.terminationStatus, at: Date())
    }
}
