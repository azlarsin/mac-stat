import Foundation
import IOKit

// Matches Apple's SMCParamStruct exactly (80 bytes).
// C layout has: 3 bytes trailing padding inside keyInfo sub-struct,
// and 1 byte padding before data32 — Swift omits these without explicit pads.
private struct SMCKeyData {
    var key: UInt32 = 0
    // vers (6 bytes as UInt8 × 6 + UInt16) — Swift pads the tuple to 8 bytes,
    // which happens to coincide with the C layout (6 bytes + 2 bytes alignment padding).
    var vers: (UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt16) = (0,0,0,0,0,0,0)
    // pLimitData — starts at offset 12 in both C and Swift
    var pLimitVersion: UInt16 = 0
    var pLimitLength: UInt16 = 0
    var pLimitCPU: UInt32 = 0
    var pLimitGPU: UInt32 = 0
    var pLimitMem: UInt32 = 0
    // keyInfo — offset 28
    var keyInfoDataSize: UInt32 = 0
    var keyInfoDataType: UInt32 = 0
    var keyInfoDataAttributes: UInt8 = 0
    // 3 bytes explicit padding (C's keyInfo sub-struct trailing padding)
    var _pad1: UInt8 = 0
    var _pad2: UInt8 = 0
    var _pad3: UInt8 = 0
    // result/status/data8 at offsets 40/41/42
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    // 1 byte explicit padding before data32 (UInt32 alignment, offset 44)
    var _pad4: UInt8 = 0
    var data32: UInt32 = 0
    // bytes[32] at offset 48
    var bytes: (UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,
                UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8,UInt8) =
        (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}

private let kSMCHandleYPCEvent: UInt32 = 2
private let kSMCReadKey: UInt8 = 5
private let kSMCGetKeyInfo: UInt8 = 9

func fourCC(_ s: String) -> UInt32 {
    s.unicodeScalars.prefix(4).reduce(0) { ($0 << 8) | $1.value }
}

struct SMCValue {
    let type: UInt32
    let bytes: [UInt8]

    // Apple Silicon temperature sensors commonly return little-endian Float32.
    // Fixed-point SMC values use big-endian byte order.
    private func number(fixedPoint: UInt32) -> Double? {
        if type == fourCC("flt "), bytes.count == 4 {
            let bits = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            return Double(Float(bitPattern: UInt32(littleEndian: bits)))
        }
        guard type == fixedPoint, bytes.count == 2 else { return nil }
        let bits = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        return type == fourCC("sp78") ? Double(Int16(bitPattern: bits)) / 256 : Double(bits) / 4
    }

    var temperature: Double? {
        guard let t = number(fixedPoint: fourCC("sp78")), t > 0, t < 150 else { return nil }
        return t
    }

    var rpm: Double? {
        guard let speed = number(fixedPoint: fourCC("fpe2")), speed >= 0, speed < 20_000 else { return nil }
        return speed
    }
}

final class SMCReader {
    private var conn: io_connect_t = 0
    private var isOpen = false
    private var metadata: [UInt32: (size: UInt32, type: UInt32)] = [:]
    private var missingKeys: Set<UInt32> = []
    private var retryAfter: [UInt32: TimeInterval] = [:]
    private var fanMaxSpeedCache: [Int: Double] = [:]
    private(set) lazy var fanCount = Int(readKey("FNum")?.bytes.first ?? 0)

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        IOObjectRelease(service)
        guard kr == kIOReturnSuccess else { return }
        isOpen = true
    }

    deinit {
        if isOpen { IOServiceClose(conn) }
    }

    private func call(_ input: inout SMCKeyData) -> SMCKeyData? {
        var output = SMCKeyData()
        let inSize = MemoryLayout<SMCKeyData>.size
        var outSize = MemoryLayout<SMCKeyData>.size
        let kr = IOConnectCallStructMethod(conn, kSMCHandleYPCEvent, &input, inSize, &output, &outSize)
        return kr == kIOReturnSuccess ? output : nil
    }

    private func readKey(_ key: String) -> SMCValue? {
        let code = fourCC(key)
        guard isOpen, !missingKeys.contains(code) else { return nil }
        if let retry = retryAfter[code], ProcessInfo.processInfo.systemUptime < retry { return nil }

        var input = SMCKeyData()
        input.key = code
        if metadata[code] == nil {
            input.data8 = kSMCGetKeyInfo
            let response = call(&input)
            guard let info = response, info.result == 0, (1...32).contains(info.keyInfoDataSize) else {
                // Missing hardware keys stay absent. Back off on transient failures.
                if response?.result == 0x84 {
                    missingKeys.insert(code)
                } else {
                    retryAfter[code] = ProcessInfo.processInfo.systemUptime + 60
                }
                return nil
            }
            metadata[code] = (info.keyInfoDataSize, info.keyInfoDataType)
        }
        guard let info = metadata[code] else { return nil }
        input.keyInfoDataSize = info.size
        input.data8 = kSMCReadKey
        guard let result = call(&input), result.result == 0 else {
            retryAfter[code] = ProcessInfo.processInfo.systemUptime + 60
            return nil
        }
        retryAfter[code] = nil
        let bytes = withUnsafeBytes(of: result.bytes) { Array($0.prefix(Int(info.size))) }
        return SMCValue(type: info.type, bytes: bytes)
    }

    private func temperature(_ keys: [String]) -> Double? {
        for key in keys {
            if let reading = readKey(key) {
                if let t = reading.temperature { return t }
                retryAfter[fourCC(key)] = ProcessInfo.processInfo.systemUptime + 60
            }
        }
        return nil
    }

    func cpuTemperature() -> Double? {
        temperature(["Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0b", "Tp0A", "Tp0B", "Tp0C",
                     "TC0D", "TC0E", "TC0F", "TC0P", "TC0H"])
    }

    func gpuTemperature() -> Double? {
        temperature(["Tg05", "Tg0D", "Tg0L", "Tg0T", "Tg0b", "TG0D", "TG0P", "TG0H"])
    }

    func batteryTemperature() -> Double? {
        temperature(["TB0T", "TB1T", "TB2T", "TB3T"])
    }

    func fanSpeed(index: Int) -> Double? {
        readKey(String(format: "F%dAc", index))?.rpm
    }

    func fanMaxSpeed(index: Int) -> Double? {
        if let cached = fanMaxSpeedCache[index] { return cached }
        guard let value = readKey(String(format: "F%dMx", index))?.rpm else { return nil }
        if value > 0 { fanMaxSpeedCache[index] = value }
        return value
    }
}
