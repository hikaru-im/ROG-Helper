import Foundation
import IOKit.hid

final class HIDDeviceLocator {
    private let manager: IOHIDManager

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // A nil matching dictionary means all HID devices. Without this explicit
        // call IOHIDManagerCopyDevices can return an empty set on Tahoe.
        IOHIDManagerSetDeviceMatching(manager, nil)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    deinit {
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func allDevices() -> [IOHIDDevice] {
        guard let set = IOHIDManagerCopyDevices(manager) else { return [] }
        return (set as NSSet).allObjects as! [IOHIDDevice]
    }

    func matching(_ profile: ROGDeviceProfile) -> [IOHIDDevice] {
        allDevices().filter {
            value($0, kIOHIDVendorIDKey) == profile.match.vendorID &&
            value($0, kIOHIDProductIDKey) == profile.match.productID
        }
    }

    func info(for device: IOHIDDevice) -> HIDDeviceInfo {
        HIDDeviceInfo(
            vendorID: value(device, kIOHIDVendorIDKey),
            productID: value(device, kIOHIDProductIDKey),
            usagePage: value(device, kIOHIDPrimaryUsagePageKey),
            usage: value(device, kIOHIDPrimaryUsageKey),
            product: (IOHIDDeviceGetProperty(device, cf(kIOHIDProductKey)) as? String) ?? ""
        )
    }

    func usagePage(of device: IOHIDDevice) -> Int {
        value(device, kIOHIDPrimaryUsagePageKey)
    }

    func usage(of device: IOHIDDevice) -> Int {
        value(device, kIOHIDPrimaryUsageKey)
    }

    func featureReportLength(of device: IOHIDDevice) -> Int {
        value(device, kIOHIDMaxFeatureReportSizeKey)
    }

    private func value(_ device: IOHIDDevice, _ key: String) -> Int {
        (IOHIDDeviceGetProperty(device, cf(key)) as? NSNumber)?.intValue ?? 0
    }

    private func cf(_ key: String) -> CFString {
        key as NSString as CFString
    }
}

struct HIDFeatureTransport {
    func getFeatureReport(device: IOHIDDevice, id: CFIndex, length requestedLength: Int) -> (result: IOReturn, report: [UInt8], actualLength: Int) {
        var report = [UInt8](repeating: 0, count: requestedLength)
        var length = report.count
        let result = report.withUnsafeMutableBufferPointer { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
            return IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, id, base, &length)
        }
        return (result, Array(report.prefix(length)), length)
    }

    func setFeatureReport(device: IOHIDDevice, report: [UInt8]) -> IOReturn {
        report.withUnsafeBufferPointer { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
            return IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeFeature,
                CFIndex(report[0]),
                UnsafeMutablePointer(mutating: base),
                report.count
            )
        }
    }

    func setOutputReport(device: IOHIDDevice, report: [UInt8]) -> IOReturn {
        report.withUnsafeBufferPointer { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
            return IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeOutput,
                CFIndex(report[0]),
                base,
                report.count
            )
        }
    }
}
