import Foundation
import IOKit.hid
import ROGBridgeProtocol

struct ROGShortcutEvent: Sendable, Equatable {
    enum Source: Sendable, Equatable {
        case hid
        case acpi
    }

    let reportID: UInt8
    let code: UInt8
    let report: [UInt8]
    let receivedAt: Date
    var source: Source = .hid

    var summary: String {
        let raw = report.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " ")
        let prefix = source == .acpi ? "ACPI 事件码" : "报告码"
        return String(format: "%@ 0x%02X（%d） · %@", prefix, code, code, raw)
    }
}

/// The ASUS input report uses report ID 0x5A and places the event code in the
/// first byte after the report ID. This decoder is intentionally independent of
/// IOKit so report framing can be tested without touching the real keyboard.
enum ROGShortcutEventDecoder {
    static let inputReportID: UInt8 = 0x5a
    static let ignoredEventCode: UInt8 = 236

    static func decode(reportID: UInt32, bytes: [UInt8], at date: Date = Date()) -> ROGShortcutEvent? {
        guard !bytes.isEmpty,
              reportID == UInt32(inputReportID) || (reportID == 0 && bytes.first == inputReportID) else { return nil }
        var report = bytes
        if report.first != inputReportID {
            report.insert(inputReportID, at: 0)
        }
        guard report.count > 1, report[0] == inputReportID else { return nil }
        let code = report[1]
        guard code != 0, code != ignoredEventCode else { return nil }
        return ROGShortcutEvent(reportID: inputReportID, code: code, report: report,
                                receivedAt: date)
    }

    /// ATKD `GANQ` returns one reviewed firmware event code. No HID report
    /// bytes are fabricated: the report field is only a diagnostic envelope.
    static func decodeATKCode(_ rawCode: UInt32, at date: Date = Date()) -> ROGShortcutEvent? {
        guard rawCode > 0, rawCode <= UInt8.max,
              rawCode != UInt32(ROG_ACPI_ATK_EVENT_QUEUE_EMPTY_LOW & 0xff),
              rawCode != UInt32(ROG_ACPI_ATK_EVENT_UNSUPPORTED_LOW & 0xff) else { return nil }
        let code = UInt8(rawCode)
        guard code != ignoredEventCode else { return nil }
        return ROGShortcutEvent(reportID: 0xff, code: code,
                                report: [0xff, code], receivedAt: date, source: .acpi)
    }
}

/// Read-only listener for the ASUS N-KEY input interface. It does not call
/// IOHIDDeviceSetReport or the ASUS input initialization command.
final class ROGShortcutMonitor: @unchecked Sendable {
    private let manager: IOHIDManager
    private let handler: @MainActor (ROGShortcutEvent) -> Void
    private var isActive = false

    init(profile: ROGDeviceProfile, handler: @escaping @MainActor (ROGShortcutEvent) -> Void) {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.handler = handler

        guard case let .hidInputReports(usagePage, usage, reportID) = profile.backends.shortcuts else {
            preconditionFailure("Shortcut monitor requires an HID input-report backend")
        }
        let matching: [String: Any] = [
            kIOHIDVendorIDKey: profile.match.vendorID,
            kIOHIDProductIDKey: profile.match.productID,
            kIOHIDPrimaryUsagePageKey: usagePage,
            kIOHIDPrimaryUsageKey: usage
        ]
        precondition(reportID == ROGShortcutEventDecoder.inputReportID)
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        IOHIDManagerRegisterInputReportCallback(manager, Self.inputReportCallback,
                                                Unmanaged.passUnretained(self).toOpaque())
    }

    func start() -> Bool {
        guard !isActive else { return true }
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else { return false }
        guard let devices = IOHIDManagerCopyDevices(manager), CFSetGetCount(devices) > 0 else {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            return false
        }
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        isActive = true
        return true
    }

    func stop() {
        guard isActive else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        isActive = false
    }

    deinit {
        stop()
    }

    private static let inputReportCallback: IOHIDReportCallback = { context, result, _, _, reportID, report, reportLength in
        guard result == kIOReturnSuccess, let context, reportLength > 0 else { return }
        let monitor = Unmanaged<ROGShortcutMonitor>.fromOpaque(context).takeUnretainedValue()
        let bytes = Array(UnsafeBufferPointer(start: report, count: reportLength))
        guard let event = ROGShortcutEventDecoder.decode(reportID: reportID, bytes: bytes) else { return }
        Task { @MainActor in
            monitor.handler(event)
        }
    }
}
