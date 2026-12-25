import AppKit
import Darwin
import IOKit.pwr_mgt

/// T3 Code holds a single "caffeinate -i -w <server>" while agents work.
/// Mirror its lifetime, including T3's own grace period after the last run.
final class T3KeepAwake {
    enum ProbeResult: Equatable {
        case appNotRunning
        case idle
        case active(pid_t)
    }

    private var exitSource: DispatchSourceProcess?
    private var idleTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var assertion: IOPMAssertionID = 0
    private let probe: () -> ProbeResult
    private let acquire: () -> IOPMAssertionID
    private let release: (IOPMAssertionID) -> Void
    private let pollInterval: TimeInterval
    private let workspaceCenter: NotificationCenter
    private let onChange: () -> Void
    private(set) var failed = false
    var active: Bool { assertion != 0 }
    var isPolling: Bool { idleTimer != nil }

    init(probe: @escaping () -> ProbeResult = T3KeepAwake.probeInhibitor,
         acquire: @escaping () -> IOPMAssertionID = T3KeepAwake.acquireAssertion,
         release: @escaping (IOPMAssertionID) -> Void = { _ = IOPMAssertionRelease($0) },
         pollInterval: TimeInterval = 5,
         workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         onChange: @escaping () -> Void) {
        self.probe = probe
        self.acquire = acquire
        self.release = release
        self.pollInterval = pollInterval
        self.workspaceCenter = workspaceCenter
        self.onChange = onChange
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            observers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                if name != NSWorkspace.didWakeNotification {
                    let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    guard app?.bundleIdentifier == Self.bundleID else { return }
                }
                self?.refresh()
            })
        }
        refresh(notify: false)
    }

    deinit {
        exitSource?.cancel()
        idleTimer?.invalidate()
        observers.forEach { workspaceCenter.removeObserver($0) }
        if active { release(assertion) }
    }

    func refresh(notify: Bool = true) {
        let wasActive = active
        let wasFailed = failed
        let state = probe()
        failed = false
        let activePID: pid_t?
        switch state {
        case .active(let pid):
            activePID = pid
            if !active {
                assertion = acquire()
                failed = !active
            }
        case .appNotRunning, .idle:
            activePID = nil
            if active {
                release(assertion)
                assertion = 0
            }
        }

        // No polling for the duration of a task. A replacement process can
        // take over the same assertion without dropping the lid protection.
        if let pid = activePID, active {
            idleTimer?.invalidate()
            idleTimer = nil
            if exitSource?.handle != UInt(pid) {
                exitSource?.cancel()
                let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
                source.setEventHandler { [weak self] in self?.refresh() }
                source.resume()
                exitSource = source
            }
        } else {
            exitSource?.cancel()
            exitSource = nil
            if state == .appNotRunning {
                idleTimer?.invalidate()
                idleTimer = nil
            } else if idleTimer == nil {
                let timer = Timer(fire: Date().addingTimeInterval(pollInterval), interval: pollInterval, repeats: true) { [weak self] _ in
                    self?.refresh()
                }
                timer.tolerance = min(1.0, pollInterval * 0.25)
                RunLoop.main.add(timer, forMode: .common)
                idleTimer = timer
            }
        }
        if notify, wasActive != active || wasFailed != failed { onChange() }
    }

    static let bundleID = "com.t3tools.t3code"

    static func probeInhibitor() -> ProbeResult {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !apps.isEmpty else { return .appNotRunning }
        let paths = Set(apps.compactMap { $0.executableURL?.path })
        guard !paths.isEmpty else { return .idle }
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let processes = raw?.takeRetainedValue() as? [Int: [[String: Any]]] else { return .idle }
        for (id, assertions) in processes {
            guard let pid = pid_t(exactly: id), pid > 0 else { continue }
            for item in assertions {
                guard item[kIOPMAssertionTypeKey] as? String == kIOPMAssertPreventUserIdleSystemSleep,
                      item[kIOPMAssertionLevelKey] as? Int == kIOPMAssertionLevelOn,
                      let server = item["AssertionOnBehalfOfPID"] as? pid_t,
                      executable(pid) == "/usr/bin/caffeinate",
                      let path = executable(server), paths.contains(path) else { continue }
                // Ignore unrelated shells and other jobs using caffeinate.
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                      info.pbi_uid == getuid(), info.pbi_ppid == server else { continue }
                return .active(pid)
            }
        }
        return .idle
    }

    private static func executable(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    // The idle assertion alone is ineffective during a network DarkWake.
    // NetworkClientActive can keep CPU and networking available on AC with the display off.
    static func acquireAssertion() -> IOPMAssertionID {
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(kIOPMAssertNetworkClientActive as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "MacStat: T3 Code task on AC" as CFString, &id)
        return result == kIOReturnSuccess ? id : 0
    }
}
