import AppKit
import XCTest
import ROGACPIBridgeKit
import ROGBridgeProtocol
@testable import ROGHelper

private actor FakeInstallationHealthChecker: InstallationHealthChecking {
    let result: Result<InstallationHealthReport, InstallationHealthError>
    let delay: UInt64
    private(set) var count = 0

    init(result: Result<InstallationHealthReport, InstallationHealthError>, delay: UInt64 = 0) {
        self.result = result
        self.delay = delay
    }

    func localReport() async throws -> InstallationHealthReport {
        count += 1
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        return try result.get()
    }
}

final class InstallationHealthTests: XCTestCase {
    private actor SequenceChecker: InstallationHealthChecking {
        private var reports: [InstallationHealthReport]
        private(set) var count = 0
        init(_ reports: [InstallationHealthReport]) { self.reports = reports }
        func localReport() async throws -> InstallationHealthReport {
            count += 1
            return reports.count > 1 ? reports.removeFirst() : reports[0]
        }
    }

    private actor FakeHelperInstaller: HelperInstalling {
        let error: HelperInstallError?
        let onInstall: @Sendable () async -> Void
        private(set) var count = 0
        init(error: HelperInstallError? = nil, onInstall: @escaping @Sendable () async -> Void = {}) {
            self.error = error
            self.onInstall = onInstall
        }
        func install() async throws {
            count += 1
            if let error { throw error }
            await onInstall()
        }
    }

    private func failingReport(_ detail: String) throws -> InstallationHealthReport {
        let text = passingOutput.replacingOccurrences(of: "PASS  App 签名完整：0.2.7 build 9", with: "FAIL  \(detail)")
            .replacingOccurrences(of: "结果：PASS（0.2.7 build 9，0 项警告）", with: "结果：FAIL（1 项失败，0 项警告）")
        return try .parseLocal(output: text, exitStatus: 1, at: Date())
    }

    private func capability(_ id: UInt64) -> ROGACPIBridgeCapability {
        ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: id)
    }

    @MainActor
    func testMismatchedHelperOffersUpdateAndInstallRechecksWithFreshConnection() async throws {
        let hardware = FakeHardwareSession()
        await hardware.configurePerformanceCapability(.success(capability(301)), canWrite: false)
        let checker = SequenceChecker([try failingReport("允许清单 cdhash aaa 与 App bbb 不匹配"), try localReport()])
        let installer = FakeHelperInstaller {
            await hardware.configurePerformanceCapability(.success(ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 302)), canWrite: true)
        }
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware,
                                installationHealthChecker: checker, helperInstaller: installer)
        await model.refreshInstallationHealth()
        XCTAssertEqual(model.helperInstallAction, .update)
        XCTAssertTrue(model.canInstallHelper)
        XCTAssertEqual(model.helperInstallSummary, "与当前 App 不匹配，需要更新")

        await model.installHelper()
        let installs = await installer.count
        let resets = await hardware.performanceConnectionResets()
        let checks = await checker.count
        XCTAssertEqual(installs, 1)
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(checks, 2)
        XCTAssertNil(model.helperInstallAction)
        XCTAssertTrue(model.performanceWriteAuthorized)
        XCTAssertEqual(model.helperInstallSummary, "已安装")
        XCTAssertFalse(model.isInstallingHelper)
    }

    @MainActor
    func testMissingHelperOffersInstallAndCancelLeavesStateUntouched() async throws {
        let hardware = FakeHardwareSession()
        await hardware.configurePerformanceCapability(.failure(ROGACPIBridgeError.daemonUnavailable))
        let checker = SequenceChecker([try failingReport("已安装 helper 缺失: /Library/PrivilegedHelperTools/rog-helperd")])
        let installer = FakeHelperInstaller(error: .cancelled)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware,
                                installationHealthChecker: checker, helperInstaller: installer)
        await model.refreshInstallationHealth()
        XCTAssertEqual(model.helperInstallAction, .install)
        XCTAssertEqual(model.helperInstallSummary, "未安装")
        let report = model.installationHealthReport
        await model.installHelper()
        let checks = await checker.count
        XCTAssertEqual(checks, 1, "cancel must not re-run the check")
        XCTAssertNil(model.helperInstallError)
        XCTAssertEqual(model.installationHealthReport, report)
        XCTAssertEqual(model.helperInstallAction, .install)
    }

    @MainActor
    func testInstallFailureIsShownAndCheckIsRepeated() async throws {
        let hardware = FakeHardwareSession()
        await hardware.configurePerformanceCapability(.failure(ROGACPIBridgeError.daemonUnavailable))
        let checker = SequenceChecker([try failingReport("已安装 helper 缺失: /x")])
        let installer = FakeHelperInstaller(error: .failed("错误：launchd bootstrap 失败"))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware,
                                installationHealthChecker: checker, helperInstaller: installer)
        await model.refreshInstallationHealth()
        await model.installHelper()
        let checks = await checker.count
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(model.helperInstallSummary, "安装失败：错误：launchd bootstrap 失败")
    }

    func testOsascriptFailureParsing() {
        XCTAssertEqual(BundledHelperInstaller.failure(from: "0:120: execution error: User canceled. (-128)\n"),
                       .cancelled)
        XCTAssertEqual(BundledHelperInstaller.failure(from:
            "0:240: execution error: 错误：launchd bootstrap 失败\n已自动恢复安装前的 helper、允许清单和 launchd 配置。 (1)\n"),
            .failed("错误：launchd bootstrap 失败"))
        XCTAssertEqual(BundledHelperInstaller.failure(from: "0:240: execution error: 严重：自动回滚失败 (1)"),
                       .failed("严重：自动回滚失败"))
        XCTAssertEqual(BundledHelperInstaller.failure(from: ""), .failed("安装程序异常退出"))
    }

    func testBundledInstallerRefusesMissingResource() async {
        let installer = BundledHelperInstaller(appBundle: URL(fileURLWithPath: "/nonexistent/ROG-Helper.app"))
        do { try await installer.install(); XCTFail("must refuse missing resource") }
        catch { XCTAssertEqual(error as? HelperInstallError, .resourceMissing) }
    }

    private let passingOutput = """
    ROG-Helper 安装健康检查（只读）

    PASS  App 签名完整：0.2.7 build 9
    PASS  require-os-check: on
    SKIP  ACPI 能力握手：仅本地检查，未调用固件

    范围：仅本地安装文件与服务；不代表 ACPI 连接或硬件策略生效。
    结果：PASS（0.2.7 build 9，0 项警告）

    """

    private func localReport() throws -> InstallationHealthReport {
        try .parseLocal(output: passingOutput, exitStatus: 0, at: Date(timeIntervalSince1970: 1000))
    }

    func testLocalReportRemainsIncompleteUntilTypedProbeCompletes() throws {
        let local = try localReport()
        XCTAssertFalse(local.isComplete)
        XCTAssertTrue(local.summary.contains("尚未完成"))
        let report = local.completing(with: .init(status: .pass, detail: "当前 App 能力握手成功"), at: Date())
        XCTAssertTrue(report.isComplete)
        XCTAssertEqual(report.failureCount, 0)
        XCTAssertTrue(report.output.contains("GUI 当前进程能力握手"))
    }

    func testParserRejectsMissingScopeSkippedProbeFooterAndInconsistentExit() throws {
        for text in ["", "PASS  all good", passingOutput.replacingOccurrences(of: "结果：PASS", with: "未知：PASS"),
                     passingOutput.replacingOccurrences(of: "SKIP  ACPI 能力握手：仅本地检查，未调用固件", with: "PASS  ACPI 握手成功"),
                     passingOutput.replacingOccurrences(of: "范围：仅本地安装文件与服务；不代表 ACPI 连接或硬件策略生效。", with: "")] {
            XCTAssertThrowsError(try InstallationHealthReport.parseLocal(output: text, exitStatus: 0, at: Date()))
        }
        XCTAssertThrowsError(try InstallationHealthReport.parseLocal(output: passingOutput, exitStatus: 1, at: Date()))
    }

    func testFailureAndStrictWarningReportsAreNotGreen() throws {
        let failing = passingOutput.replacingOccurrences(of: "PASS  App 签名完整：0.2.7 build 9",
            with: "FAIL  已安装 helper 缺失独立签名或签名校验失败")
            .replacingOccurrences(of: "结果：PASS（0.2.7 build 9，0 项警告）", with: "结果：FAIL（1 项失败，0 项警告）")
        let failure = try InstallationHealthReport.parseLocal(output: failing, exitStatus: 1, at: Date())
        XCTAssertEqual(failure.failureCount, 1)
        XCTAssertTrue(failure.summary.contains("需要处理"))
        let warning = passingOutput.replacingOccurrences(of: "PASS  App 签名完整：0.2.7 build 9",
            with: "WARN  风扇写入审计：存在未解决写入")
            .replacingOccurrences(of: "结果：PASS（0.2.7 build 9，0 项警告）", with: "结果：需要处理（1 项警告；严格模式把警告视为失败）")
        let warned = try InstallationHealthReport.parseLocal(output: warning, exitStatus: 1, at: Date())
        XCTAssertEqual(warned.warningCount, 1)
        XCTAssertEqual(warned.failureCount, 0)
    }

    func testProcessForcesLocalOnlyAndDrainsBoundedOutput() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("check.sh")
        try Data(("test \"$1\" = --local-only || exit 2\n" + "printf '%s' '\(passingOutput)'\n").utf8).write(to: script)
        let report = try InstallationHealthProcess.run(script: script, environment: [:])
        XCTAssertFalse(report.isComplete)
        XCTAssertEqual(report.checks.count, 3)
    }

    func testProcessTimeoutAndOutputLimitFailClosedWithoutACPI() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("check.sh")
        try Data("exec /bin/sleep 1\n".utf8).write(to: script)
        XCTAssertThrowsError(try InstallationHealthProcess.run(script: script, environment: [:], timeout: 0.05)) {
            XCTAssertEqual($0 as? InstallationHealthError, .timedOut)
        }
        try Data("printf 'output exceeds limit'\n".utf8).write(to: script)
        XCTAssertThrowsError(try InstallationHealthProcess.run(script: script, environment: [:], outputLimit: 4)) {
            XCTAssertEqual($0 as? InstallationHealthError, .outputTooLarge)
        }
    }

    func testMissingBundleResourcesNeverExecuteProjectFallback() async {
        let checker = BundledInstallationHealthChecker(appBundle: URL(fileURLWithPath: "/nonexistent/ROG-Helper.app"))
        do { _ = try await checker.localReport(); XCTFail("must refuse missing resource") }
        catch { XCTAssertEqual(error as? InstallationHealthError, .resourceMissing) }
    }

    @MainActor
    func testManualCheckRunsOneTypedProbeAndNoFanOrModeWrites() async throws {
        let hardware = FakeHardwareSession()
        await hardware.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 101)), canWrite: true)
        let checker = FakeInstallationHealthChecker(result: .success(try localReport()))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware, installationHealthChecker: checker)
        XCTAssertNil(model.installationHealthReport)
        let before = await checker.count
        XCTAssertEqual(before, 0, "construction must never auto-check installation")
        await model.refreshInstallationHealth()
        XCTAssertEqual(model.installationHealthReport?.failureCount, 0)
        XCTAssertTrue(model.installationHealthReport?.isComplete == true)
        XCTAssertTrue(model.performanceWriteAuthorized)
        let probes = await hardware.queriedPerformanceCapabilityCount()
        let modes = await hardware.attemptedPerformanceModes()
        let fans = await hardware.queriedFans()
        let curves = await hardware.queriedFactoryCurves()
        let writes = await hardware.attemptedFanCurveWrites()
        XCTAssertEqual(probes, 1)
        XCTAssertTrue(modes.isEmpty && fans.isEmpty && curves.isEmpty && writes.isEmpty)
    }

    @MainActor
    func testHealthCheckExcludesACPIAndDuplicateChecksButNotKeyboard() async throws {
        let hardware = FakeHardwareSession()
        let checker = FakeInstallationHealthChecker(result: .success(try localReport()), delay: 200_000_000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware, installationHealthChecker: checker)
        let pending = Task { await model.refreshInstallationHealth() }
        while await checker.count == 0 { await Task.yield() }
        XCTAssertTrue(model.isCheckingInstallationHealth)
        XCTAssertFalse(model.canReadFanSpeeds)
        XCTAssertFalse(model.canReadFactoryFanCurves)
        XCTAssertFalse(model.canSubmitPerformanceMode)
        await model.refreshInstallationHealth()
        await model.refreshPerformanceCapability()
        await model.refreshFanSpeeds()
        await model.refreshFactoryFanCurves()
        await model.refresh() // HID remains independent; its ACPI refresh is gated.
        await model.setBrightness(2)
        let brightness = await hardware.writtenLevels()
        XCTAssertEqual(brightness, [2])
        await pending.value
        let checks = await checker.count
        let probes = await hardware.queriedPerformanceCapabilityCount()
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(probes, 1)
    }

    @MainActor
    func testLocalFailureDoesNotProbeOrLatchACPIAndCanRetry() async {
        let hardware = FakeHardwareSession()
        let checker = FakeInstallationHealthChecker(result: .failure(.timedOut))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware, installationHealthChecker: checker)
        await model.refreshInstallationHealth()
        let probes = await hardware.queriedPerformanceCapabilityCount()
        XCTAssertEqual(probes, 0)
        XCTAssertNil(model.installationHealthReport)
        XCTAssertNotNil(model.installationHealthError)
        XCTAssertFalse(model.acpiRequestTimedOut)
        XCTAssertTrue(model.canCheckInstallationHealth)
    }

    @MainActor
    func testLateProbeTimeoutAfterSleepStillClosesACPIGate() async throws {
        let hardware = FakeHardwareSession()
        await hardware.configurePerformanceCapability(.failure(ROGACPIBridgeError.timedOut))
        await hardware.configurePerformanceProbe(delayNanoseconds: 150_000_000)
        let checker = FakeInstallationHealthChecker(result: .success(try localReport()))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware, installationHealthChecker: checker)
        let pending = Task { await model.refreshInstallationHealth() }
        while !(await hardware.isPerformanceProbeStarted()) { await Task.yield() }
        model.notePerformanceSessionBreak("测试休眠")
        await pending.value
        XCTAssertNil(model.installationHealthReport)
        XCTAssertTrue(model.installationHealthSummary.contains("已失效"))
        XCTAssertTrue(model.acpiRequestTimedOut)
        XCTAssertFalse(model.canCheckInstallationHealth)
    }

    @MainActor
    func testSleepDuringLocalCheckDoesNotDispatchLateProbe() async throws {
        let hardware = FakeHardwareSession()
        let checker = FakeInstallationHealthChecker(result: .success(try localReport()), delay: 100_000_000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware, installationHealthChecker: checker)
        let pending = Task { await model.refreshInstallationHealth() }
        while await checker.count == 0 { await Task.yield() }
        model.notePerformanceSessionBreak("测试唤醒")
        await pending.value
        XCTAssertNil(model.installationHealthReport)
        let probes = await hardware.queriedPerformanceCapabilityCount()
        XCTAssertEqual(probes, 0)
    }

    @MainActor
    func testReadOnlyConnectionWarnsInsteadOfClaimingHealthyAuthorization() async throws {
        let hardware = FakeHardwareSession()
        await hardware.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 102)), canWrite: false)
        let checker = FakeInstallationHealthChecker(result: .success(try localReport()))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware, installationHealthChecker: checker)
        await model.refreshInstallationHealth()
        XCTAssertEqual(model.installationHealthReport?.warningCount, 1)
        XCTAssertFalse(model.installationHealthSummary.contains("安装检查通过"))
        XCTAssertFalse(model.performanceWriteAuthorized)
    }

    @MainActor
    func testValidLocalFailuresStillShowReportWithOneIndependentProbe() async throws {
        let hardware = FakeHardwareSession()
        await hardware.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 103)), canWrite: true)
        let local = InstallationHealthReport(checks: [
            InstallationCheck(status: .failure, detail: "已安装 helper 缺失独立签名或签名校验失败"),
            InstallationCheck(status: .pass, detail: "require-os-check: on"),
            InstallationCheck(status: .skipped, detail: "ACPI 能力握手：仅本地检查，未调用固件")
        ], capturedAt: Date(), output: "FAIL  已安装 helper 缺失独立签名或签名校验失败\n")
        let checker = FakeInstallationHealthChecker(result: .success(local))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware, installationHealthChecker: checker)
        await model.refreshInstallationHealth()
        XCTAssertEqual(model.installationHealthReport?.failureCount, 1)
        XCTAssertTrue(model.installationHealthReport?.isComplete == true)
        XCTAssertTrue(model.installationHealthReport?.output.contains("握手成功") == true)
        let probes = await hardware.queriedPerformanceCapabilityCount()
        XCTAssertEqual(probes, 1)
    }

    @MainActor
    func testVisibleHealthCardReportWindowAndNarrowSnapshots() async throws {
        _ = NSApplication.shared
        let hardware = FakeHardwareSession()
        await hardware.configurePerformanceCapability(.failure(ROGACPIBridgeError.daemonUnavailable))
        let checker = FakeInstallationHealthChecker(result: .success(try localReport()))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: hardware, installationHealthChecker: checker)
        let controller = MainWindowController(model: model)
        XCTAssertNotNil(controller.installationCheckButton.action)
        XCTAssertFalse(controller.installationReportButton.isEnabled)
        await model.refreshInstallationHealth()
        XCTAssertTrue(controller.installationSummaryLabel.stringValue.contains("需要处理"))
        XCTAssertEqual(controller.installationOSCheckLabel.stringValue, "require-os-check: on")
        XCTAssertTrue(controller.installationReportButton.isEnabled)
        controller.installationReportButton.performClick(nil)
        let reportWindow = try XCTUnwrap(controller.installationReportWindow)
        XCTAssertFalse(reportWindow.reportView.isEditable)
        XCTAssertTrue(reportWindow.reportView.string.contains("握手失败"))
        reportWindow.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(reportWindow.reportView.frame.width, 400)
        XCTAssertGreaterThan(reportWindow.reportView.frame.height, 0)
        if let path = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            for width in [620, 720] {
                let window = try XCTUnwrap(controller.window)
                window.appearance = NSAppearance(named: .aqua)
                window.setContentSize(NSSize(width: width, height: 740))
                let view = try XCTUnwrap(window.contentView)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: path).appendingPathComponent("installation-health-\(width).png"))
            }
            let reportContent = try XCTUnwrap(reportWindow.window?.contentView)
            let bitmap = try XCTUnwrap(reportContent.bitmapImageRepForCachingDisplay(in: reportContent.bounds))
            reportContent.cacheDisplay(in: reportContent.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: path).appendingPathComponent("installation-health-report.png"))
        }
        reportWindow.close()
        controller.close()
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rog-health-unit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}
