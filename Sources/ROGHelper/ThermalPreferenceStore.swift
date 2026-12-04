import Foundation
import ROGACPIBridgeKit

/// Local target state used to restore the thermal profile after App launch and
/// system wake. It is a saved intent, not a firmware readback.
@MainActor
final class ThermalPreferenceStore {
    private enum Key {
        static let targetMode = "thermal.targetMode.v1"
        static func fanCurve(_ mode: PerformanceMode) -> String {
            "thermal.fanCurve.v1.\(mode.rawValue)"
        }
    }

    static let standard = ThermalPreferenceStore(defaults: .standard)

    private let defaults: UserDefaults?

    init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    var isPersistent: Bool { defaults != nil }

    var targetMode: PerformanceMode {
        guard let defaults,
              let raw = Self.integer(defaults.object(forKey: Key.targetMode)),
              let mode = PerformanceMode(rawValue: raw) else { return .balanced }
        return mode
    }

    func setTargetMode(_ mode: PerformanceMode) {
        defaults?.set(mode.rawValue, forKey: Key.targetMode)
    }

    func fanCurveData(for mode: PerformanceMode) -> Data? {
        guard let data = defaults?.data(forKey: Key.fanCurve(mode)),
              !data.isEmpty,
              data.count <= ROGFanCurveDraftDocument.maximumBytes else { return nil }
        return data
    }

    func hasFanCurveData(for mode: PerformanceMode) -> Bool {
        defaults?.object(forKey: Key.fanCurve(mode)) != nil
    }

    func setFanCurveData(_ data: Data, for mode: PerformanceMode) throws {
        let document = try ROGFanCurveDraftDocument(data: data)
        guard document.curveMode == ROGFanCurveMode(rawValue: UInt32(mode.rawValue)) else {
            throw ROGFanCurveDraftDocumentError.invalid("保存的风扇曲线与目标档位不一致")
        }
        defaults?.set(data, forKey: Key.fanCurve(mode))
    }

    func removeFanCurveData(for mode: PerformanceMode) {
        defaults?.removeObject(forKey: Key.fanCurve(mode))
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"]
                .contains(String(cString: number.objCType)) else { return nil }
        return number.intValue
    }
}
