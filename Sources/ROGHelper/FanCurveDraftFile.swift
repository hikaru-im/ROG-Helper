import Foundation
import ROGACPIBridgeKit

/// Only explicit open/save panels call this. Never auto-load a file at startup
/// or confuse a local draft document with the persistent firmware-intent audit.
enum FanCurveDraftFile {
    static func read(from url: URL) throws -> Data {
        guard url.isFileURL,
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ROGFanCurveDraftDocumentError.invalid("请选择本地普通 JSON 文件")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: ROGFanCurveDraftDocument.maximumBytes + 1) ?? Data()
        guard !data.isEmpty, data.count <= ROGFanCurveDraftDocument.maximumBytes else {
            throw ROGFanCurveDraftDocumentError.invalid("文件为空或超过 16 KiB")
        }
        return data
    }

    static func write(_ data: Data, to url: URL) throws {
        guard url.isFileURL else { throw ROGFanCurveDraftDocumentError.invalid("只能保存为本地文件") }
        _ = try ROGFanCurveDraftDocument(data: data)
        try data.write(to: url, options: .atomic)
    }
}
