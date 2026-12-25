import Foundation
import Darwin
import IOKit
import IOKit.ps
import IOKit.storage

struct MemoryInfo {
    var totalGB: Double
    var usedGB: Double
    var freeGB: Double
    var usedPercent: Int
}

struct CPUUsage {
    var userPercent: Double
    var systemPercent: Double
    var idlePercent: Double
    var totalPercent: Double { userPercent + systemPercent }
}

struct NetworkThroughput {
    var rxBytesPerSec: Int64
    var txBytesPerSec: Int64
}

struct DiskUsage {
    var totalGB: Double
    var usedGB: Double
    var freeGB: Double
    var usedPercent: Int
}

struct BatteryInfo {
    var percent: Int
    var isCharging: Bool
}

struct DiskIOStats {
    var readBytesPerSec: Int64
    var writeBytesPerSec: Int64
}

// MARK: Memory

func readMemoryInfo() -> MemoryInfo? {
    var vmStats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let kr = withUnsafeMutablePointer(to: &vmStats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }

    let pageSize = Int64(vm_page_size)
    let totalMem = Int64(ProcessInfo.processInfo.physicalMemory)

    let active   = Int64(vmStats.active_count)   * pageSize
    let wired    = Int64(vmStats.wire_count)      * pageSize
    let compressed = Int64(vmStats.compressor_page_count) * pageSize
    let used     = active + wired + compressed
    let free     = totalMem - used
    let totalGB  = Double(totalMem) / 1_073_741_824
    let usedGB   = Double(used) / 1_073_741_824
    let freeGB   = Double(free) / 1_073_741_824
    let pct      = totalMem > 0 ? Int(Double(used) / Double(totalMem) * 100) : 0
    return MemoryInfo(totalGB: totalGB, usedGB: usedGB, freeGB: freeGB, usedPercent: pct)
}

/// Each continuously visible rate needs two samples of its own.
struct RateSamples {
    var cpu: (user: UInt64, sys: UInt64, idle: UInt64)?
    var network: (rx: Int64, tx: Int64, time: TimeInterval)?
    var disk: (drives: [UInt64: (read: Int64, write: Int64)], time: TimeInterval)?

    mutating func readCPUUsage() -> CPUUsage? {
        var numCPU: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numInfo: mach_msg_type_number_t = 0
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let kr = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &numCPU, &cpuInfo, &numInfo)
        guard kr == KERN_SUCCESS, let info = cpuInfo else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(numInfo) * vm_size_t(MemoryLayout<integer_t>.size)) }

        var user: UInt64 = 0, sys: UInt64 = 0, idle: UInt64 = 0
        let stride = Int(CPU_STATE_MAX)
        for i in 0..<Int(numCPU) {
            user += UInt64(UInt32(bitPattern: info[i * stride + Int(CPU_STATE_USER)]))
            sys  += UInt64(UInt32(bitPattern: info[i * stride + Int(CPU_STATE_SYSTEM)]))
            idle += UInt64(UInt32(bitPattern: info[i * stride + Int(CPU_STATE_IDLE)]))
                 + UInt64(UInt32(bitPattern: info[i * stride + Int(CPU_STATE_NICE)]))
        }
        let previous = cpu
        cpu = (user, sys, idle)
        guard let previous, user >= previous.user, sys >= previous.sys, idle >= previous.idle else { return nil }
        let dUser = user - previous.user
        let dSys = sys - previous.sys
        let dIdle = idle - previous.idle
        let dTotal = dUser + dSys + dIdle
        guard dTotal > 0 else { return nil }

        return CPUUsage(
            userPercent:   Double(dUser)  / Double(dTotal) * 100,
            systemPercent: Double(dSys)   / Double(dTotal) * 100,
            idlePercent:   Double(dIdle)  / Double(dTotal) * 100
        )
    }

    mutating func readNetworkThroughput() -> NetworkThroughput? {
        var ifaddrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrs) == 0, let first = ifaddrs else { return nil }
        defer { freeifaddrs(first) }

        var rx: Int64 = 0, tx: Int64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = cursor {
            let addr = cur.pointee
            if addr.ifa_addr?.pointee.sa_family == UInt8(AF_LINK) {
                if let data = addr.ifa_data?.assumingMemoryBound(to: if_data.self) {
                    rx += Int64(data.pointee.ifi_ibytes)
                    tx += Int64(data.pointee.ifi_obytes)
                }
            }
            cursor = addr.ifa_next
        }

        let now = ProcessInfo.processInfo.systemUptime
        let previous = network
        network = (rx, tx, now)
        guard let previous, now > previous.time else { return nil }
        let dt = now - previous.time
        return NetworkThroughput(
            rxBytesPerSec: max(0, Int64(Double(rx - previous.rx) / dt)),
            txBytesPerSec: max(0, Int64(Double(tx - previous.tx) / dt))
        )
    }

    mutating func readDiskIO() -> DiskIOStats? {
        var iter: io_iterator_t = 0
        let matching = IOServiceMatching(kIOBlockStorageDriverClass)
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }

        var drives: [UInt64: (read: Int64, write: Int64)] = [:]
        let statisticsKey = kIOBlockStorageDriverStatisticsKey as CFString
        while case let drive = IOIteratorNext(iter), drive != IO_OBJECT_NULL {
            defer { IOObjectRelease(drive) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(drive, &id) == KERN_SUCCESS,
                  let stats = IORegistryEntryCreateCFProperty(drive, statisticsKey, kCFAllocatorDefault, 0)?
                      .takeRetainedValue() as? [String: Any],
                  let read = stats[kIOBlockStorageDriverStatisticsBytesReadKey] as? NSNumber,
                  let write = (stats[kIOBlockStorageDriverStatisticsBytesWrittenKey] ?? stats["Bytes (Written)"])
                      as? NSNumber else { continue }
            drives[id] = (read.int64Value, write.int64Value)
        }

        let now = ProcessInfo.processInfo.systemUptime
        let previous = disk
        disk = (drives, now)
        guard let previous, now > previous.time, !drives.isEmpty else { return nil }
        // A newly attached disk's lifetime counters are not activity in this interval.
        var read: Int64 = 0, write: Int64 = 0
        for (id, counters) in drives {
            guard let last = previous.drives[id] else { continue }
            read += max(0, counters.read - last.read)
            write += max(0, counters.write - last.write)
        }
        let dt = now - previous.time
        return DiskIOStats(readBytesPerSec: Int64(Double(read) / dt),
                           writeBytesPerSec: Int64(Double(write) / dt))
    }
}

// MARK: Battery

func readBatteryInfo() -> BatteryInfo? {
    let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    let list = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as [AnyObject]
    guard let src = list.first,
          let desc = IOPSGetPowerSourceDescription(snapshot, src).takeUnretainedValue() as? [String: Any],
          let pct = desc[kIOPSCurrentCapacityKey] as? Int
    else { return nil }
    let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
    return BatteryInfo(percent: pct, isCharging: charging)
}

/// Returns the power currently entering the battery, in watts. The smart
/// battery reports pack current in milliamps and voltage in millivolts, so
/// multiplying them yields microwatts. Current is the source of truth here:
/// kIOPSIsChargingKey can lag behind the battery controller's live reading.
func readBatteryChargingWatts() -> Double? {
    let service = IOServiceGetMatchingService(
        kIOMainPortDefault,
        IOServiceMatching("AppleSmartBattery")
    )
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }

    func int64Property(_ key: String) -> Int64? {
        guard let value = IORegistryEntryCreateCFProperty(
            service,
            key as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? NSNumber else { return nil }
        return value.int64Value
    }

    guard let current = int64Property("InstantAmperage") ?? int64Property("Amperage"),
    let voltage = int64Property("Voltage") ?? int64Property("AppleRawBatteryVoltage"),
    voltage > 0 else { return nil }

    return max(0, Double(current) * Double(voltage) / 1_000_000)
}

// MARK: Disk

func readDiskUsage() -> DiskUsage? {
    // Report filesystem free space without asking CacheDelete to estimate
    // reclaimable space across other apps and cloud file providers.
    var filesystem = statfs()
    guard statfs("/", &filesystem) == 0 else { return nil }
    let blockSize = Double(filesystem.f_bsize)
    let total = Double(filesystem.f_blocks) * blockSize
    let free = Double(filesystem.f_bavail) * blockSize
    let used = total - free
    let pct  = total > 0 ? Int(used / total * 100) : 0
    return DiskUsage(
        totalGB: total / 1_000_000_000,
        usedGB:  used  / 1_000_000_000,
        freeGB:  free  / 1_000_000_000,
        usedPercent: pct
    )
}

// MARK: Helpers

func formatBytes(_ bytes: Int64) -> String {
    switch bytes {
    case ..<1024:               return "\(bytes) B/s"
    case ..<(1024*1024):        return String(format: "%.0f KB/s", Double(bytes)/1024)
    case ..<(1024*1024*1024):   return String(format: "%.1f MB/s", Double(bytes)/1_048_576)
    default:                    return String(format: "%.1f GB/s", Double(bytes)/1_073_741_824)
    }
}
