import Foundation
import Combine
import AppKit
import CoreGraphics

/// One rendered segment of the menu bar label.
struct MenuBarPart: Equatable {
    enum Icon: Equatable {
        case symbol(String)
        case batteryLevel(Int)
    }

    let icon: Icon
    let text: String

    init(symbol: String, text: String) {
        self.icon = .symbol(symbol)
        self.text = text
    }

    init(batteryPercent: Int, text: String) {
        self.icon = .batteryLevel(max(0, min(100, batteryPercent)))
        self.text = text
    }
}

private extension MenuBarItem {
    var metric: PopoverItem {
        switch self {
        case .cpuTemp: return .cpuTemp
        case .gpuTemp: return .gpuTemp
        case .batteryTemp: return .batteryTemp
        case .cpuUsage: return .cpuUsage
        case .cpuThrottle: return .cpuThrottle
        case .memUsed, .memPct: return .memory
        case .netDown, .netUp: return .network
        case .fanSpeed, .fanSpeedPct: return .fanSpeed
        case .diskFree: return .disk
        case .diskRead, .diskWrite: return .diskIO
        case .batteryPct: return .battery
        case .batteryChargeRate: return .batteryChargeRate
        }
    }
}

class StatsModel: ObservableObject {
    @Published var cpuTemp: Double? = nil
    @Published var gpuTemp: Double? = nil
    @Published var batteryTemp: Double? = nil
    @Published var cpuSpeedLimit: Int? = nil
    @Published var availableCPUs: Int? = nil
    @Published var thermalPressure: ThermalPressure = .nominal
    @Published var isLowPowerModeEnabled = false
    @Published var cpuUsage: CPUUsage? = nil
    @Published var memory: MemoryInfo? = nil
    @Published var network: NetworkThroughput? = nil
    @Published var disk: DiskUsage? = nil
    @Published var battery: BatteryInfo? = nil
    @Published var chargingWatts: Double? = nil
    @Published var diskIO: DiskIOStats? = nil
    @Published var fanSpeeds: [Double] = []
    @Published var fanPercents: [Double] = []
    @Published var menuBarParts: [MenuBarPart] = []

    enum Panel { case closed, stats, settings }
    var panel: Panel = .closed {
        didSet { if panel != oldValue { refresh() } }
    }
    var hasFan: Bool { smc.fanCount > 0 }

    private lazy var smc = SMCReader()
    private var rates = RateSamples()
    private var thermalObserver: ThermalObserver?
    private let readThermal: () -> ThermInfo
    private let settings: AppSettings
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let powerStateCenter: NotificationCenter
    private let screenIsAwake: () -> Bool
    private let isOnBattery: () -> Bool
    private let isLowPowerMode: () -> Bool
    private let readDisk: () -> DiskUsage?
    private let uptime: () -> TimeInterval
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var powerStateObservers: [NSObjectProtocol] = []
    private var displayIsAwake: Bool
    private var systemIsAwake = true
    private var screenIsLocked = false
    private var sessionIsActive = true
    private(set) var activeItems: Set<PopoverItem> = []
    private var nextRead: [PopoverItem: TimeInterval] = [:]
    var nextRefresh: TimeInterval? { activeItems.compactMap { nextRead[$0] }.min() }
    private var timer: Timer?
    private var settingsCancellable: AnyCancellable?

    init(settings: AppSettings = .shared,
         workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         screenIsAwake: @escaping () -> Bool = { CGDisplayIsAsleep(CGMainDisplayID()) == 0 },
         readDisk: @escaping () -> DiskUsage? = readDiskUsage,
         readThermal: @escaping () -> ThermInfo = readThermInfo,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
         powerStateCenter: NotificationCenter = NotificationCenter.default,
         isOnBattery: (() -> Bool)? = nil,
         isLowPowerMode: @escaping () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }) {
        self.settings = settings
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.powerStateCenter = powerStateCenter
        self.screenIsAwake = screenIsAwake
        self.isOnBattery = isOnBattery ?? { settings.powerSource == .battery }
        self.isLowPowerMode = isLowPowerMode
        self.readDisk = readDisk
        self.readThermal = readThermal
        self.uptime = uptime
        displayIsAwake = screenIsAwake()

        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceObservers.append(workspaceCenter.addObserver(forName: name, object: nil,
                                                                  queue: .main) { [weak self] _ in
                self?.workspaceStateChanged(name)
            })
        }
        for name in [Notification.Name("com.apple.screenIsLocked"),
                     Notification.Name("com.apple.screenIsUnlocked")] {
            distributedObservers.append(distributedCenter.addObserver(forName: name, object: nil,
                                                                      queue: .main) { [weak self] _ in
                self?.screenIsLocked = (name.rawValue == "com.apple.screenIsLocked")
                self?.refresh()
            })
        }
        powerStateObservers.append(powerStateCenter.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                                                object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        })
        powerStateObservers.append(powerStateCenter.addObserver(forName: .macStatPowerSourceChanged,
                                                                object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.nextRead[.battery] = nil
            self.nextRead[.batteryChargeRate] = nil
            self.refresh()
        })
        refresh()
        // A settings save may publish several changes in the same run loop turn.
        settingsCancellable = settings.objectWillChange
            .debounce(for: .milliseconds(30), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
    }

    deinit {
        timer?.invalidate()
        workspaceObservers.forEach { workspaceCenter.removeObserver($0) }
        distributedObservers.forEach { distributedCenter.removeObserver($0) }
        powerStateObservers.forEach { powerStateCenter.removeObserver($0) }
    }

    private func workspaceStateChanged(_ name: Notification.Name) {
        switch name {
        case NSWorkspace.screensDidSleepNotification:
            displayIsAwake = false
        case NSWorkspace.screensDidWakeNotification:
            displayIsAwake = true
        case NSWorkspace.willSleepNotification:
            systemIsAwake = false
        case NSWorkspace.didWakeNotification:
            systemIsAwake = true
            displayIsAwake = screenIsAwake()
        case NSWorkspace.sessionDidResignActiveNotification:
            sessionIsActive = false
        case NSWorkspace.sessionDidBecomeActiveNotification:
            sessionIsActive = true
        default:
            return
        }
        refresh()
    }

    private var isSlowdownMode: Bool { panel == .closed && (isOnBattery() || isLowPowerMode()) }
    private var gridStep: TimeInterval? { panel == .closed ? (isSlowdownMode ? 10 : 5) : nil }

    private func interval(for item: PopoverItem) -> TimeInterval? {
        if item == .cpuThrottle { return nil }
        if panel == .stats {
            switch item {
            case .cpuUsage, .memory, .network, .diskIO, .fanSpeed: return 2
            case .cpuTemp, .gpuTemp, .batteryTemp, .battery, .batteryChargeRate: return 5
            case .disk: return 60
            case .cpuThrottle: return nil
            }
        }
        let scale: TimeInterval = isSlowdownMode ? 2 : 1
        switch item {
        case .cpuTemp, .gpuTemp, .batteryTemp, .cpuUsage, .memory, .network, .diskIO, .fanSpeed:
            return 5 * scale
        case .battery:
            return 30 * scale
        case .batteryChargeRate:
            return isOnBattery() ? nil : 5 * scale
        case .disk:
            return 60 * scale
        case .cpuThrottle:
            return nil
        }
    }

    private func nextScheduledTime(after now: TimeInterval, interval: TimeInterval) -> TimeInterval {
        guard let step = gridStep else { return now + interval }
        let aligned = floor(now / step) * step + interval
        return (aligned - now) < step * 0.5 ? aligned + step : aligned
    }

    private func updateMenuBarPartsIfNeeded() {
        guard panel == .closed else { return }
        let parts = buildParts()
        if parts != menuBarParts { menuBarParts = parts }
    }

    func refresh() {
        timer?.invalidate()
        timer = nil
        guard displayIsAwake, systemIsAwake, !screenIsLocked, sessionIsActive else {
            activeItems.removeAll()
            nextRead.removeAll()
            thermalObserver = nil
            rates = RateSamples()
            return
        }

        var needed = Set(settings.menuBarEnabled.map(\.metric))
        if panel == .stats { needed.formUnion(settings.visiblePopoverItems) }
        if needed.contains(.fanSpeed), !hasFan { needed.remove(.fanSpeed) }
        for item in activeItems.subtracting(needed) {
            // Keep cached capacity across rapid popover toggles.
            if item != .disk { nextRead[item] = nil }
            switch item {
            case .cpuUsage: rates.cpu = nil
            case .network: rates.network = nil
            case .diskIO: rates.disk = nil
            case .cpuThrottle: thermalObserver = nil
            default: break
            }
        }
        activeItems = needed
        if needed.contains(.cpuThrottle), thermalObserver == nil {
            thermalObserver = ThermalObserver { [weak self] in
                guard let self, self.activeItems.contains(.cpuThrottle) else { return }
                self.updateThermal()
                self.updateMenuBarPartsIfNeeded()
            }
            updateThermal()
        }

        if needed.contains(.batteryChargeRate), panel != .stats, isOnBattery() {
            nextRead[.batteryChargeRate] = nil
            if chargingWatts != 0 { chargingWatts = 0 }
        }

        let now = uptime()
        for item in needed {
            guard let itemInterval = interval(for: item) else { continue }
            if let scheduled = nextRead[item], scheduled > now {
                if scheduled > now + itemInterval {
                    nextRead[item] = nextScheduledTime(after: now, interval: itemInterval)
                } else if let step = gridStep {
                    nextRead[item] = ceil(scheduled / step) * step
                }
            }
            guard now >= (nextRead[item] ?? 0) else { continue }
            nextRead[item] = nextScheduledTime(after: now, interval: itemInterval)
            switch item {
            case .cpuTemp: cpuTemp = smc.cpuTemperature()
            case .gpuTemp: gpuTemp = smc.gpuTemperature()
            case .batteryTemp: batteryTemp = smc.batteryTemperature()
            case .cpuUsage: cpuUsage = rates.readCPUUsage()
            case .memory: memory = readMemoryInfo()
            case .network: network = rates.readNetworkThroughput()
            case .disk: disk = readDisk()
            case .diskIO: diskIO = rates.readDiskIO()
            case .battery: battery = readBatteryInfo()
            case .batteryChargeRate: chargingWatts = readBatteryChargingWatts()
            case .fanSpeed: updateFans()
            case .cpuThrottle: break
            }
        }
        updateMenuBarPartsIfNeeded()

        // No periodic wakeup at all when only event-driven items are visible.
        guard let nextRefresh else { return }
        let delay = max(0.01, nextRefresh - uptime())
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.refresh()
        }
        timer?.tolerance = panel == .closed ? min(2.0, delay * 0.2) : min(0.4, delay * 0.15)
    }

    private func updateThermal() {
        let therm = readThermal()
        cpuSpeedLimit = therm.cpuSpeedLimit
        availableCPUs = therm.availableCPUs
        thermalPressure = therm.thermalPressure
        isLowPowerModeEnabled = therm.isLowPowerModeEnabled
    }

    private func updateFans() {
        var speeds: [Double] = [], percents: [Double] = []
        for i in 0..<smc.fanCount {
            guard let speed = smc.fanSpeed(index: i) else { continue }
            speeds.append(speed)
            let maximum = smc.fanMaxSpeed(index: i) ?? 0
            percents.append(maximum > 0 ? min(speed / maximum * 100, 100) : 0)
        }
        fanSpeeds = speeds
        fanPercents = percents
    }

    func buildParts() -> [MenuBarPart] {
        settings.visibleMenuBarItems.flatMap { item -> [MenuBarPart] in
            switch item {
            case .cpuTemp:
                guard let v = cpuTemp else { return [] }
                return [MenuBarPart(symbol: "thermometer.medium", text: String(format: "%.0f°", v))]
            case .gpuTemp:
                guard let v = gpuTemp else { return [] }
                return [MenuBarPart(symbol: "thermometer.high", text: String(format: "G%.0f°", v))]
            case .batteryTemp:
                guard let v = batteryTemp else { return [] }
                return [MenuBarPart(symbol: "battery.100", text: String(format: "%.0f°", v))]
            case .cpuUsage:
                guard let v = cpuUsage else { return [] }
                return [MenuBarPart(symbol: "gauge.medium", text: String(format: "%.0f%%", v.totalPercent))]
            case .cpuThrottle:
                if let lim = cpuSpeedLimit {
                    return [MenuBarPart(symbol: "speedometer", text: lim < 100 ? "\(lim)%▼" : "\(lim)%")]
                }
                if isAppleSilicon {
                    return [MenuBarPart(symbol: "speedometer", text: thermalPressure.popoverText)]
                }
                return [MenuBarPart(symbol: "speedometer", text: "--")]
            case .memUsed:
                guard let v = memory else { return [] }
                return [MenuBarPart(symbol: "memorychip", text: String(format: "%.0fG", v.usedGB))]
            case .memPct:
                guard let v = memory else { return [] }
                return [MenuBarPart(symbol: "memorychip.fill", text: String(format: "%d%%", v.usedPercent))]
            case .netDown:
                guard let v = network else { return [] }
                return [MenuBarPart(symbol: "arrow.down", text: formatBytes(v.rxBytesPerSec))]
            case .netUp:
                guard let v = network else { return [] }
                return [MenuBarPart(symbol: "arrow.up", text: formatBytes(v.txBytesPerSec))]
            case .fanSpeed:
                guard let v = fanSpeeds.first else { return [] }
                return [MenuBarPart(symbol: "fan", text: String(format: "%.0f", v))]
            case .fanSpeedPct:
                guard let v = fanPercents.first else { return [] }
                return [MenuBarPart(symbol: "fan.fill", text: String(format: "%.0f%%", v))]
            case .diskFree:
                guard let v = disk else { return [] }
                return [MenuBarPart(symbol: "internaldrive", text: String(format: "%.0fG", v.freeGB))]
            case .diskWrite:
                guard let v = diskIO else { return [] }
                return [MenuBarPart(symbol: "arrow.up.doc", text: formatBytes(v.writeBytesPerSec))]
            case .diskRead:
                guard let v = diskIO else { return [] }
                return [MenuBarPart(symbol: "arrow.down.doc", text: formatBytes(v.readBytesPerSec))]
            case .batteryPct:
                guard let b = battery else { return [] }
                // Charging keeps the native bolt glyph (conventional charging
                // indicator); otherwise draw a battery whose fill tracks the
                // real 0-100% level instead of a fixed ~75% symbol.
                if b.isCharging {
                    return [MenuBarPart(symbol: "battery.100.bolt", text: String(format: "%d%%", b.percent))]
                }
                return [MenuBarPart(batteryPercent: b.percent, text: String(format: "%d%%", b.percent))]
            case .batteryChargeRate:
                guard let watts = chargingWatts else { return [] }
                return [MenuBarPart(symbol: "bolt.fill", text: String(format: "%.1fW", watts))]
            }
        }
    }
}
