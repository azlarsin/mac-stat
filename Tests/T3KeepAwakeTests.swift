import Foundation
@testable import MacStat

@main
enum T3KeepAwakeTests {
    static func main() throws {
        var state: T3KeepAwake.ProbeResult = .appNotRunning
        var acquisitions = 0, releases = 0, changes = 0
        var allow = true
        let center = NotificationCenter()
        var monitor: T3KeepAwake? = T3KeepAwake(probe: { state }, acquire: {
            acquisitions += 1
            return allow ? 123 : 0
        }, release: { id in
            precondition(id == 123)
            releases += 1
        }, pollInterval: 0.2, workspaceCenter: center, onChange: { changes += 1 })
        weak let weakMonitor = monitor
        precondition(!monitor!.active && !monitor!.isPolling && acquisitions == 0,
                     "Must not poll when T3 Code is not running")

        state = .idle
        monitor!.refresh()
        precondition(!monitor!.active && monitor!.isPolling,
                     "Must poll when T3 Code is running idle")

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["15"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }

        // Use a real child exit as the signal, with no changes to power policy.
        state = .active(child.processIdentifier)
        let deadline = Date().addingTimeInterval(5)
        while !monitor!.active && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        precondition(monitor!.active && !monitor!.isPolling && acquisitions == 1 && changes == 1)
        monitor!.refresh()
        precondition(acquisitions == 1 && releases == 0)
        state = .idle
        child.terminate()
        child.waitUntilExit()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        precondition(!monitor!.active && monitor!.isPolling && changes == 2 && releases == 1, "Must release on process exit")

        state = .active(getpid())
        allow = false
        monitor!.refresh()
        precondition(!monitor!.active && monitor!.failed)
        allow = true
        monitor!.refresh()
        precondition(monitor!.active && !monitor!.failed)
        state = .appNotRunning
        monitor!.refresh()
        precondition(!monitor!.active && !monitor!.isPolling && releases == 2,
                     "Closing T3 must release assertion and stop polling")
        state = .active(getpid())
        monitor!.refresh()
        precondition(monitor!.active)
        monitor = nil
        precondition(weakMonitor == nil && releases == 3, "Power loss or disabling must release the assertion")
        print("Passed: T3 closed zero-polling, idle discovery, acquisition, deduplication, exit, failure, retry, cleanup")
    }
}
