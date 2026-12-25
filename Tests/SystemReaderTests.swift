// Run Tests/run-cli-tests.sh. These checks only read sensor and kernel counters.
import Foundation
import Darwin
import IOKit
@testable import MacStat

@main
enum SystemReaderTests {
    static func main() {
        // Actual float payloads from Apple Silicon, plus the fixed-point Intel formats.
        let gpu = SMCValue(type: fourCC("flt "), bytes: [0x66, 0x96, 0x20, 0x42])
        precondition(abs(gpu.temperature! - 40.14687) < 0.001)
        let cpu = SMCValue(type: fourCC("flt "), bytes: [0x00, 0x30, 0x41, 0x42])
        precondition(cpu.temperature == 48.296875)
        precondition(SMCValue(type: fourCC("sp78"), bytes: [0x28, 0x80]).temperature == 40.5)
        precondition(SMCValue(type: fourCC("fpe2"), bytes: [0x1f, 0x40]).rpm == 2000)
        precondition(SMCValue(type: fourCC("flt "), bytes: [0, 0, 0xc0, 0x7f]).temperature == nil)
        precondition(SMCValue(type: fourCC("flt "), bytes: [0x28, 0x80]).temperature == nil)
        precondition(SMCValue(type: fourCC("ui16"), bytes: [0x28, 0x80]).temperature == nil)
        checkSamplingResources()
    }

    private static func sendReferences(_ port: mach_port_t) -> mach_port_urefs_t {
        var count: mach_port_urefs_t = 0
        precondition(mach_port_get_refs(mach_task_self_, port, mach_port_right_t(MACH_PORT_RIGHT_SEND),
                                        &count) == KERN_SUCCESS)
        return count
    }

    private static func checkSamplingResources() {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var iter: io_iterator_t = 0
        precondition(IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"),
                                                  &iter) == KERN_SUCCESS)
        defer { IOObjectRelease(iter) }
        var drives: [io_object_t] = []
        defer { drives.forEach { IOObjectRelease($0) } }
        while case let drive = IOIteratorNext(iter), drive != IO_OBJECT_NULL {
            drives.append(drive)
        }
        var rates = RateSamples()
        precondition(rates.readCPUUsage() == nil)
        precondition(rates.readDiskIO() == nil)
        precondition(readMemoryInfo() != nil)
        let ports = [host] + drives
        let initial = ports.map(sendReferences)
        for _ in 0..<20 {
            _ = rates.readCPUUsage()
            _ = rates.readDiskIO()
            _ = readMemoryInfo()
        }
        precondition(ports.map(sendReferences) == initial, "Sampling leaked Mach or IOKit references")
        for drive in drives {
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(drive, &id) == KERN_SUCCESS,
                  IORegistryEntryCreateCFProperty(drive, "Statistics" as CFString,
                                                  kCFAllocatorDefault, 0)?.takeRetainedValue() != nil else { continue }
            precondition(rates.disk?.drives[id] != nil, "Missing block device counters")
        }
        print("Passed: SMC decoding, stable Mach and IOKit references, \(rates.disk?.drives.count ?? 0) drives sampled")
    }
}
