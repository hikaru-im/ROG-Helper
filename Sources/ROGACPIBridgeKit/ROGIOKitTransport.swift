import Foundation
import IOKit
import Dispatch
import ROGBridgeProtocol

private final class ROGATKEventHandlerBox: @unchecked Sendable {
    let handler: @Sendable ([UInt32]) -> Void
    init(_ handler: @escaping @Sendable ([UInt32]) -> Void) { self.handler = handler }
}

/// Polls the bridge's safe queue-drain selector on a private queue.
///
/// The bridge's kernel-callback registration path copied the caller's async
/// reference and later released it as if it owned a second send right. That
/// caused a kernel panic in `ipc_port_release_send`. This poller deliberately
/// never opens the async registration selectors.
final class ROGATKEventPoller: @unchecked Sendable {
    typealias Drain = @Sendable () throws -> [UInt32]

    private let lock = NSLock()
    private let queue: DispatchQueue
    private let interval: DispatchTimeInterval
    private let leeway: DispatchTimeInterval
    private let drain: Drain
    private let handler: ROGATKEventHandlerBox
    private var timer: DispatchSourceTimer?
    private var active = false

    init(queue: DispatchQueue = DispatchQueue(label: "com.hikaru.rog-helper.atk-events"),
         interval: DispatchTimeInterval = .milliseconds(250),
         leeway: DispatchTimeInterval = .milliseconds(50),
         drain: @escaping Drain,
         handler: @escaping @Sendable ([UInt32]) -> Void) {
        self.queue = queue
        self.interval = interval
        self.leeway = leeway
        self.drain = drain
        self.handler = ROGATKEventHandlerBox(handler)
    }

    func start() {
        lock.lock()
        guard timer == nil else {
            lock.unlock()
            return
        }
        active = true
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pollOnce()
        }
        self.timer = timer
        lock.unlock()
        timer.resume()
    }

    func stop() {
        lock.lock()
        active = false
        let timer = timer
        self.timer = nil
        lock.unlock()
        timer?.setEventHandler {}
        timer?.cancel()
    }

    deinit { stop() }

    private func pollOnce() {
        do {
            let codes = try drain()
            guard !codes.isEmpty else { return }
            lock.lock()
            let shouldDeliver = active
            lock.unlock()
            if shouldDeliver { handler.handler(codes) }
        } catch {
            // A transient bridge/firmware failure leaves the poller alive; a
            // later tick can recover without registering another kernel ref.
        }
    }
}

/// Direct kernel channel. macOS only lets a root task open this user client, so
/// the GUI goes through the daemon instead; this path stays for `sudo` CLI use
/// and as the recovery route when the daemon is unavailable or misconfigured.
final class ROGIOKitTransport: ROGACPITransport, @unchecked Sendable {
    private let service: io_service_t
    private var connection: io_connect_t = 0
    private let connectionLock = NSLock()
    private var eventPoller: ROGATKEventPoller?

    init() throws {
        service = IOServiceGetMatchingService(kIOMainPortDefault,
                                              IOServiceMatching(ROG_ACPI_BRIDGE_SERVICE))
        guard service != 0 else { throw ROGACPIBridgeError.bridgeUnavailable }
    }

    deinit {
        stopATKEvents()
        if connection != 0 { IOServiceClose(connection) }
        if service != 0 { IOObjectRelease(service) }
    }

    func metadata() throws -> ROGACPIBridgeMetadata {
        guard let abi = property("BridgeABI"), CFGetTypeID(abi) == CFNumberGetTypeID(),
              let write = property("SupportsThermalModeWrite"), CFGetTypeID(write) == CFBooleanGetTypeID(),
              let profile = property("FirmwareProfile"), CFGetTypeID(profile) == CFStringGetTypeID(),
              let abiNumber = abi as? NSNumber, let writeNumber = write as? NSNumber,
              let profileString = profile as? String else {
            throw ROGACPIBridgeError.incompatibleBridge
        }
        return ROGACPIBridgeMetadata(abi: abiNumber.uint64Value,
                                     supportsThermalModeWrite: writeNumber.boolValue,
                                     firmwareProfile: profileString,
                                     supportsFanSpeedRead: (property("SupportsFanSpeedRead") as? Bool) == true,
                                     supportsFactoryFanCurveRead: (property("SupportsFactoryFanCurveRead") as? Bool) == true,
                                     supportsFanCurveWrite: (property("SupportsFanCurveWrite") as? Bool) == true,
                                     supportsBatteryLimit: (property("SupportsBatteryLimit") as? Bool) == true,
                                     supportsScreenOverdrive: (property("SupportsScreenOverdrive") as? Bool) == true,
                                     supportsOverdriveSupport: (property("SupportsOverdriveSupport") as? Bool) == true,
                                     supportsKeyboardBrightnessWrite: (property("SupportsKeyboardBrightnessWrite") as? Bool) == true,
                                     supportsATKEvents: (property("SupportsATKEvents") as? Bool) == true,
                                     supportsATKEventPolling: (property("SupportsATKEventPolling") as? Bool) == true,
                                     supportsATKEventInitialization: (property("SupportsATKEventInitialization") as? Bool) == true)
    }

    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_QUERY_CAPABILITY, scalar: nil)
    }

    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_SET_THERMAL_MODE, scalar: UInt64(mode))
    }

    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_QUERY_FAN_SPEED, scalar: UInt64(channel.rawValue))
    }

    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        try openConnection()
        var reply = ROGACPIFanCurveReply()
        var count = MemoryLayout<ROGACPIFanCurveReply>.size
        let input: [UInt64] = [UInt64(channel.rawValue), UInt64(mode.rawValue)]
        let status = input.withUnsafeBufferPointer { scalars in
            withUnsafeMutableBytes(of: &reply) { bytes in
                IOConnectCallMethod(connection, ROG_ACPI_QUERY_FACTORY_FAN_CURVE,
                                    scalars.baseAddress, 2, nil, 0, nil, nil, bytes.baseAddress, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw ROGACPIBridgeError.queryFailed(status) }
        return (reply, count)
    }

    private func openConnection() throws {
        if connection == 0 {
            let status = IOServiceOpen(service, mach_task_self_, 0, &connection)
            guard status == KERN_SUCCESS else {
                // Close any unexpected partial connection before reporting the failure.
                if connection != 0 { IOServiceClose(connection); connection = 0 }
                if status == kIOReturnNotPrivileged { throw ROGACPIBridgeError.permissionDenied }
                throw ROGACPIBridgeError.openFailed(status)
            }
        }
    }

    func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try metadata().supportsFanCurveWrite else { throw ROGACPIBridgeError.fanCurveWriteUnavailable }
        connectionLock.lock()
        defer { connectionLock.unlock() }
        try openConnection()
        var reply = ROGACPIReply()
        var count = MemoryLayout<ROGACPIReply>.size
        var channel = UInt64(request.channel.rawValue)
        let status = request.bytes.withUnsafeBytes { input in
            withUnsafeMutableBytes(of: &reply) { output in
                IOConnectCallMethod(connection, ROG_ACPI_SET_FAN_CURVE, &channel, 1,
                                    input.baseAddress, input.count, nil, nil, output.baseAddress, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw ROGACPIBridgeError.queryFailed(status) }
        return (reply, count)
    }

    private func call(_ selector: UInt32, scalar: UInt64?) throws -> (reply: ROGACPIReply, byteCount: Int) {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        try openConnection()
        var reply = ROGACPIReply()
        var byteCount = MemoryLayout<ROGACPIReply>.size
        var input = scalar ?? 0
        let status: kern_return_t
        if scalar == nil {
            status = withUnsafeMutableBytes(of: &reply) { bytes in
                IOConnectCallMethod(connection, selector, nil, 0, nil, 0, nil, nil,
                                    bytes.baseAddress, &byteCount)
            }
        } else {
            status = withUnsafeMutableBytes(of: &reply) { bytes in
                IOConnectCallMethod(connection, selector, &input, 1, nil, 0, nil, nil,
                                    bytes.baseAddress, &byteCount)
            }
        }
        guard status == KERN_SUCCESS else {
            if status == kIOReturnNotPrivileged { throw ROGACPIBridgeError.permissionDenied }
            throw ROGACPIBridgeError.queryFailed(status)
        }
        return (reply, byteCount)
    }

    func queryBatteryLimit() throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_QUERY_BATTERY_LIMIT, scalar: nil)
    }

    func requestBatteryLimit(_ limit: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_SET_BATTERY_LIMIT, scalar: UInt64(limit))
    }

    func queryScreenOverdrive() throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_QUERY_SCREEN_OVERDRIVE, scalar: nil)
    }

    func requestScreenOverdrive(_ enabled: Bool) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_SET_SCREEN_OVERDRIVE, scalar: enabled ? 1 : 0)
    }

    func queryOverdriveSupport() throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_QUERY_OVERDRIVE_SUPPORT, scalar: nil)
    }

    func requestKeyboardBrightness(_ level: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try call(ROG_ACPI_SET_KEYBOARD_BRIGHTNESS, scalar: UInt64(level))
    }

    func drainATKEvents() throws -> [UInt32] {
        var codes: [UInt32] = []
        for _ in 0..<Int(ROG_ACPI_ATK_EVENT_QUEUE_DEPTH) {
            let raw = try call(ROG_ACPI_QUERY_ATK_EVENT, scalar: nil)
            guard raw.reply.evaluationStatus == 0,
                  raw.reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue,
                  ROGIsATKEventQueueEmpty(raw.reply.rawValue) == 0,
                  ROGIsATKEventUnsupported(raw.reply.rawValue) == 0,
                  raw.reply.rawValue <= UInt32.max else { break }
            codes.append(UInt32(raw.reply.rawValue))
        }
        return codes
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws {
        stopATKEvents()
        let capabilities = try metadata()
        guard capabilities.supportsATKEventPolling,
              capabilities.supportsATKEventInitialization else {
            throw ROGACPIBridgeError.controlUnavailable
        }
        connectionLock.lock()
        do {
            try openConnection()
        } catch {
            connectionLock.unlock()
            throw error
        }
        connectionLock.unlock()
        let initialized = try call(ROG_ACPI_INITIALIZE_ATK_EVENTS, scalar: nil)
        guard initialized.byteCount == MemoryLayout<ROGACPIReply>.size,
              initialized.reply.magic == ROG_ACPI_BRIDGE_MAGIC,
              initialized.reply.abi == ROG_ACPI_BRIDGE_ABI,
              initialized.reply.evaluationStatus == 0,
              initialized.reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue,
              initialized.reply.rawValue == 1 else {
            throw ROGACPIBridgeError.invalidControlValue(
                initialized.reply.rawValue, requestID: initialized.reply.requestID)
        }
        // Drain once before reporting success so an unsupported or broken
        // query path is surfaced to the caller instead of a silent subscription.
        _ = try drainATKEvents()
        let poller = ROGATKEventPoller(drain: { [weak self] in
            guard let self else { return [] }
            return try self.drainATKEvents()
        }, handler: handler)
        eventPoller = poller
        poller.start()
    }

    private func stopATKEvents() {
        eventPoller?.stop()
        eventPoller = nil
    }

    private func property(_ name: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
