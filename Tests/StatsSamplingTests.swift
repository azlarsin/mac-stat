// Run Tests/run-cli-tests.sh. Notifications and preferences are isolated.
import AppKit
import Foundation
@testable import MacStat

@main
enum StatsSamplingTests {
    static func main() {
        let suite = "com.azlar.macstat.sampling-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, managesSystemServices: false)
        checkVisibility(settings)
        settings.menuBarEnabled = [.diskFree, .cpuUsage, .netDown, .diskRead]
        let center = NotificationCenter()
        var screenAwake = false
        var now: TimeInterval = 100
        var diskReads = 0
        var model: StatsModel? = StatsModel(
            settings: settings, workspaceCenter: center,
            screenIsAwake: { screenAwake },
            readDisk: {
                diskReads += 1
                return DiskUsage(totalGB: 100, usedGB: 60, freeGB: 40, usedPercent: 60)
            },
            uptime: { now },
            distributedCenter: NotificationCenter(),
            powerStateCenter: NotificationCenter(),
            isOnBattery: { false },
            isLowPowerMode: { false }
        )
        weak let weakModel = model

        model!.refresh()
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        precondition(diskReads == 0 && model!.disk == nil,
                     "Starting asleep or a dark wake must not start sampling")

        screenAwake = true
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        precondition(diskReads == 1 && model!.disk?.freeGB == 40,
                     "Display wake must immediately refresh statistics")
        for _ in 0..<29 {
            now += 2
            model!.refresh()
        }
        precondition(diskReads == 1, "Live metric refreshes must reuse disk capacity for a minute")
        now += 2
        model!.refresh()
        precondition(diskReads == 2, "Disk capacity must refresh after a minute")

        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        now += 120
        model!.refresh()
        precondition(diskReads == 2, "Display sleep must suspend sampling")
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        model!.refresh()
        precondition(diskReads == 2, "A display event must not resume sampling during system sleep")
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        precondition(diskReads == 3, "System wake with an awake display must refresh immediately")
        precondition(model!.cpuUsage == nil && model!.network == nil && model!.diskIO == nil,
                     "Wake must reset delta measurements rather than average the sleeping interval")

        screenAwake = false
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        now += 120
        model!.refresh()
        precondition(diskReads == 3, "Maintenance wakes must keep statistics paused")

        screenAwake = true
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        precondition(diskReads == 4, "Duplicate wake notifications must not restart active sampling")
        model!.panel = .stats
        now += 60
        RunLoop.main.run(until: Date().addingTimeInterval(3))
        precondition(diskReads == 5, "The live timer must resume after display wake")
        model!.panel = .closed

        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        now += 60
        RunLoop.main.run(until: Date().addingTimeInterval(3))
        precondition(diskReads == 5, "No timer-driven reads may run while the screen is asleep")
        model = nil
        precondition(weakModel == nil, "Sampling observers and timers must not retain the model")
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        precondition(diskReads == 5)

        let disk = readDiskUsage()!
        precondition(disk.totalGB > 0 && disk.freeGB >= 0 && disk.freeGB <= disk.totalGB)
        precondition((0...100).contains(disk.usedPercent))
        print("Passed: asleep startup, disk query throttling, sleep/wake notifications, dark wakes, rate resets, timer resumption and cleanup")
    }

    private static func checkVisibility(_ settings: AppSettings) {
        settings.menuBarEnabled = [.cpuTemp, .cpuThrottle, .batteryChargeRate]
        let center = NotificationCenter()
        var now: TimeInterval = 100
        var diskReads = 0, thermalReads = 0
        let model = StatsModel(
            settings: settings, workspaceCenter: center, screenIsAwake: { true },
            readDisk: {
                diskReads += 1
                return DiskUsage(totalGB: 100, usedGB: 60, freeGB: 40, usedPercent: 60)
            },
            readThermal: {
                thermalReads += 1
                return ThermInfo(cpuSpeedLimit: 90)
            }, uptime: { now },
            distributedCenter: NotificationCenter(),
            powerStateCenter: NotificationCenter.default,
            isOnBattery: { false },
            isLowPowerMode: { false }
        )
        precondition(model.activeItems == [.cpuTemp, .cpuThrottle, .batteryChargeRate])
        precondition(model.nextRefresh == 105 && diskReads == 0 && thermalReads == 1)
        precondition(model.disk == nil && model.memory == nil && model.battery == nil)
        now += 5
        model.refresh()
        precondition(model.nextRefresh == 110 && thermalReads == 1)
        model.panel = .settings
        precondition(diskReads == 0 && model.nextRefresh == 110)
        model.panel = .stats
        precondition(diskReads == 1 && model.nextRefresh == 107)
        precondition(model.activeItems.contains(.diskIO) && model.activeItems.contains(.memory))
        precondition(model.activeItems.contains(.fanSpeed) == model.hasFan)
        precondition(model.network == nil && model.cpuUsage == nil && model.diskIO == nil)
        now += 2
        model.refresh()
        precondition(model.network != nil)
        model.panel = .closed
        precondition(model.nextRefresh == 110 && !model.activeItems.contains(.diskIO))
        now += 61
        model.refresh()
        precondition(diskReads == 1, "No capacity polling while hidden")
        model.panel = .stats
        precondition(diskReads == 2 && model.network == nil, "Reopen resets throughput")
        model.panel = .settings
        model.panel = .stats
        precondition(diskReads == 2, "Rapid toggles must reuse the cached value")
        model.panel = .closed

        settings.menuBarEnabled = [.cpuThrottle]
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(model.activeItems == [.cpuThrottle] && model.nextRefresh == nil)
        let before = thermalReads
        NotificationCenter.default.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        precondition(thermalReads == before + 1)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        precondition(thermalReads == before + 1 && model.activeItems.isEmpty)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        precondition(thermalReads == before + 2 && model.nextRefresh == nil)

        settings.menuBarEnabled = [.diskFree]
        model.refresh()
        precondition(model.nextRefresh == 225, "Closed disk refresh must align to the 5s grid")
        settings.menuBarEnabled = []
        model.refresh()
        precondition(model.activeItems.isEmpty && model.nextRefresh == nil)
        settings.showDisk = false
        settings.showDiskIO = false
        model.panel = .stats
        precondition(!model.activeItems.contains(.disk) && !model.activeItems.contains(.diskIO))

        // Closed-panel alignment, power slowdown, lock pause, and menu bar deduplication.
        let distCenter = NotificationCenter()
        let powerCenter = NotificationCenter()
        var onBattery = false
        var lowPower = false
        var clock: TimeInterval = 100
        var reads = 0
        settings.menuBarEnabled = [.cpuUsage, .memUsed, .cpuTemp, .batteryChargeRate, .diskFree]
        let balanced = StatsModel(
            settings: settings, workspaceCenter: NotificationCenter(), screenIsAwake: { true },
            readDisk: { reads += 1; return DiskUsage(totalGB: 100, usedGB: 60, freeGB: 40, usedPercent: 60) },
            uptime: { clock },
            distributedCenter: distCenter,
            powerStateCenter: powerCenter,
            isOnBattery: { onBattery },
            isLowPowerMode: { lowPower }
        )
        precondition(balanced.nextRefresh == 105 && reads == 1)
        clock = 105.4
        balanced.refresh()
        precondition(balanced.nextRefresh == 110, "Mixed closed-panel items must stay on the 5s grid")

        onBattery = true
        powerCenter.post(name: .macStatPowerSourceChanged, object: nil)
        precondition(balanced.nextRefresh == 110 && balanced.chargingWatts == 0,
                     "Unplugging must clear charging watts and switch to the 10s grid")
        clock = 110
        balanced.refresh()
        precondition(balanced.nextRefresh == 120)

        onBattery = false
        lowPower = true
        powerCenter.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        clock = 120
        balanced.refresh()
        precondition(balanced.nextRefresh == 130, "Low Power Mode must keep the 10s slowdown grid")

        var partEmissions = 0
        let cancellable = balanced.$menuBarParts.dropFirst().sink { _ in partEmissions += 1 }
        defer { cancellable.cancel() }
        balanced.refresh()
        precondition(partEmissions == 0, "Unchanged menu bar parts must not republish")
        precondition(MenuBarPart(batteryPercent: 50, text: "50%") == MenuBarPart(batteryPercent: 50, text: "50%"))
        precondition(MenuBarPart(batteryPercent: 50, text: "50%") != MenuBarPart(batteryPercent: 51, text: "51%"))

        distCenter.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        clock = 250
        balanced.refresh()
        precondition(balanced.activeItems.isEmpty && balanced.nextRefresh == nil && reads == 1,
                     "Locking the screen must pause sampling")
        distCenter.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        precondition(reads == 2 && balanced.nextRefresh == 260,
                     "Unlocking the screen must resume sampling")
        print("Passed: menu and panel demand, balanced grid, power slowdown, lock pause, deduplication and idle timers")
    }
}
