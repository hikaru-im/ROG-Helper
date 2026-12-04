import Foundation
import ROGACPIBridgeKit
import ROGXPCProtocol

// rog-helperd — privileged performance helper for ROG-Helper.
//
// Normal mode: serve the Mach service declared by the launchd plist.
// Diagnostic modes never install anything and never write a thermal mode.

let daemonArguments = Array(CommandLine.arguments.dropFirst())

/// Reports what this process can reach right now. Needs root, because the
/// direct kernel channel is the one the daemon itself uses.
func runSelfCheck() -> Never {
    do {
        let channel = try ROGACPIKernelChannel()
        let metadata = try channel.metadata()
        print("bridge: abi=\(metadata.abi) profile=\(metadata.firmwareProfile) write=\(metadata.supportsThermalModeWrite)")
        let raw = try channel.queryCapability()
        let capability = try ROGACPIBridgeClient.decodeCapability(raw.reply, byteCount: raw.byteCount)
        print(String(format: "capability: 0x%08x request=%llu", capability.rawValue, capability.requestID))
        exit(0)
    } catch {
        print("self-check failed: \(error.localizedDescription)")
        exit(1)
    }
}

/// Diagnostic only. It checks the code signature of an existing PID and never
/// models an accepted XPC connection; live writes always require audit-token
/// identity captured by the listener.
func runPeerCheck(pid: Int32) -> Never {
    let policy = ROGBridgeTrustPolicy.standard
    let identity = ROGBridgePeerInspector.diagnosticIdentity(pid: pid, uid: geteuid(), policy: policy)
    print("peer: \(identity.description)")
    print("check: \(identity.diagnostics)")
    do {
        let allowList = try policy.loadAllowList()
        if let cdhash = identity.cdhash {
            print("allow-list: \(allowList.contains(cdhash) ? "exact-cdhash match" : "no exact-cdhash match")")
        } else {
            print("allow-list: not checked (no validated code identity)")
        }
    } catch {
        print("allow-list: invalid — \(error)")
    }
    print("authorization: diagnostic only; live XPC authorization requires an audit token")
    exit(0)
}

if daemonArguments.contains("--self-check") { runSelfCheck() }

if let index = daemonArguments.firstIndex(of: "--peer-check"), index + 1 < daemonArguments.count,
   let pid = Int32(daemonArguments[index + 1]) {
    runPeerCheck(pid: pid)
}

if daemonArguments.contains("--help") {
    print("用法: rog-helperd [--self-check | --peer-check <pid>]")
    print("无参数时作为 launchd 守护进程运行（Mach service \(rogBridgeXPCServiceName)）。")
    exit(0)
}

let powerLifecycle = ROGPowerLifecycle()
let powerObserver = ROGDaemonPowerObserver(lifecycle: powerLifecycle)
if !powerObserver.isMonitoring {
    rogBridgeLog.error("power notifications unavailable; factory baselines are not invalidated on sleep")
}
let daemon = ROGBridgeDaemon(executor: ROGBridgeExecutor(powerLifecycle: powerLifecycle))
let listener = NSXPCListener(machServiceName: rogBridgeXPCServiceName)
listener.delegate = daemon
listener.resume()
rogBridgeLog.notice("rog-helperd listening on \(rogBridgeXPCServiceName, privacy: .public)")
RunLoop.current.run()
