import Foundation
import XCTest
@testable import ROGHelper

final class InstallationHealthScriptTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rog-health-script-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func runHealth(_ environment: [String: String] = [:], arguments: [String] = []) throws -> (Int32, String) {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/check-installation.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: output, as: UTF8.self))
    }

    private func runProcess(
        executable: String = "/bin/sh",
        arguments: [String],
        environment: [String: String] = [:]
    ) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    private func makePaths() throws -> (system: URL, helper: URL, allow: URL, plist: URL) {
        let system = root.appendingPathComponent("system", isDirectory: true)
        let helperDir = system.appendingPathComponent("Library/PrivilegedHelperTools", isDirectory: true)
        let launchDir = system.appendingPathComponent("Library/LaunchDaemons", isDirectory: true)
        try FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchDir, withIntermediateDirectories: true)
        let helper = helperDir.appendingPathComponent("rog-helperd")
        try Data("helper".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        try Data("require-os-check on\n0123456789abcdef0123456789abcdef01234567\n".utf8)
            .write(to: allow)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: allow.path)
        let plist = launchDir.appendingPathComponent("com.hikaru.rog-helper.bridge.plist")
        try Data("plist".utf8).write(to: plist)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plist.path)
        return (system, helper, allow, plist)
    }

    private func fixtureEnvironment(
        system: URL,
        app: String,
        projectRoot: URL? = nil,
        applicationSupportRoot: URL? = nil
    ) -> [String: String] {
        [
            "ROG_HEALTH_SYSTEM_ROOT": system.path,
            "ROG_HEALTH_PROJECT_ROOT": (projectRoot ?? self.projectRoot).path,
            "ROG_HEALTH_APPLICATION_SUPPORT_ROOT":
                (applicationSupportRoot
                    ?? root.appendingPathComponent("Application Support", isDirectory: true)).path,
            "ROG_HEALTH_SKIP_CAPABILITY": "1",
            "ROG_HEALTH_LAUNCH_DOMAIN": "fixture",
            "ROG_HELPER_APP_BUNDLE": app
        ]
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "InstallationHealthScriptTests", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey:
                                        "\(executable) failed: \(String(decoding: output, as: UTF8.self))"])
        }
        return String(decoding: output, as: UTF8.self)
    }

    private var projectRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func makeFixtureApp(version: String = "0.2.6", build: String = "8") throws -> URL {
        let app = root.appendingPathComponent("App", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let executableDirectory = contents.appendingPathComponent("MacOS", isDirectory: true)
        let helperDirectory = contents.appendingPathComponent("Library/PrivilegedHelperTools", isDirectory: true)
        try FileManager.default.createDirectory(at: executableDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helperDirectory, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.hikaru.rog-helper",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "CFBundleExecutable": "rog-helper"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executableDirectory.appendingPathComponent("rog-helper"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executableDirectory.appendingPathComponent("rog-helper").path)
        try Data("helper".utf8).write(to: helperDirectory.appendingPathComponent("rog-helperd"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: helperDirectory.appendingPathComponent("rog-helperd").path)
        return app
    }

    private func copyFixtureAppToProjectPath(
        _ app: URL,
        projectRoot: URL
    ) throws -> URL {
        let projectApp = projectRoot.appendingPathComponent("ROG-Helper.app").standardizedFileURL
        if FileManager.default.fileExists(atPath: projectApp.path) {
            try FileManager.default.removeItem(at: projectApp)
        }
        try FileManager.default.copyItem(at: app, to: projectApp)
        return projectApp
    }

    private func makePassingFixture()
        throws -> (system: URL, app: URL, projectRoot: URL, applicationSupportRoot: URL) {
        let paths = try makePaths()
        let app = try makeFixtureApp()
        let executable = app.appendingPathComponent("Contents/MacOS/rog-helper")
        try FileManager.default.removeItem(at: executable)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let bundledHelper = app.appendingPathComponent(
            "Contents/Library/PrivilegedHelperTools/rog-helperd")
        _ = try run("/usr/bin/codesign", [
            "--force", "--sign", "-",
            "--identifier", "com.hikaru.rog-helper.bridge.helper",
            bundledHelper.path
        ])
        try FileManager.default.removeItem(at: paths.helper)
        try FileManager.default.copyItem(at: bundledHelper, to: paths.helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: paths.helper.path)

        _ = try run("/usr/bin/codesign",
                    ["--force", "--sign", "-", app.path])
        let signature = try run("/usr/bin/codesign", ["-dvvv", app.path])
        let cdhash = try XCTUnwrap(
            signature.split(separator: "\n")
                .first(where: { $0.hasPrefix("CDHash=") })?
                .dropFirst("CDHash=".count),
            "signed fixture App has no cdhash")
        let allowlist = """
        # ROG-Helper 0.2.6 build 8; exact cdhash only.
        require-os-check on
        \(cdhash)

        """
        try Data(allowlist.utf8).write(to: paths.allow)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: paths.allow.path)

        let fixtureProject = root.appendingPathComponent("fixture project", isDirectory: true)
        let scripts = fixtureProject.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let template = projectRoot.appendingPathComponent(
            "scripts/com.hikaru.rog-helper.bridge.plist")
        let fixtureTemplate = scripts.appendingPathComponent(template.lastPathComponent)
        try FileManager.default.copyItem(at: template, to: fixtureTemplate)
        _ = try run("/usr/libexec/PlistBuddy",
                    ["-c", "Set :ProgramArguments:0 \(paths.helper.path)", fixtureTemplate.path])
        try FileManager.default.removeItem(at: paths.plist)
        try FileManager.default.copyItem(at: fixtureTemplate, to: paths.plist)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: paths.plist.path)

        return (paths.system, app, fixtureProject,
                root.appendingPathComponent("Application Support With Spaces", isDirectory: true))
    }

    private func writeAudit(
        _ value: String, applicationSupportRoot: URL
    ) throws -> URL {
        let directory = applicationSupportRoot.appendingPathComponent(
            "ROG-Helper", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("fan-write-audit.json")
        try Data(value.utf8).write(to: file)
        return file
    }

    func testScriptSyntaxAndInvalidLimits() throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/check-installation.sh")
        let syntax = Process()
        syntax.executableURL = URL(fileURLWithPath: "/bin/sh")
        syntax.arguments = ["-n", script.path]
        try syntax.run()
        syntax.waitUntilExit()
        XCTAssertEqual(syntax.terminationStatus, 0)

        let (badRootStatus, badRootOutput) = try runHealth(
            ["ROG_HEALTH_SYSTEM_ROOT": root.path, "ROG_HEALTH_SKIP_CAPABILITY": "0"])
        XCTAssertEqual(badRootStatus, 2)
        XCTAssertTrue(badRootOutput.contains("隔离测试"))

        let (badExpectedStatus, _) = try runHealth(["ROG_EXPECT_OS_CHECK": "ON"])
        XCTAssertEqual(badExpectedStatus, 2)

        let (badStrictStatus, badStrictOutput) = try runHealth(
            ["ROG_HEALTH_STRICT_WARNINGS": "yes"])
        XCTAssertEqual(badStrictStatus, 2)
        XCTAssertTrue(badStrictOutput.contains("ROG_HEALTH_STRICT_WARNINGS"))
    }

    func testBuildAndInstallScriptsHaveValidShellSyntax() throws {
        for name in ["build-app.sh", "scripts/install-helper.sh",
                     "scripts/uninstall-helper.sh", "scripts/helper-path-safety.sh"] {
            let syntax = Process()
            syntax.executableURL = URL(fileURLWithPath: "/bin/sh")
            syntax.arguments = ["-n", projectRoot.appendingPathComponent(name).path]
            try syntax.run()
            syntax.waitUntilExit()
            XCTAssertEqual(syntax.terminationStatus, 0, name)
        }
    }

    func testInstallerPreflightNeedsNoRootAndAcceptsSignedCandidate() throws {
        let fixture = try makePassingFixture()
        let script = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "--preflight"]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "ROG_HELPER_APP_BUNDLE": fixture.app.path,
            "ROG_REQUIRE_OS_CHECK": "on"
        ]) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, text)
        XCTAssertTrue(text.contains("预检通过（未修改任何系统文件）"), text)
        XCTAssertTrue(text.contains("0.2.6 build 8"), text)
        XCTAssertTrue(text.contains("com.hikaru.rog-helper.bridge.helper"), text)
        XCTAssertTrue(text.contains("os-check  : on"), text)
    }

    func testInstallerPreflightRejectsUnsignedHelperBeforeInstallation() throws {
        let fixture = try makePassingFixture()
        let helper = fixture.app.appendingPathComponent(
            "Contents/Library/PrivilegedHelperTools/rog-helperd")
        _ = try run("/usr/bin/codesign", ["--remove-signature", helper.path])
        let script = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "--preflight"]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "ROG_HELPER_APP_BUNDLE": fixture.app.path
        ]) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 1, text)
        XCTAssertTrue(text.contains("helper 缺失独立签名或签名无效"), text)
    }

    func testInstallerRejectsAppBundleWithoutBundledHelper() throws {
        let app = try makeFixtureApp()
        _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        try FileManager.default.removeItem(at: app.appendingPathComponent(
            "Contents/Library/PrivilegedHelperTools/rog-helperd"))
        let script = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(
            arguments: [script.path, "--preflight"],
            environment: ["ROG_HELPER_APP_BUNDLE": app.path])
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("不会回退到 .build"), output)
    }

    private func makeInstallerFixture(previousInstall: Bool)
        throws -> (fixture: (system: URL, app: URL, projectRoot: URL, applicationSupportRoot: URL),
                   installRoot: URL, launchctl: URL, backupRoot: URL) {
        let fixture = try makePassingFixture()
        let passingHealth = fixture.projectRoot.appendingPathComponent(
            "scripts/fixture-health-pass.sh")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: passingHealth)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: passingHealth.path)
        let installRoot = root.appendingPathComponent("installer-root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: installRoot.appendingPathComponent("Library/PrivilegedHelperTools"),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: installRoot.appendingPathComponent("Library/LaunchDaemons"),
            withIntermediateDirectories: true)
        _ = try copyFixtureAppToProjectPath(
            fixture.app, projectRoot: installRoot)
        let launchctl = root.appendingPathComponent("fake-launchctl")
        let launchState = root.appendingPathComponent("fake-launchctl-running")
        let script = """
        #!/bin/sh
        set -eu
        state="\(launchState.path)"
        case "${1:-}" in
            print)
                test -f "$state"
                echo " state = running"
                ;;
            bootout)
                rm -f "$state"
                exit 0
                ;;
            bootstrap)
                test -f "$3"
                : > "$state"
                ;;
            kickstart)
                test -f "$state"
                ;;
            *) exit 2 ;;
        esac
        """
        try Data(script.utf8).write(to: launchctl)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: launchctl.path)
        let backupRoot = root.appendingPathComponent("installer-backups", isDirectory: true)

        if previousInstall {
            let helperDir = installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
            let launchDir = installRoot.appendingPathComponent("Library/LaunchDaemons")
            try Data("previous helper".utf8).write(to: helperDir.appendingPathComponent("rog-helperd"))
            try Data("require-os-check on\n0123456789abcdef0123456789abcdef01234567\n".utf8)
                .write(to: helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow"))
            try Data("previous plist".utf8).write(to: launchDir.appendingPathComponent(
                "com.hikaru.rog-helper.bridge.plist"))
            try Data().write(to: launchState)
        }
        return (fixture, installRoot, launchctl, backupRoot)
    }

    private func makeExecutableScript(_ source: String, name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(source.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func waitForFile(_ file: URL, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: file.path) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private func installerEnvironment(
        _ candidate: (fixture: (system: URL, app: URL, projectRoot: URL, applicationSupportRoot: URL),
                      installRoot: URL, launchctl: URL, backupRoot: URL),
        appBundle: URL? = nil,
        requireOSCheck: String = "on"
    ) -> [String: String] {
        let projectApp = candidate.installRoot.appendingPathComponent("ROG-Helper.app")
            .standardizedFileURL
        return [
            "ROG_HELPER_FIXTURE_ROOT": candidate.installRoot.path,
            "ROG_HELPER_FIXTURE_LAUNCHCTL": candidate.launchctl.path,
            "ROG_HELPER_FIXTURE_HEALTH_SCRIPT": candidate.fixture.projectRoot
                .appendingPathComponent("scripts/fixture-health-pass.sh").path,
            "ROG_HELPER_BACKUP_ROOT": candidate.backupRoot.path,
            "ROG_HELPER_APP_BUNDLE": (appBundle?.standardizedFileURL ?? projectApp).path,
            "ROG_REQUIRE_OS_CHECK": requireOSCheck
        ]
    }

    func testInstallerFreshFixtureWritesExactSignedFilesAndBackupState() throws {
        let candidate = try makeInstallerFixture(previousInstall: false)
        let script = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(
            arguments: [script.path],
            environment: installerEnvironment(candidate))
        XCTAssertEqual(status, 0, output)

        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: helper.path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: allow.path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plist.path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent("state").path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent("rog-helperd").path), output)
        let allowText = try String(contentsOf: allow, encoding: .utf8)
        XCTAssertTrue(allowText.contains("require-os-check on"), allowText)
        XCTAssertTrue(allowText.contains(
            "from \(candidate.installRoot.appendingPathComponent("ROG-Helper.app").path)"),
            allowText)
    }

    func testInstallerRollsBackEveryManagedFileWhenLaunchdFails() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)

        let failingLaunchctl = root.appendingPathComponent("failing-launchctl")
        let failedOnce = root.appendingPathComponent("bootstrap-failed-once")
        let script = """
        #!/bin/sh
        if [ "${1:-}" = bootstrap ] && [ ! -f '\(failedOnce.path)' ]; then
            : > '\(failedOnce.path)'
            exit 1
        fi
        exec '\(candidate.launchctl.path)' "$@"
        """
        try Data(script.utf8).write(to: failingLaunchctl)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: failingLaunchctl.path)
        var environment = installerEnvironment(candidate)
        environment["ROG_HELPER_FIXTURE_LAUNCHCTL"] = failingLaunchctl.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(arguments: [installer.path], environment: environment)

        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("launchd bootstrap 失败"), output)
        XCTAssertTrue(output.contains("已自动恢复"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent("rog-helperd").path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent(
                "com.hikaru.rog-helper.bridge.allow").path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent(
                "com.hikaru.rog-helper.bridge.plist").path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            root.appendingPathComponent("fake-launchctl-running").path), output)
    }

    func testInstallerRejectsFixturePointedAtSystemLibrary() throws {
        let fixture = try makePassingFixture()
        let launchctl = root.appendingPathComponent("noop-launchctl")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launchctl)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: launchctl.path)
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(
            arguments: [installer.path],
            environment: [
                "ROG_HELPER_FIXTURE_ROOT": "/Library",
                "ROG_HELPER_FIXTURE_LAUNCHCTL": launchctl.path,
                "ROG_HELPER_APP_BUNDLE": fixture.app.path
            ])
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("必须位于临时目录"), output)
    }

    func testInstallerRollsBackWhenPostInstallHealthFails() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)

        let health = root.appendingPathComponent("forced-failing-health")
        try Data("#!/bin/sh\necho forced-health-failure >&2\nexit 1\n".utf8).write(to: health)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: health.path)
        var env = installerEnvironment(candidate)
        env["ROG_HELPER_FIXTURE_HEALTH_SCRIPT"] = health.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(arguments: [installer.path], environment: env)

        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("forced-health-failure"), output)
        XCTAssertTrue(output.contains("安装健康检查失败"), output)
        XCTAssertTrue(output.contains("已自动恢复安装前"), output)
        XCTAssertFalse(output.contains("已安装 com.hikaru.rog-helper.bridge"), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent(".completed").path), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
    }

    func testInstallerResolvesInvokingUserAuditRootForHealthCheck() throws {
        let script = try String(contentsOf: projectRoot.appendingPathComponent(
            "scripts/install-helper.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("invoking_user=${SUDO_USER:-${ROG_HELPER_INVOKING_USER:-$(id -un)}}"))
        XCTAssertTrue(script.contains("NFSHomeDirectory"))
        XCTAssertTrue(script.contains(
            #"audit_root="$invoking_home/Library/Application Support""#))
        XCTAssertTrue(script.contains(
            #"ROG_HEALTH_APPLICATION_SUPPORT_ROOT="$audit_root""#))
        XCTAssertTrue(script.contains("ROG_HEALTH_STRICT_WARNINGS=1"))
        XCTAssertFalse(script.contains("提示：外部 App 尚未安装到项目路径"))
    }

    /// Builds the layout `build-app.sh` ships: the installer inside the App it installs.
    private func embedInstaller(in app: URL) throws -> URL {
        let scripts = app.appendingPathComponent("Contents/Resources/Installation/scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        for name in ["install-helper.sh", "helper-path-safety.sh", "check-installation.sh",
                     "com.hikaru.rog-helper.bridge.plist"] {
            try FileManager.default.copyItem(at: projectRoot.appendingPathComponent("scripts/\(name)"),
                                             to: scripts.appendingPathComponent(name))
        }
        _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return scripts.appendingPathComponent("install-helper.sh")
    }

    func testBundledInstallerInstallsTheAppThatContainsIt() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let app = candidate.installRoot.appendingPathComponent("ROG-Helper.app")
        let installer = try embedInstaller(in: app)
        var environment = installerEnvironment(candidate)
        environment.removeValue(forKey: "ROG_HELPER_APP_BUNDLE")
        environment["ROG_HELPER_INVOKING_USER"] = NSUserName()
        let (status, output) = try runProcess(arguments: [installer.path], environment: environment)
        XCTAssertEqual(status, 0, output)

        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let installed = try Data(contentsOf: helperDir.appendingPathComponent("rog-helperd"))
        let bundled = try Data(contentsOf: app.appendingPathComponent(
            "Contents/Library/PrivilegedHelperTools/rog-helperd"))
        XCTAssertEqual(installed, bundled)
        let allowText = try String(contentsOf: helperDir.appendingPathComponent(
            "com.hikaru.rog-helper.bridge.allow"), encoding: .utf8)
        let signature = try run("/usr/bin/codesign", ["-dvvv", app.path])
        let cdhash = try XCTUnwrap(signature.split(separator: "\n")
            .first { $0.hasPrefix("CDHash=") }?.dropFirst("CDHash=".count))
        XCTAssertTrue(allowText.contains(String(cdhash)), allowText)
        XCTAssertTrue(allowText.contains("require-os-check on"), allowText)
        // Backups never land inside the signed bundle.
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent("state").path), output)
        _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

    func testBundledInstallerRefusesADifferentApp() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let app = candidate.installRoot.appendingPathComponent("ROG-Helper.app")
        let installer = try embedInstaller(in: app)
        let helper = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools/rog-helperd")
        let previousHelper = try Data(contentsOf: helper)
        let (status, output) = try runProcess(
            arguments: [installer.path],
            environment: installerEnvironment(candidate, appBundle: candidate.fixture.app))
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("只安装其所在的 App"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.backupRoot.path), output)
    }

    func testInstallerRejectsExternalAppAfterPreflight() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")

        let (status, output) = try runProcess(
            arguments: [installer.path],
            environment: installerEnvironment(
                candidate, appBundle: candidate.fixture.app))
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("真实安装只接受项目路径 App"), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.backupRoot.path), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
    }

    func testInstallerRollsBackWhenHelperChownFails() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)
        let failingChown = try makeExecutableScript(
            "#!/bin/sh\nexit 1\n", name: "failing-chown")
        var environment = installerEnvironment(candidate)
        environment["ROG_HELPER_FIXTURE_CHOWN"] = failingChown.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(
            arguments: [installer.path], environment: environment)

        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("设置 helper 所有者失败"), output)
        XCTAssertTrue(output.contains("已自动恢复安装前"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent(".completed").path), output)
    }

    func testInstallerRollsBackWhenLaunchdPlistChownFails() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)
        let invocationCount = root.appendingPathComponent("chown-invocation-count")
        let failingChown = try makeExecutableScript("""
        #!/bin/sh
        count=0
        test ! -f '\(invocationCount.path)' || count=$(cat '\(invocationCount.path)')
        count=$((count + 1))
        printf '%s\n' "$count" > '\(invocationCount.path)'
        test "$count" -ne 2
        """, name: "fail-second-chown")
        var environment = installerEnvironment(candidate)
        environment["ROG_HELPER_FIXTURE_CHOWN"] = failingChown.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(
            arguments: [installer.path], environment: environment)

        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("设置 launchd plist 所有者失败"), output)
        XCTAssertTrue(output.contains("已自动恢复安装前"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent(".completed").path), output)
    }

    func testInstallerRollsBackWhenAllowlistChmodFails() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)
        let failingChmod = try makeExecutableScript(
            "#!/bin/sh\nexit 1\n", name: "failing-allowlist-chmod")
        var environment = installerEnvironment(candidate)
        environment["ROG_HELPER_FIXTURE_ALLOW_CHMOD"] = failingChmod.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(
            arguments: [installer.path], environment: environment)

        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("设置临时允许清单权限失败"), output)
        XCTAssertTrue(output.contains("已自动恢复安装前"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent(".completed").path), output)
    }

    func testInstallerRollsBackWhenAllowlistChownFails() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)
        let invocationCount = root.appendingPathComponent("allow-chown-invocation-count")
        let failingChown = try makeExecutableScript("""
        #!/bin/sh
        count=0
        test ! -f '\(invocationCount.path)' || count=$(cat '\(invocationCount.path)')
        count=$((count + 1))
        printf '%s\n' "$count" > '\(invocationCount.path)'
        test "$count" -ne 3
        """, name: "fail-third-chown")
        var environment = installerEnvironment(candidate)
        environment["ROG_HELPER_FIXTURE_CHOWN"] = failingChown.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(
            arguments: [installer.path], environment: environment)

        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("设置临时允许清单所有者失败"), output)
        XCTAssertTrue(output.contains("已自动恢复安装前"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent(".completed").path), output)
    }

    func testInstallerRestoresManagedFilesWhenTerminatedDuringHealthCheck() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let helperDir = candidate.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = candidate.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)
        let marker = root.appendingPathComponent("health-check-started")
        let health = try makeExecutableScript(
            "#!/bin/sh\n: > '\(marker.path)'\nsleep 5\nexit 0\n",
            name: "blocking-health")
        var environment = installerEnvironment(candidate)
        environment["ROG_HELPER_FIXTURE_HEALTH_SCRIPT"] = health.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [installer.path]
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()

        // Signing verification on a loaded CI machine can exceed the generic
        // five-second helper timeout before the fixture health script starts.
        let reachedHealthCheck = waitForFile(marker, timeout: 30)
        if reachedHealthCheck {
            process.terminate()
        }
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: outputData, as: UTF8.self)
        XCTAssertTrue(reachedHealthCheck, "installer never reached fixture health check")
        XCTAssertEqual(process.terminationStatus, 1, output)
        XCTAssertTrue(output.contains("安装被 TERM 信号中断"), output)
        XCTAssertTrue(output.contains("已自动恢复安装前"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            candidate.backupRoot.appendingPathComponent(".completed").path), output)
    }

    private func makeUninstallFixture()
        throws -> (installRoot: URL, launchctl: URL, state: URL, backupRoot: URL) {
        let installRoot = root.appendingPathComponent("uninstall-root", isDirectory: true)
        let helperDir = installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let launchDir = installRoot.appendingPathComponent("Library/LaunchDaemons")
        try FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchDir, withIntermediateDirectories: true)
        try Data("installed helper".utf8).write(to: helperDir.appendingPathComponent("rog-helperd"))
        try Data("require-os-check on\n0123456789abcdef0123456789abcdef01234567\n".utf8)
            .write(to: helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow"))
        try Data("installed plist".utf8).write(to: launchDir.appendingPathComponent(
            "com.hikaru.rog-helper.bridge.plist"))

        let state = root.appendingPathComponent("uninstall-service-running")
        try Data().write(to: state)
        let launchctl = try makeExecutableScript("""
        #!/bin/sh
        set -eu
        state="\(state.path)"
        case "${1:-}" in
            print)
                test -f "$state"
                echo " state = running"
                ;;
            bootout)
                rm -f "$state"
                ;;
            bootstrap)
                test -f "$3"
                : > "$state"
                ;;
            kickstart)
                test -f "$state"
                ;;
            *) exit 2 ;;
        esac
        """, name: "uninstall-launchctl")
        return (
            installRoot,
            launchctl,
            state,
            root.appendingPathComponent("uninstall-backup", isDirectory: true)
        )
    }

    func testUninstallFixtureBacksUpAndRemovesManagedFiles() throws {
        let fixture = try makeUninstallFixture()
        let helperDir = fixture.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let plist = fixture.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let uninstaller = projectRoot.appendingPathComponent("scripts/uninstall-helper.sh")
        let (status, output) = try runProcess(
            arguments: [uninstaller.path],
            environment: [
                "ROG_HELPER_FIXTURE_ROOT": fixture.installRoot.path,
                "ROG_HELPER_FIXTURE_LAUNCHCTL": fixture.launchctl.path,
                "ROG_HELPER_FIXTURE_REMOVE_CMD": "/bin/rm",
                "ROG_HELPER_UNINSTALL_BACKUP_ROOT": fixture.backupRoot.path
            ])

        XCTAssertEqual(status, 0, output)
        XCTAssertTrue(output.contains("已移除 com.hikaru.rog-helper.bridge"), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            helperDir.appendingPathComponent("rog-helperd").path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow").path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist.path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent("rog-helperd").path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(
                "com.hikaru.rog-helper.bridge.allow").path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(
                "com.hikaru.rog-helper.bridge.plist").path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent("state").path), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(".completed").path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(".pending").path), output)
    }

    func testUninstallFixtureRestoresPartialRemovalAndService() throws {
        let fixture = try makeUninstallFixture()
        let helperDir = fixture.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = fixture.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)
        let partialRemove = try makeExecutableScript("""
        #!/bin/sh
        case "${2:-}" in
            */rog-helperd) exit 1 ;;
            *) exec /bin/rm "$@" ;;
        esac
        """, name: "partial-failing-remove")
        let uninstaller = projectRoot.appendingPathComponent("scripts/uninstall-helper.sh")
        let (status, output) = try runProcess(
            arguments: [uninstaller.path],
            environment: [
                "ROG_HELPER_FIXTURE_ROOT": fixture.installRoot.path,
                "ROG_HELPER_FIXTURE_LAUNCHCTL": fixture.launchctl.path,
                "ROG_HELPER_FIXTURE_REMOVE_CMD": partialRemove.path,
                "ROG_HELPER_UNINSTALL_BACKUP_ROOT": fixture.backupRoot.path
            ])

        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("移除 helper 失败"), output)
        XCTAssertTrue(output.contains("已自动恢复卸载前"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.state.path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(".completed").path), output)
    }

    func testUninstallFixtureRestoresPartialRemovalWhenTerminated() throws {
        let fixture = try makeUninstallFixture()
        let helperDir = fixture.installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let helper = helperDir.appendingPathComponent("rog-helperd")
        let allow = helperDir.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
        let plist = fixture.installRoot.appendingPathComponent(
            "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        let previousHelper = try Data(contentsOf: helper)
        let previousAllow = try Data(contentsOf: allow)
        let previousPlist = try Data(contentsOf: plist)
        let marker = root.appendingPathComponent("uninstall-blocking-remove-started")
        let blockingRemove = try makeExecutableScript("""
        #!/bin/sh
        case "${2:-}" in
            */rog-helperd)
                /bin/rm -f "$2"
                : > '\(marker.path)'
                sleep 5
                ;;
            *) exec /bin/rm "$@" ;;
        esac
        """, name: "blocking-remove")
        let uninstaller = projectRoot.appendingPathComponent("scripts/uninstall-helper.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [uninstaller.path]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "ROG_HELPER_FIXTURE_ROOT": fixture.installRoot.path,
            "ROG_HELPER_FIXTURE_LAUNCHCTL": fixture.launchctl.path,
            "ROG_HELPER_FIXTURE_REMOVE_CMD": blockingRemove.path,
            "ROG_HELPER_UNINSTALL_BACKUP_ROOT": fixture.backupRoot.path
        ]) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()

        let reachedRemoval = waitForFile(marker)
        if reachedRemoval {
            process.terminate()
        }
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: outputData, as: UTF8.self)
        XCTAssertTrue(reachedRemoval, "uninstaller never reached blocking removal")
        XCTAssertEqual(process.terminationStatus, 1, output)
        XCTAssertTrue(output.contains("卸载被 TERM 信号中断"), output)
        XCTAssertTrue(output.contains("已自动恢复卸载前"), output)
        XCTAssertEqual(try Data(contentsOf: helper), previousHelper)
        XCTAssertEqual(try Data(contentsOf: allow), previousAllow)
        XCTAssertEqual(try Data(contentsOf: plist), previousPlist)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.state.path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(".completed").path), output)
    }

    func testInstallerCompletionMarkerFailureRestoresFilesAndService() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let health = try makeExecutableScript("""
        #!/bin/sh
        mkdir '\(candidate.backupRoot.appendingPathComponent(".completed").path)'
        """, name: "health-blocks-marker")
        var environment = installerEnvironment(candidate)
        environment["ROG_HELPER_FIXTURE_HEALTH_SCRIPT"] = health.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(arguments: [installer.path], environment: environment)
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("写入安装完成标记失败"), output)
        XCTAssertTrue(output.contains("已自动恢复安装前"), output)
        XCTAssertFalse(output.contains("已安装 com.hikaru.rog-helper.bridge"), output)
        for relative in ["Library/PrivilegedHelperTools/rog-helperd",
                         "Library/PrivilegedHelperTools/com.hikaru.rog-helper.bridge.allow",
                         "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist"] {
            let installed = candidate.installRoot.appendingPathComponent(relative)
            XCTAssertEqual(try Data(contentsOf: installed), try Data(contentsOf:
                candidate.backupRoot.appendingPathComponent(installed.lastPathComponent)))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            root.appendingPathComponent("fake-launchctl-running").path), output)
    }

    func testInstallerRefusesReplacementIfServiceWillNotExit() throws {
        let candidate = try makeInstallerFixture(previousInstall: true)
        let launchctl = try makeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = bootout ]; then exit 1; fi
        exec '\(candidate.launchctl.path)' "$@"
        """, name: "installer-refuses-bootout")
        var environment = installerEnvironment(candidate)
        environment["ROG_HELPER_FIXTURE_LAUNCHCTL"] = launchctl.path
        let installer = projectRoot.appendingPathComponent("scripts/install-helper.sh")
        let (status, output) = try runProcess(arguments: [installer.path], environment: environment)
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("拒绝替换受管文件"), output)
        XCTAssertEqual(try String(contentsOf: candidate.installRoot.appendingPathComponent(
            "Library/PrivilegedHelperTools/rog-helperd"), encoding: .utf8), "previous helper")
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            root.appendingPathComponent("fake-launchctl-running").path), output)
    }

    func testUninstallerRefusesDeletionIfServiceWillNotExit() throws {
        let fixture = try makeUninstallFixture()
        let launchctl = try makeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = bootout ]; then exit 1; fi
        exec '\(fixture.launchctl.path)' "$@"
        """, name: "uninstaller-refuses-bootout")
        let uninstaller = projectRoot.appendingPathComponent("scripts/uninstall-helper.sh")
        let (status, output) = try runProcess(arguments: [uninstaller.path], environment: [
            "ROG_HELPER_FIXTURE_ROOT": fixture.installRoot.path,
            "ROG_HELPER_FIXTURE_LAUNCHCTL": launchctl.path,
            "ROG_HELPER_FIXTURE_REMOVE_CMD": "/bin/rm",
            "ROG_HELPER_UNINSTALL_BACKUP_ROOT": fixture.backupRoot.path
        ])
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("拒绝删除受管文件"), output)
        XCTAssertEqual(try String(contentsOf: fixture.installRoot.appendingPathComponent(
            "Library/PrivilegedHelperTools/rog-helperd"), encoding: .utf8), "installed helper")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.state.path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(".completed").path), output)
    }

    func testUninstallerRejectsSystemLibraryFixture() throws {
        let script = projectRoot.appendingPathComponent("scripts/uninstall-helper.sh")
        let (status, output) = try runProcess(arguments: [script.path], environment: [
            "ROG_HELPER_FIXTURE_ROOT": "/Library",
            "ROG_HELPER_FIXTURE_LAUNCHCTL": "/usr/bin/true",
            "ROG_HELPER_FIXTURE_REMOVE_CMD": "/bin/rm"
        ])
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("必须位于临时目录"), output)
    }

    func testUninstallerCompletionMarkerFailureRestoresFilesAndService() throws {
        let fixture = try makeUninstallFixture()
        let remove = try makeExecutableScript("""
        #!/bin/sh
        /bin/rm "$@" || exit 1
        case "${2:-}" in
            *.allow) mkdir '\(fixture.backupRoot.appendingPathComponent(".completed").path)' ;;
        esac
        exit 0
        """, name: "remove-blocks-marker")
        let script = projectRoot.appendingPathComponent("scripts/uninstall-helper.sh")
        let (status, output) = try runProcess(arguments: [script.path], environment: [
            "ROG_HELPER_FIXTURE_ROOT": fixture.installRoot.path,
            "ROG_HELPER_FIXTURE_LAUNCHCTL": fixture.launchctl.path,
            "ROG_HELPER_FIXTURE_REMOVE_CMD": remove.path,
            "ROG_HELPER_UNINSTALL_BACKUP_ROOT": fixture.backupRoot.path
        ])
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("写入卸载完成标记失败"), output)
        XCTAssertTrue(output.contains("已自动恢复卸载前"), output)
        XCTAssertFalse(output.contains("已移除 com.hikaru.rog-helper.bridge"), output)
        for relative in ["Library/PrivilegedHelperTools/rog-helperd",
                         "Library/PrivilegedHelperTools/com.hikaru.rog-helper.bridge.allow",
                         "Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist"] {
            let installed = fixture.installRoot.appendingPathComponent(relative)
            XCTAssertEqual(try Data(contentsOf: installed), try Data(contentsOf:
                fixture.backupRoot.appendingPathComponent(installed.lastPathComponent)))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.state.path), output)
    }

    func testUninstallerReportsFailedServiceRestoreAndRetainsPendingBackup() throws {
        let fixture = try makeUninstallFixture()
        let launchctl = try makeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = bootstrap ]; then exit 1; fi
        exec '\(fixture.launchctl.path)' "$@"
        """, name: "uninstaller-restore-fails")
        let remove = try makeExecutableScript("""
        #!/bin/sh
        case "${2:-}" in
            */rog-helperd) exit 1 ;;
            *) exec /bin/rm "$@" ;;
        esac
        """, name: "uninstaller-partial-remove")
        let script = projectRoot.appendingPathComponent("scripts/uninstall-helper.sh")
        let (status, output) = try runProcess(arguments: [script.path], environment: [
            "ROG_HELPER_FIXTURE_ROOT": fixture.installRoot.path,
            "ROG_HELPER_FIXTURE_LAUNCHCTL": launchctl.path,
            "ROG_HELPER_FIXTURE_REMOVE_CMD": remove.path,
            "ROG_HELPER_UNINSTALL_BACKUP_ROOT": fixture.backupRoot.path
        ])
        XCTAssertEqual(status, 1, output)
        XCTAssertTrue(output.contains("严重：自动恢复失败"), output)
        XCTAssertFalse(output.contains("已自动恢复卸载前"), output)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(".pending").path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            fixture.backupRoot.appendingPathComponent(".completed").path), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path), output)
    }

    private enum UnsafePathFixture {
        case helperLink, danglingAllowlist, directoryLink, backupParentLink
    }

    private func assertUnsafePathRejected(
        installing: Bool, kind: UnsafePathFixture,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let installRoot: URL
        let state: URL
        var backupRoot: URL
        var environment: [String: String]
        if installing {
            let fixture = try makeInstallerFixture(previousInstall: true)
            installRoot = fixture.installRoot
            state = root.appendingPathComponent("fake-launchctl-running")
            backupRoot = fixture.backupRoot
            environment = installerEnvironment(fixture)
        } else {
            let fixture = try makeUninstallFixture()
            installRoot = fixture.installRoot
            state = fixture.state
            backupRoot = fixture.backupRoot
            environment = [
                "ROG_HELPER_FIXTURE_ROOT": fixture.installRoot.path,
                "ROG_HELPER_FIXTURE_LAUNCHCTL": fixture.launchctl.path,
                "ROG_HELPER_FIXTURE_REMOVE_CMD": "/bin/rm",
                "ROG_HELPER_UNINSTALL_BACKUP_ROOT": fixture.backupRoot.path
            ]
        }
        let helperDirectory = installRoot.appendingPathComponent("Library/PrivilegedHelperTools")
        let outside = root.appendingPathComponent("outside-managed-root", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let sentinel = outside.appendingPathComponent("sentinel")
        let sentinelBytes = Data("must not change".utf8)
        try sentinelBytes.write(to: sentinel)
        let missingTarget = outside.appendingPathComponent("missing-allowlist")
        let link: URL
        switch kind {
        case .helperLink:
            link = helperDirectory.appendingPathComponent("rog-helperd")
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sentinel)
        case .danglingAllowlist:
            link = helperDirectory.appendingPathComponent("com.hikaru.rog-helper.bridge.allow")
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missingTarget)
        case .directoryLink:
            link = helperDirectory
            let movedDirectory = outside.appendingPathComponent("moved-helper-directory")
            try FileManager.default.moveItem(at: link, to: movedDirectory)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: movedDirectory)
        case .backupParentLink:
            link = root.appendingPathComponent("linked-backup-parent")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            backupRoot = link.appendingPathComponent("backup-must-not-be-created")
            environment[installing ? "ROG_HELPER_BACKUP_ROOT" : "ROG_HELPER_UNINSTALL_BACKUP_ROOT"]
                = backupRoot.path
        }
        let launchLog = root.appendingPathComponent("unsafe-path-launchctl-calls")
        let originalLaunchctl = try XCTUnwrap(environment["ROG_HELPER_FIXTURE_LAUNCHCTL"])
        let loggedLaunchctl = try makeExecutableScript("""
        #!/bin/sh
        printf '%s\\n' "$1" >> '\(launchLog.path)'
        exec '\(originalLaunchctl)' "$@"
        """, name: "unsafe-path-logged-launchctl")
        environment["ROG_HELPER_FIXTURE_LAUNCHCTL"] = loggedLaunchctl.path
        let managedFiles = [
            helperDirectory.appendingPathComponent("rog-helperd"),
            helperDirectory.appendingPathComponent("com.hikaru.rog-helper.bridge.allow"),
            installRoot.appendingPathComponent("Library/LaunchDaemons/com.hikaru.rog-helper.bridge.plist")
        ]
        let originalBytes = try managedFiles.filter {
            FileManager.default.fileExists(atPath: $0.path)
        }.map { ($0, try Data(contentsOf: $0)) }
        let script = projectRoot.appendingPathComponent(
            installing ? "scripts/install-helper.sh" : "scripts/uninstall-helper.sh")
        let (status, output) = try runProcess(arguments: [script.path], environment: environment)
        XCTAssertEqual(status, 1, output, file: file, line: line)
        XCTAssertTrue(output.contains("包含符号链接"), output, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.path), output, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupRoot.path), output,
                       file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingTarget.path), output,
                       file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: sentinel), sentinelBytes, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: launchLog.path), output,
                       file: file, line: line)
        for (managed, bytes) in originalBytes {
            XCTAssertEqual(try Data(contentsOf: managed), bytes, file: file, line: line)
        }
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
                         file: file, line: line)
    }

    func testInstallerRejectsLinkedHelperWithoutTouchingTarget() throws {
        try assertUnsafePathRejected(installing: true, kind: .helperLink)
    }

    func testInstallerRejectsDanglingAllowlistBeforeBackup() throws {
        try assertUnsafePathRejected(installing: true, kind: .danglingAllowlist)
    }

    func testInstallerRejectsLinkedManagedDirectory() throws {
        try assertUnsafePathRejected(installing: true, kind: .directoryLink)
    }

    func testInstallerRejectsLinkedBackupParent() throws {
        try assertUnsafePathRejected(installing: true, kind: .backupParentLink)
    }

    func testUninstallerRejectsLinkedHelperWithoutTouchingTarget() throws {
        try assertUnsafePathRejected(installing: false, kind: .helperLink)
    }

    func testUninstallerRejectsDanglingAllowlistBeforeBackup() throws {
        try assertUnsafePathRejected(installing: false, kind: .danglingAllowlist)
    }

    func testUninstallerRejectsLinkedManagedDirectory() throws {
        try assertUnsafePathRejected(installing: false, kind: .directoryLink)
    }

    func testUninstallerRejectsLinkedBackupParent() throws {
        try assertUnsafePathRejected(installing: false, kind: .backupParentLink)
    }

    func testPathGuardAcceptsNativeAliasesAndPathsWithSpaces() throws {
        let guardScript = projectRoot.appendingPathComponent("scripts/helper-path-safety.sh")
        let (status, output) = try runProcess(arguments: ["-c", """
        . "$1"
        rog_reject_symlink_components "$2/path with spaces/not-created" || exit 1
        rog_reject_symlink_components /tmp/rog-path-guard-not-created || exit 1
        rog_reject_symlink_components /var/rog-path-guard-not-created || exit 1
        """, "fixture", guardScript.path, root.path])
        XCTAssertEqual(status, 0, output)
    }

    func testPathGuardRejectsSymlinkTraversalWithDotDotAndTrailingSeparators() throws {
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("directory-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let guardScript = projectRoot.appendingPathComponent("scripts/helper-path-safety.sh")
        for path in [link.path + "/", link.path + "/../backup", link.path + "/new-file"] {
            let (status, output) = try runProcess(arguments: ["-c", """
            . "$1"
            rog_reject_symlink_components "$2"
            """, "fixture", guardScript.path, path])
            XCTAssertEqual(status, 1, path + ": " + output)
            XCTAssertTrue(output.contains("Unsafe symbolic link:"), output)
        }
    }

    func testFixtureTmpdirCannotBroadenInstallationOrRemovalRoot() throws {
        for name in ["install-helper.sh", "uninstall-helper.sh"] {
            let script = projectRoot.appendingPathComponent("scripts/" + name)
            for temporaryDirectory in ["/", "/Library"] {
                let (status, output) = try runProcess(arguments: [script.path], environment: [
                    "TMPDIR": temporaryDirectory,
                    "ROG_HELPER_FIXTURE_ROOT": "/Library",
                    "ROG_HELPER_FIXTURE_LAUNCHCTL": "/usr/bin/true",
                    "ROG_HELPER_FIXTURE_REMOVE_CMD": "/bin/rm"
                ])
                XCTAssertEqual(status, 1, name + ": " + output)
                XCTAssertTrue(output.contains("必须位于临时目录"), output)
            }
        }
    }

    func testFixtureModeWithExternalAppAndNoCapability() throws {
        let paths = try makePaths()
        let (status, output) = try runHealth(
            fixtureEnvironment(system: paths.system, app: root.appendingPathComponent("missing-App").path))
        XCTAssertEqual(status, 1)
        XCTAssertTrue(output.contains("App 包缺失"))
        XCTAssertTrue(output.contains("只读 ACPI 握手：隔离测试中跳过"))
    }

    func testFixtureDetectsHelperMismatchAndAllowlistCdhashMismatch() throws {
        let paths = try makePaths()
        let app = try makeFixtureApp()
        let (status, output) = try runHealth(
            fixtureEnvironment(system: paths.system, app: app.path))
        XCTAssertEqual(status, 1)
        XCTAssertTrue(output.contains("cdhash"))
    }

    func testFixtureInvariantFailuresAreReportedInsteadOfSkipped() throws {
        let paths = try makePaths()
        try Data("wrong helper".utf8).write(to: paths.helper)
        let app = try makeFixtureApp()
        let (status, output) = try runHealth(
            fixtureEnvironment(system: paths.system, app: app.path))
        XCTAssertEqual(status, 1)
        XCTAssertTrue(output.contains("App 内 helper"))
        XCTAssertTrue(output.contains("允许清单"))
    }

    func testFixtureRejectsUnsignedOrMisidentifiedHelper() throws {
        let fixture = try makePassingFixture()
        let env = fixtureEnvironment(
            system: fixture.system, app: fixture.app.path,
            projectRoot: fixture.projectRoot,
            applicationSupportRoot: fixture.applicationSupportRoot)
        let helper = fixture.system.appendingPathComponent(
            "Library/PrivilegedHelperTools/rog-helperd")
        let bundled = fixture.app.appendingPathComponent(
            "Contents/Library/PrivilegedHelperTools/rog-helperd")

        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let (unsignedStatus, unsignedOutput) = try runHealth(env)
        XCTAssertEqual(unsignedStatus, 1, unsignedOutput)
        XCTAssertTrue(unsignedOutput.contains("已安装 helper 缺失独立签名或签名校验失败"))

        try FileManager.default.removeItem(at: helper)
        try FileManager.default.copyItem(at: bundled, to: helper)
        _ = try run("/usr/bin/codesign", [
            "--force", "--sign", "-", "--identifier", "com.example.wrong-helper", helper.path
        ])
        let (wrongIDStatus, wrongIDOutput) = try runHealth(env)
        XCTAssertEqual(wrongIDStatus, 1, wrongIDOutput)
        XCTAssertTrue(wrongIDOutput.contains("已安装 helper identifier 异常"))
    }

    func testFixturePassesWithNoFanWriteAudit() throws {
        let fixture = try makePassingFixture()
        let (status, output) = try runHealth(fixtureEnvironment(
            system: fixture.system, app: fixture.app.path,
            projectRoot: fixture.projectRoot,
            applicationSupportRoot: fixture.applicationSupportRoot))

        XCTAssertEqual(status, 0, output)
        XCTAssertTrue(output.contains("PASS  风扇写入审计：没有未解决记录"))
        XCTAssertTrue(output.contains("结果：PASS（0.2.6 build 8，0 项警告）"))
    }

    func testLocalOnlyReportUsesExplicitSkipAndParsesInGUI() throws {
        let fixture = try makePassingFixture()
        var environment = fixtureEnvironment(
            system: fixture.system, app: fixture.app.path, projectRoot: fixture.projectRoot,
            applicationSupportRoot: fixture.applicationSupportRoot)
        environment["ROG_HEALTH_STRICT_WARNINGS"] = "1"
        let (status, output) = try runHealth(environment, arguments: ["--local-only"])
        XCTAssertEqual(status, 0, output)
        XCTAssertTrue(output.contains("SKIP  ACPI 能力握手：仅本地检查，未调用固件"), output)
        XCTAssertFalse(output.contains("PASS  只读 ACPI 握手"), output)
        let report = try InstallationHealthReport.parseLocal(output: output, exitStatus: status, at: Date())
        XCTAssertFalse(report.isComplete)
        XCTAssertEqual(report.failureCount, 0)
    }

    func testFixtureDoesNotWarnForCurveOrModeRecords() throws {
        let fixture = try makePassingFixture()
        let env = fixtureEnvironment(
            system: fixture.system, app: fixture.app.path,
            projectRoot: fixture.projectRoot,
            applicationSupportRoot: fixture.applicationSupportRoot)
        var strictEnv = env
        strictEnv["ROG_HEALTH_STRICT_WARNINGS"] = "1"

        let outstanding = """
        {"version":1,"outstanding":[{"channel":0,"sourceMode":0,"factoryRequestID":1,
        "requestID":null,"state":"dispatched","updatedAt":0,"detail":null}],
        "lastRestore":null}
        """
        let records = [outstanding] + ["dispatched", "uncertain"].map { state in
            """
            {"version":1,"outstanding":[],"lastRestore":
            {"mode":1,"state":"\(state)","updatedAt":0,"detail":"fixture"}}
            """
        }
        for record in records {
            _ = try writeAudit(record, applicationSupportRoot: fixture.applicationSupportRoot)
            let (status, output) = try runHealth(strictEnv)
            XCTAssertEqual(status, 0, output)
            XCTAssertTrue(output.contains("PASS  风扇写入审计：有自定义曲线记录；不锁定写入"), output)
            XCTAssertTrue(output.contains("0 项警告"), output)
        }

        let submitted = """
        {"version":1,"outstanding":[],"lastRestore":
        {"mode":1,"state":"submitted","updatedAt":0,"detail":"fixture"}}
        """
        _ = try writeAudit(submitted, applicationSupportRoot: fixture.applicationSupportRoot)
        let (submittedStatus, submittedOutput) = try runHealth(env)
        XCTAssertEqual(submittedStatus, 0, submittedOutput)
        XCTAssertTrue(submittedOutput.contains("PASS  风扇写入审计：没有未解决记录"))
        XCTAssertTrue(submittedOutput.contains("0 项警告"))
        var strictClearEnv = env
        strictClearEnv["ROG_HEALTH_STRICT_WARNINGS"] = "1"
        let (strictClearStatus, strictClearOutput) = try runHealth(strictClearEnv)
        XCTAssertEqual(strictClearStatus, 0, strictClearOutput)
        XCTAssertTrue(strictClearOutput.contains("0 项警告"))
    }

    func testFixtureRejectsMalformedFanWriteAudit() throws {
        let fixture = try makePassingFixture()
        let env = fixtureEnvironment(
            system: fixture.system, app: fixture.app.path,
            projectRoot: fixture.projectRoot,
            applicationSupportRoot: fixture.applicationSupportRoot)

        for malformed in [
            "not-json",
            #"{"version":2,"outstanding":[],"lastRestore":null}"#,
            #"{"version":1,"outstanding":[{"channel":0,"state":"submitted"},{"channel":0,"state":"submitted"}],"lastRestore":null}"#,
            #"{"version":1,"outstanding":[{"channel":9,"state":"dispatched"}],"lastRestore":null}"#,
            #"{"version":1,"outstanding":[{"channel":true,"sourceMode":0,"factoryRequestID":1,"requestID":null,"state":"dispatched","updatedAt":0,"detail":null}],"lastRestore":null}"#,
            #"{"version":1,"outstanding":[{"channel":0,"sourceMode":3,"factoryRequestID":1,"requestID":null,"state":"dispatched","updatedAt":0,"detail":null}],"lastRestore":null}"#,
            #"{"version":1,"outstanding":[{"channel":0,"sourceMode":0,"factoryRequestID":-1,"requestID":null,"state":"dispatched","updatedAt":0,"detail":null}],"lastRestore":null}"#,
            #"{"version":1,"outstanding":[{"channel":0,"sourceMode":0,"factoryRequestID":1,"requestID":null,"state":"dispatched","updatedAt":"now","detail":null}],"lastRestore":null}"#,
            #"{"version":1,"outstanding":[],"lastRestore":{"mode":1,"state":"dispatched","updatedAt":"now","detail":null}}"#,
            #"{"version":1,"outstanding":[],"lastRestore":{"mode":1,"state":"submitted","updatedAt":0,"detail":7}}"#
        ] {
            _ = try writeAudit(malformed,
                               applicationSupportRoot: fixture.applicationSupportRoot)
            let (status, output) = try runHealth(env)
            XCTAssertEqual(status, 1, output)
            XCTAssertTrue(output.contains("FAIL  风扇写入审计无法安全解析"), output)
            XCTAssertTrue(output.contains("1 项失败，0 项警告"), output)
        }
    }
}
