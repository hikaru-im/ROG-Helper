import Foundation
import IOKit

// Read the same registry property used by MaciASL; never execute AML.
let service = IOServiceGetMatchingService(kIOMainPortDefault,
    IOServiceMatching("AppleACPIPlatformExpert"))
guard service != 0 else { fatalError("AppleACPIPlatformExpert unavailable") }
defer { IOObjectRelease(service) }
guard let property = IORegistryEntryCreateCFProperty(service,
    "ACPI Tables" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
    let tables = property as? [String: Data], let dsdt = tables["DSDT"] else {
    print("ACPI Tables/DSDT is not exposed by this macOS kernel.")
    exit(1)
}
let hash = dsdt.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
print("DSDT bytes: \(dsdt.count), FNV-1a: \(String(hash, radix: 16))")
if CommandLine.arguments.count == 2 {
    try dsdt.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .withoutOverwriting)
}
