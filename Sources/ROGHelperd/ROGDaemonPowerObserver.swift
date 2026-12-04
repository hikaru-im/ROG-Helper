import Foundation
import IOKit
import IOKit.pwr_mgt
import ROGBridgePeer

enum ROGDaemonPowerMessage {
    static let canSleep = ROGPowerMessageCanSleep()
    static let willSleep = ROGPowerMessageWillSleep()
    static let willPowerOn = ROGPowerMessageWillPowerOn()
    static let hasPoweredOn = ROGPowerMessageHasPoweredOn()
}

/// Sleep and wake may reset the EC fan state, so factory baselines read
/// before either one are discarded. The counter is lock-protected because the
/// callback must not wait for the executor actor.
final class ROGPowerLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    init() {}

    var revision: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    func invalidate() { lock.lock(); generation &+= 1; lock.unlock() }
}

/// Pure routing seam for tests. Acknowledgements must not wait for the actor
/// or AML; this observer never vetoes or requests system sleep.
func rogRouteDaemonPowerMessage(_ type: UInt32, token: Int,
                                lifecycle: ROGPowerLifecycle,
                                acknowledge: (Int) -> Void) {
    switch type {
    case ROGDaemonPowerMessage.canSleep: acknowledge(token)
    case ROGDaemonPowerMessage.willSleep:
        lifecycle.invalidate()
        acknowledge(token)
    case ROGDaemonPowerMessage.willPowerOn, ROGDaemonPowerMessage.hasPoweredOn:
        lifecycle.invalidate()
    default: break
    }
}

/// Process-lifetime production observer. It is created only in daemon service
/// mode, never by build/preflight/tests/--help. No power assertion is taken.
final class ROGDaemonPowerObserver {
    private let lifecycle: ROGPowerLifecycle
    private let queue = DispatchQueue(label: "com.hikaru.rog-helper.power", qos: .utility)
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var root: io_connect_t = 0
    private(set) var isMonitoring = false

    init(lifecycle: ROGPowerLifecycle) {
        self.lifecycle = lifecycle
        root = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &notificationPort,
            { context, _, type, argument in
                guard let context else { return }
                let observer = Unmanaged<ROGDaemonPowerObserver>.fromOpaque(context).takeUnretainedValue()
                rogRouteDaemonPowerMessage(type, token: Int(bitPattern: argument),
                    lifecycle: observer.lifecycle) { token in
                        _ = IOAllowPowerChange(observer.root, token)
                    }
            }, &notifier)
        guard root != 0, let notificationPort else {
            if notifier != 0 { _ = IODeregisterForSystemPower(&notifier) }
            if let notificationPort { IONotificationPortDestroy(notificationPort) }
            if root != 0 { IOServiceClose(root) }
            self.notificationPort = nil
            root = 0
            return
        }
        IONotificationPortSetDispatchQueue(notificationPort, queue)
        isMonitoring = true
    }
    // Kept alive by the daemon main scope until process exit.
}
