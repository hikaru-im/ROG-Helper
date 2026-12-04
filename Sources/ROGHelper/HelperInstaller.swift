import Foundation

enum HelperInstallError: Error, LocalizedError, Equatable {
    case cancelled
    case resourceMissing
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "已取消"
        case .resourceMissing: return "当前 App 缺少内置安装程序，请使用完整打包版本。"
        case .failed(let message): return message
        }
    }
}

protocol HelperInstalling: Sendable {
    /// Installs or updates the helper for this exact App build. Throws
    /// `.cancelled` when the user dismisses the administrator prompt.
    func install() async throws
}

struct UnavailableHelperInstaller: HelperInstalling {
    func install() async throws { throw HelperInstallError.resourceMissing }
}

/// Runs the App's own signed `install-helper.sh` through the standard macOS
/// administrator prompt. The script only installs the bundle that contains it.
struct BundledHelperInstaller: HelperInstalling {
    let appBundle: URL

    static let scriptPath = "Contents/Resources/Installation/scripts/install-helper.sh"

    /// Paths and user name are passed as arguments and quoted by AppleScript,
    /// never spliced into the shell command text.
    static let appleScript = [
        "on run argv",
        "do shell script \"ROG_REQUIRE_OS_CHECK=on ROG_HELPER_INVOKING_USER=\" & quoted form of (item 2 of argv) & \" /bin/sh \" & quoted form of (item 1 of argv) with prompt \"ROG-Helper 要安装性能 helper。\" with administrator privileges",
        "end run"
    ]

    func install() async throws {
        let script = appBundle.appendingPathComponent(Self.scriptPath)
        guard appBundle.pathExtension == "app",
              FileManager.default.isExecutableFile(atPath: "/usr/bin/osascript"),
              FileManager.default.fileExists(atPath: script.path) else {
            throw HelperInstallError.resourceMissing
        }
        let user = NSUserName()
        try await Task.detached {
            try Self.run(script: script.path, user: user)
        }.value
    }

    private static func run(script: String, user: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = appleScript.flatMap { ["-e", $0] } + [script, user]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return }
        throw failure(from: String(decoding: data, as: UTF8.self))
    }

    /// osascript reports `…execution error: <script output> (<code>)`.
    static func failure(from output: String) -> HelperInstallError {
        if output.contains("(-128)") { return .cancelled }
        var body = output
        if let range = body.range(of: "execution error: ") { body = String(body[range.upperBound...]) }
        let lines = body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let line = lines.first { $0.hasPrefix("严重：") }
            ?? lines.first { $0.hasPrefix("错误：") }
            ?? lines.first
            ?? "安装程序异常退出"
        let trimmed = line.replacingOccurrences(of: #"\s*\(-?\d+\)$"#, with: "", options: .regularExpression)
        return .failed(String(trimmed.prefix(240)))
    }
}
