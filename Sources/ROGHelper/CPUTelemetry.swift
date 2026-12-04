import Foundation
import IOKit

struct CPUTelemetrySnapshot: Sendable {
    let temperatureCelsius: Double
    let packagePowerWatts: Double
    let averageFrequencyGHz: Double
    let maximumFrequencyGHz: Double
    let loadPercent: Double?
    let coreCount: Int
}

enum CPUTelemetryError: LocalizedError {
    case driverUnavailable
    case readFailed(Int32)
    case invalidResponse
    case unsupportedDriver(String)

    var errorDescription: String? {
        switch self {
        case .driverUnavailable: return "AMD CPU 监控驱动不可用"
        case .readFailed(let status): return String(format: "CPU 状态读取失败（0x%08x）", status)
        case .invalidResponse: return "CPU 状态返回格式无效"
        case .unsupportedDriver: return "当前 CPU 监控驱动版本尚未支持"
        }
    }
}

/// Read-only adapter for AMDRyzenCPUPowerManagement's user client.
/// Selector 4 returns [package power, temperature, P-State, per-core MHz].
final class AMDProcessorTelemetry {
    private var connection: io_connect_t = 0
    private(set) var driverVersion = ""

    init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                   IOServiceMatching("AMDRyzenCPUPowerManagement"))
        guard service != 0 else { throw CPUTelemetryError.driverUnavailable }
        let status = IOServiceOpen(service, mach_task_self_, 0, &connection)
        IOObjectRelease(service)
        guard status == KERN_SUCCESS else { throw CPUTelemetryError.readFailed(status) }
        do {
            driverVersion = try readVersion()
            // This is a private ABI. Enable only the version whose selectors
            // and data layout have been checked against the upstream source.
            guard driverVersion == "0.7.2" else { throw CPUTelemetryError.unsupportedDriver(driverVersion) }
        } catch {
            IOServiceClose(connection)
            connection = 0
            throw error
        }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    func snapshot() throws -> CPUTelemetrySnapshot {
        let maxCores = 128
        var values = [Float](repeating: 0, count: maxCores + 3)
        var outputSize = values.count * MemoryLayout<Float>.size
        var scalarOutput: UInt64 = 0
        var scalarOutputCount: UInt32 = 1
        let status = values.withUnsafeMutableBytes { bytes in
            IOConnectCallMethod(connection, 4, nil, 0, nil, 0,
                                &scalarOutput, &scalarOutputCount,
                                bytes.baseAddress, &outputSize)
        }
        guard status == KERN_SUCCESS else { throw CPUTelemetryError.readFailed(status) }
        let metrics = try CPUTelemetryDecoder.metrics(values, byteCount: outputSize,
                                                      cores: scalarOutput, scalarCount: scalarOutputCount)
        let load = try? readLoad(coreCount: metrics.coreCount)
        return CPUTelemetrySnapshot(temperatureCelsius: metrics.temperatureCelsius,
                                    packagePowerWatts: metrics.packagePowerWatts,
                                    averageFrequencyGHz: metrics.averageFrequencyGHz,
                                    maximumFrequencyGHz: metrics.maximumFrequencyGHz,
                                    loadPercent: load, coreCount: metrics.coreCount)
    }

    private func readVersion() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 128)
        var byteCount = bytes.count
        let status = bytes.withUnsafeMutableBytes { buffer in
            IOConnectCallMethod(connection, 8, nil, 0, nil, 0, nil, nil, buffer.baseAddress, &byteCount)
        }
        guard status == KERN_SUCCESS else { throw CPUTelemetryError.readFailed(status) }
        guard byteCount > 1, byteCount <= bytes.count,
              let terminator = bytes[..<byteCount].firstIndex(of: 0),
              let version = String(bytes: bytes[..<terminator], encoding: .utf8), !version.isEmpty else {
            throw CPUTelemetryError.invalidResponse
        }
        return version
    }

    private func readLoad(coreCount: Int) throws -> Double {
        var values = [Float](repeating: 0, count: 128)
        var outputSize = values.count * MemoryLayout<Float>.size
        let status = values.withUnsafeMutableBytes { bytes in
            IOConnectCallMethod(connection, 6, nil, 0, nil, 0, nil, nil, bytes.baseAddress, &outputSize)
        }
        guard status == KERN_SUCCESS else { throw CPUTelemetryError.readFailed(status) }
        return try CPUTelemetryDecoder.load(values, byteCount: outputSize, coreCount: coreCount)
    }
}

/// Pure decoding keeps malformed driver responses testable without opening IOKit.
enum CPUTelemetryDecoder {
    static func metrics(_ values: [Float], byteCount: Int, cores: UInt64, scalarCount: UInt32) throws -> CPUTelemetrySnapshot {
        guard scalarCount == 1, (1...128).contains(cores),
              byteCount == (Int(cores) + 3) * MemoryLayout<Float>.size,
              values.count >= Int(cores) + 3 else { throw CPUTelemetryError.invalidResponse }
        let coreCount = Int(cores)

        let frequencies = values[3..<(coreCount + 3)].map(Double.init)
        guard frequencies.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 10_000 }),
              let maximum = frequencies.max() else {
            throw CPUTelemetryError.invalidResponse
        }
        let temperature = Double(values[1])
        let power = Double(values[0])
        guard temperature.isFinite, temperature > -30, temperature < 150,
              power.isFinite, power >= 0, power < 500 else {
            throw CPUTelemetryError.invalidResponse
        }
        return CPUTelemetrySnapshot(
            temperatureCelsius: Double(values[1]),
            packagePowerWatts: Double(values[0]),
            averageFrequencyGHz: frequencies.reduce(0, +) / Double(coreCount) / 1000,
            maximumFrequencyGHz: maximum / 1000,
            loadPercent: nil,
            coreCount: coreCount
        )
    }

    static func load(_ values: [Float], byteCount: Int, coreCount: Int) throws -> Double {
        guard (1...128).contains(coreCount), values.count >= coreCount,
              byteCount == coreCount * MemoryLayout<Float>.size else {
            throw CPUTelemetryError.invalidResponse
        }
        let cores = values.prefix(coreCount)
        guard cores.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else { throw CPUTelemetryError.invalidResponse }
        let average = cores.map(Double.init).reduce(0, +) / Double(coreCount)
        return average * 100
    }
}
