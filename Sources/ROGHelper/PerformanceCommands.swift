import Foundation
import ROGACPIBridgeKit
import ROGBridgeProtocol

/// Shared by the CLI and tests. A dry run or invalid arguments never instantiate
/// a client, enumerate a service, request privileges, or issue an ACPI query.
enum PerformanceCapabilityCommand {
    static func run(
        arguments: [String],
        makeClient: () throws -> any PerformanceCapabilityReading = { try ROGACPIBridgeClient() }
    ) throws -> String {
        guard arguments.isEmpty || arguments == ["--dry-run"] else {
            throw ROGACPIBridgeError.invalidArguments
        }
        if arguments == ["--dry-run"] {
            var payload = [UInt8](repeating: 0, count: Int(ROG_ACPI_PAYLOAD_SIZE))
            ROGEncodeThermalQuery(&payload)
            let hex = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
            return "试运行：ATKD.WMNB(0, DSTS, 20 字节参数)\n\(hex)\n未打开 bridge，未提交 ACPI 查询。"
        }
        let capability = try makeClient().queryPerformanceCapability()
        return String(format: "ACPI 能力查询 #%llu：0x%08x\n已匹配 GA503QR 三档能力：静音 / 均衡 / 增强。",
                      capability.requestID, capability.rawValue)
    }
}

/// Submits one reviewed thermal policy. The CLI keeps its explicit --write rule,
/// and a success is only ever reported as "已发送".
enum PerformanceModeCommand {
    /// Exercises the same C encoder the bridge uses, so the CLI dry run cannot
    /// drift from the kernel payload.
    static func payloadHex(_ mode: UInt32) throws -> String {
        var payload = [UInt8](repeating: 0, count: Int(ROG_ACPI_PAYLOAD_SIZE))
        guard ROGEncodeThermalMode(mode, &payload) == 1 else {
            throw ROGACPIBridgeError.invalidMode(mode)
        }
        return payload.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    static func run(
        mode: UInt32,
        write: Bool,
        makeClient: () throws -> any ThermalModeRequesting = { try ROGACPIBridgeClient() }
    ) throws -> String {
        let hex = try payloadHex(mode)
        let name = PerformanceMode(rawValue: Int(mode))?.displayName ?? "模式 \(mode)"
        guard write else {
            return "试运行：ATKD.WMNB(0, DEVS=0x53564544, 20 字节参数)\n\(hex)\n目标档位：\(name)（mode=\(mode)）；未打开 bridge，未提交 ACPI 查询。"
        }
        let request = try makeClient().requestThermalMode(mode)
        return String(format: "已提交性能模式 %@（mode=%u，request #%llu）。",
                      name, mode, request.requestID)
    }
}
