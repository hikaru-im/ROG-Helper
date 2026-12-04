import Foundation
import IOKit.pwr_mgt
import ROGACPIBridgeKit

enum Command: String {
    case list
    case keyboardStatus = "keyboard-status"
    case keyboardBrightness = "keyboard-brightness"
    case keyboardBrightnessACPI = "keyboard-brightness-acpi"
    case keyboardEffect = "keyboard-effect"
    case keyboardReportDump = "keyboard-report-dump"
    case cpuStatus = "cpu-status"
    case shortcutStatus = "shortcut-status"
    case systemStatus = "system-status"
    case performance
    case performanceCapability = "performance-capability"
    case menu
    case help
}

struct Arguments {
    let command: Command
    let value: Int?
    let dryRun: Bool

    init() {
        let args = Array(CommandLine.arguments.dropFirst())
        command = Command(rawValue: args.first ?? "help") ?? .help
        value = args.dropFirst().compactMap { Int($0) }.first
        dryRun = !args.contains("--write")
    }
}

func usage() {
    print("ROG-Helper — GA503QR macOS control tool")
    print("")
    print("用法:")
    print("  rog-helper list")
    print("  rog-helper keyboard-status")
    print("  rog-helper keyboard-brightness <0-3> [--write]")
    print("  rog-helper keyboard-brightness-acpi <0-3> [--write]")
    print("  rog-helper keyboard-effect <single_static|single_breathing> [--speed 1-3] [--write]")
    print("  rog-helper keyboard-report-dump")
    print("  rog-helper cpu-status")
    print("  rog-helper shortcut-status")
    print("  rog-helper system-status")
    print("  rog-helper performance-capability [--dry-run]")
    print("  rog-helper performance <0|1|2> [--write]")
    print("  rog-helper menu")
    print("")
    print("默认只执行识别/读取；写入操作必须显式加 --write。")
    print("性能写入在已安装并授权 ROG 性能 helper 时可由普通用户执行，否则需要 sudo。")
}

let arguments = Arguments()
let profile = GA503QRProfile.profile
let launchedAsApplication = Bundle.main.bundleURL.pathExtension == "app"

if arguments.command == .menu || (arguments.command == .help && launchedAsApplication) {
    MenuBarApp.run(profile: profile)
    exit(0)
}

let service: ROGService = HIDController(profile: profile)
switch arguments.command {
case .help:
    usage()
case .menu:
    break
case .list:
    let devices = service.devices()
    if devices.isEmpty {
        print("未发现 HID 设备。请确认程序运行在 macOS 用户会话中。")
    } else {
        for device in devices {
            print(device.description)
        }
    }
case .keyboardStatus:
    do {
        let result = try service.keyboardBacklightStatus()
        print("键盘灯: \(result)")
    } catch {
        print("读取键盘灯失败: \(error)")
        exit(1)
    }
case .keyboardBrightness:
    guard let level = arguments.value, (0...3).contains(level) else {
        print("亮度必须是 0 到 3。")
        exit(2)
    }
    do {
        try service.setKeyboardBacklight(level: level, write: !arguments.dryRun)
        print(arguments.dryRun
              ? "已生成键盘灯亮度请求 level=\(level)（试运行；加 --write 才会写入）。"
              : "已写入键盘灯亮度 level=\(level)。")
    } catch {
        print("设置键盘灯失败: \(error)")
        exit(1)
    }
case .keyboardBrightnessACPI:
    guard let level = arguments.value, (0...3).contains(level) else {
        print("亮度必须是 0 到 3。")
        exit(2)
    }
    do {
        let channel = try ROGACPIKernelChannel()
        let metadata = try channel.metadata()
        guard metadata.supportsKeyboardBrightnessWrite else {
            print("ROG ACPI bridge 未声明键盘亮度写入能力。")
            exit(1)
        }
        guard !arguments.dryRun else {
            print("已生成 ACPI 键盘亮度请求 level=\(level)（试运行；加 --write 才会写入）。")
            break
        }
        let result = try channel.requestKeyboardBrightness(UInt32(level))
        print(String(
            format: "已提交 ACPI 键盘亮度 level=%d；request=%llu status=0x%08x object=%u value=0x%016llx",
            level,
            result.reply.requestID,
            result.reply.evaluationStatus,
            result.reply.objectType,
            result.reply.rawValue
        ))
    } catch {
        print("设置 ACPI 键盘灯失败: \(error.localizedDescription)")
        exit(1)
    }
case .keyboardEffect:
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count >= 2, let effect = AuraEffect(rawValue: args[1]) else {
        print("无效灯效。可用值: \(AuraEffect.allCases.map(\.rawValue).joined(separator: ", "))")
        exit(2)
    }
    let speedIndex = args.firstIndex(of: "--speed")
    if let speedIndex {
        guard speedIndex + 1 < args.count, let parsedSpeed = Int(args[speedIndex + 1]) else {
            print("--speed 后面必须是 1、2 或 3。")
            exit(2)
        }
        guard (1...3).contains(parsedSpeed) else {
            print("灯效速度必须是 1、2 或 3。")
            exit(2)
        }
    }
    let speed = speedIndex.flatMap { Int(args[$0 + 1]) } ?? 2
    var colorArgs: [String] = []
    var cursor = 2
    while cursor < args.count {
        switch args[cursor] {
        case "--write":
            cursor += 1
        case "--speed":
            cursor += min(2, args.count - cursor)
        default:
            colorArgs.append(args[cursor])
            cursor += 1
        }
    }
    do {
        let colors = try colorArgs.map(RGBColor.init(value:))
        let reports = try service.setKeyboardEffect(effect, colors: colors, speed: speed, write: args.contains("--write"))
        print(args.contains("--write") ? "已发送灯效 \(effect.rawValue)（\(reports.count) 个报告）。" : "试运行灯效 \(effect.rawValue)：")
        if args.contains("--write") {
            if let state = try? service.keyboardState(), let reported = state.reportedEffect {
                print("固件回读：\(reported.displayName)，速度 \(state.reportedEffectSpeed ?? speed)/3")
            }
        } else {
            for (index, report) in reports.enumerated() { print(String(format: "  %d: %@", index + 1, AuraProtocol.hex(report))) }
        }
    } catch {
        print("设置灯效失败: \(error)")
        exit(1)
    }
case .keyboardReportDump:
    do {
        print(try service.keyboardReportDump())
    } catch {
        print("读取 HID 报告失败: \(error)")
        exit(1)
    }
case .cpuStatus:
    do {
        let telemetry = try AMDProcessorTelemetry()
        let snapshot = try telemetry.snapshot()
        print("AMDRyzenCPUPowerManagement \(telemetry.driverVersion)")
        let load = snapshot.loadPercent.map { String(format: "%.0f%%", $0) } ?? "unavailable"
        print(String(format: "CPU: %.1f°C, %.1f W, %.2f/%.2f GHz, %@ load, %d cores",
                     snapshot.temperatureCelsius, snapshot.packagePowerWatts,
                     snapshot.averageFrequencyGHz, snapshot.maximumFrequencyGHz,
                     load, snapshot.coreCount))
    } catch {
        print("读取 CPU 状态失败: \(error)")
        exit(1)
    }
case .shortcutStatus:
    let monitor = ROGShortcutMonitor(profile: profile) { _ in }
    if monitor.start() {
        print("Fn 输入接口已连接：0b05:19b6 usage ff31:0076 report 0x5A")
        monitor.stop()
    } else {
        print("未找到 GA503QR Fn 输入接口。")
        exit(1)
    }
case .systemStatus:
    do {
        let controls = MacOSSystemControl()
        let microphone = try controls.microphoneMuteState()
        let display = try? controls.displayBrightnessState()
        print("系统休眠：\(IOPMSleepEnabled() != 0 ? "可用" : "不可用")")
        print("默认输入：AudioDeviceID \(microphone.deviceID)，静音=\(microphone.muted ? "是" : "否")，可写=\(microphone.isSettable ? "是" : "否")")
        if let display {
            print(String(format: "内置屏幕亮度：%.1f%%", display.value * 100))
        } else {
            print("内置屏幕亮度：不可用")
        }
    } catch {
        print("读取系统控制状态失败：\(error)")
        exit(1)
    }
case .performanceCapability:
    do {
        print(try PerformanceCapabilityCommand.run(arguments: Array(CommandLine.arguments.dropFirst(2))))
    } catch {
        print("查询 ACPI 性能模式能力失败: \(error.localizedDescription)")
        exit((error as? ROGACPIBridgeError) == .invalidArguments ? 2 : 1)
    }
case .performance:
    guard let mode = arguments.value, (0...2).contains(mode) else {
        print("性能模式必须是 0 (均衡)、1 (增强) 或 2 (静音)。")
        exit(2)
    }
    let profileMode = PerformanceMode(rawValue: mode)!
    guard profile.capabilities.performance.modes.contains(profileMode) else {
        print("\(profile.displayName) 的 profile 未声明性能模式 \(mode)。")
        exit(2)
    }
    do {
        print(try PerformanceModeCommand.run(mode: UInt32(mode), write: !arguments.dryRun))
    } catch {
        print("性能模式提交失败: \(error.localizedDescription)")
        exit((error as? ROGACPIBridgeError) == .invalidArguments ? 2 : 1)
    }
}
