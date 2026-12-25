// Run Tests/run-cli-tests.sh. Preferences and sockets are isolated; system services are disabled.
import Foundation
import Combine
@testable import MacStat

private final class Completion {
    private let lock = NSLock()
    private var finished = false
    private var failure: Error?

    func finish(_ error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        failure = error
        finished = true
    }

    func result() -> (Bool, Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (finished, failure)
    }
}

@main
enum SettingsCLITests {
    static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--client" {
            exit(MacStatCLI.run(Array(arguments.dropFirst(2)), send: {
                try SettingsControlClient.send($0, directory: arguments[1])
            }))
        }
        let suite = "com.azlar.macstat.cli-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, managesSystemServices: false)
        let beforeEditing = SettingsCommand.snapshot(settings)
        let beforeDefaults = defaults.persistentDomain(forName: suite) ?? [:]
        let edit = SettingsEditSession(settings: settings)
        precondition(!settings.keepAwakeForT3OnAC && !settings.t3KeepAwakeActive)
        edit.draft.keepAwakeForT3OnAC = true
        edit.draft.keepAwakeOnACPower = true
        edit.draft.keepAwakeWhenIdle = false
        edit.draft.launchAtLogin = true
        edit.draft.showMemory = false
        edit.draft.setAllMenuBar(MenuBarItem.allCases, enabled: true)
        edit.draft.popoverOrder.reverse()
        precondition(SettingsCommand.snapshot(settings) == beforeEditing,
                     "Editing settings must not change live behavior before Save & Close")
        precondition(NSDictionary(dictionary: defaults.persistentDomain(forName: suite) ?? [:])
                     .isEqual(to: beforeDefaults), "Editing must not persist draft preferences")
        let discarded = SettingsEditSession(settings: settings)
        precondition(SettingsCommand.snapshot(discarded.draft) == beforeEditing,
                     "Reopening without saving must discard edits")
        settings.showNetwork = false // A concurrent CLI change to an untouched field.
        edit.save(to: settings)
        precondition(settings.keepAwakeForT3OnAC && !settings.t3KeepAwakeActive)
        precondition(settings.keepAwakeOnACPower && !settings.keepAwakeWhenIdle && settings.launchAtLogin)
        precondition(!settings.showMemory && !settings.showNetwork,
                     "Saving must preserve unrelated CLI changes")
        precondition(settings.menuBarEnabled == Set(MenuBarItem.allCases))
        precondition(settings.popoverOrder == edit.draft.popoverOrder)
        // Login-item registration is external system state, disabled in this test.
        settings.launchAtLogin = false
        let afterSave = AppSettings(defaults: defaults, managesSystemServices: false)
        precondition(SettingsCommand.snapshot(afterSave) == SettingsCommand.snapshot(settings),
                     "Confirmed settings must survive restart")
        precondition(AppSettings.caffeinateArguments(onBattery: false, preventIdleSleep: true, pid: 42)
                     == ["-is", "-w", "42"], "Idle mode on AC must prevent idle sleep as well as full sleep")
        precondition(AppSettings.caffeinateArguments(onBattery: false, preventIdleSleep: false, pid: 42)
                     == ["-s", "-w", "42"])
        precondition(AppSettings.caffeinateArguments(onBattery: true, preventIdleSleep: true, pid: 42)
                     == ["-i", "-w", "42"])
        precondition(AppSettings.caffeinateArguments(onBattery: true, preventIdleSleep: false, pid: 42) == nil)
        var notifications = 0
        let observation = settings.objectWillChange.sink { notifications += 1 }
        defer { observation.cancel() }

        func set(_ key: String, _ value: String) -> SettingsResponse {
            SettingsCommand.handle(SettingsRequest(action: "set", key: key, value: value), settings: settings)
        }

        precondition(set("keepAwakeForT3OnAC", "off").settings["keepAwakeForT3OnAC"] == .bool(false))
        precondition(set("keepAwakeOnACPower", "on").settings["keepAwakeOnACPower"] == .bool(true))
        precondition(set("keepAwakeOnBattery", "1").settings["keepAwakeOnBattery"] == .bool(true))
        precondition(set("keepAwakeWhenIdle", "on").settings["keepAwakeWhenIdle"] == .bool(true))
        precondition(set("keepAwakeWithLidClosed", "true").settings["keepAwakeWithLidClosed"] == .bool(true))
        precondition(defaults.bool(forKey: "keepAwakeWhenLidClosed"), "Must use the current lid-mode persistence key")
        precondition(set("showMemory", "off").settings["showMemory"] == .bool(false))
        precondition(set("menuBarEnabled", "cpuTemp,batteryPct").error == nil)
        precondition(set("menuBarOrder", "batteryPct,cpuTemp").error == nil)
        precondition(settings.visibleMenuBarItems == [.batteryPct, .cpuTemp])
        precondition(set("popoverOrder", "battery,memory").error == nil)
        precondition(settings.popoverOrder.prefix(2) == [.battery, .memory])
        precondition(Set(settings.popoverOrder) == Set(PopoverItem.allCases))
        precondition(notifications >= 7, "CLI changes must publish to the same observers as UI changes")

        let saved = SettingsCommand.snapshot(settings)
        for (key, value) in [("showMemory", "maybe"), ("menuBarEnabled", "cpuTemp,typo"),
                             ("menuBarOrder", "cpuTemp,cpuTemp"), ("popoverOrder", "memory,"),
                             ("unknown", "true"), ("t3KeepAwakeActive", "on"), ("keepAwakeError", "anything")] {
            precondition(set(key, value).error != nil)
            precondition(SettingsCommand.snapshot(settings) == saved, "Invalid requests must not partially change settings")
        }
        let reloaded = AppSettings(defaults: defaults, managesSystemServices: false)
        precondition(SettingsCommand.snapshot(reloaded) == saved, "CLI settings must survive an app restart")
        precondition(set("menuBarEnabled", "none").error == nil && settings.menuBarEnabled.isEmpty)
        precondition(set("menuBarEnabled", "all").error == nil && settings.menuBarEnabled.count == MenuBarItem.allCases.count)
        precondition(set("menuBarOrder", "").error == nil && settings.menuBarOrder == MenuBarItem.allCases)
        precondition(SettingsCommand.handle(SettingsRequest(action: "delete"), settings: settings).error != nil)

        precondition(MacStatCLI.arguments([]) == nil)
        precondition(MacStatCLI.arguments(["-AppleLanguages", "(en)"]) == nil)
        precondition(MacStatCLI.arguments(["--cli"]) == [])
        let parsedRequest = try MacStatCLI.parse(["settings", "get", "showMemory", "--json"])
        precondition(parsedRequest.1)
        let awakeStatus = try MacStatCLI.parse(["awake", "status", "--json"])
        precondition(awakeStatus.0.action == "awake-status" && awakeStatus.1)
        let awakeOn = try MacStatCLI.parse(["awake", "on", "--lid"])
        precondition(awakeOn.0.action == "awake-on" && awakeOn.0.value == "lid" && !awakeOn.1)
        let awakeOnMulti = try MacStatCLI.parse(["awake", "on", "--idle", "--battery", "--json"])
        precondition(awakeOnMulti.0.action == "awake-on" && awakeOnMulti.0.value == "battery,idle" && awakeOnMulti.1)
        let awakeOff = try MacStatCLI.parse(["awake", "off"])
        precondition(awakeOff.0.action == "awake-off" && !awakeOff.1)
        for bad in [["settings", "set", "showMemory"], ["awake", "on", "--bogus"], ["awake", "on", "--lid", "--lid"]] {
            do {
                _ = try MacStatCLI.parse(bad)
                preconditionFailure("Invalid CLI arguments must fail: \(bad)")
            } catch {}
        }

        settings.keepAwakeForT3OnAC = true
        settings.keepAwakeWhenIdle = false
        settings.keepAwakeWithLidClosed = false
        let offReply = SettingsCommand.handle(SettingsRequest(action: "awake-off"), settings: settings)
        precondition(offReply.error == nil && offReply.settings["active"] == .bool(false))
        precondition(!settings.keepAwakeOnACPower && !settings.keepAwakeOnBattery && settings.keepAwakeForT3OnAC)
        let statusReply = SettingsCommand.handle(SettingsRequest(action: "awake-status"), settings: settings)
        precondition(statusReply.error == nil && statusReply.settings["powerSource"] == .text("unknown"))
        let onPlain = SettingsCommand.handle(SettingsRequest(action: "awake-on"), settings: settings)
        precondition(onPlain.error == nil && settings.keepAwakeOnACPower && !settings.keepAwakeOnBattery)
        precondition(!settings.keepAwakeWhenIdle && !settings.keepAwakeWithLidClosed)
        let onFlags = SettingsCommand.handle(SettingsRequest(action: "awake-on", value: "lid,idle"), settings: settings)
        precondition(onFlags.error == nil && settings.keepAwakeOnACPower && settings.keepAwakeWhenIdle && settings.keepAwakeWithLidClosed)
        let badAwake = SettingsCommand.handle(SettingsRequest(action: "awake-on", value: "invalid"), settings: settings)
        precondition(badAwake.error != nil)
        let offAfterFlags = SettingsCommand.handle(SettingsRequest(action: "awake-off"), settings: settings)
        precondition(offAfterFlags.error == nil && !settings.keepAwakeOnACPower && !settings.keepAwakeOnBattery)
        precondition(settings.keepAwakeWhenIdle && settings.keepAwakeWithLidClosed && settings.keepAwakeForT3OnAC)

        let directory = "/tmp/macstat-cli-tests-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        // A stale socket file after a crash must be recoverable.
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        _ = FileManager.default.createFile(atPath: directory + "/control.sock", contents: Data())
        let server = SettingsControlServer(directory: directory)
        let started = try server.start {
            precondition(Thread.isMainThread, "Settings must only be accessed on the app's main thread")
            return SettingsCommand.handle($0, settings: settings)
        }
        precondition(started)
        defer { server.stop() }
        let duplicate = SettingsControlServer(directory: directory)
        let duplicateStarted = try duplicate.start { _ in SettingsResponse(error: "Wrong server") }
        precondition(!duplicateStarted,
                     "A second app must not steal the live socket")
        let completion = Completion()
        DispatchQueue.global().async {
            do {
                // Multiple CLI processes reuse one server and one settings instance.
                for index in 0..<6 {
                    let value = index % 2 == 0
                    let reply = try SettingsControlClient.send(
                        SettingsRequest(action: "set", key: "showMemory", value: value ? "on" : "off"), directory: directory)
                    precondition(reply.error == nil && reply.settings["showMemory"] == .bool(value))
                }
                let reply = try SettingsControlClient.send(SettingsRequest(action: "list"), directory: directory)
                precondition(reply.error == nil && reply.settings["showMemory"] == .bool(false))
                let unknown = try SettingsControlClient.send(SettingsRequest(action: "get", key: "typo"), directory: directory)
                precondition(unknown.error != nil)

                let json = try child(["settings", "get", "showMemory", "--json"], directory: directory)
                precondition(json.0 == 0)
                let parsed = try JSONSerialization.jsonObject(with: Data(json.1.utf8)) as! [String: Bool]
                precondition(parsed == ["showMemory": false])
                let changed = try child(["settings", "set", "showMemory", "on"], directory: directory)
                precondition(changed.0 == 0 && changed.1 == "showMemory=true\n")
                let plain = try child(["settings", "get", "showMemory"], directory: directory)
                precondition(plain.0 == 0 && plain.1 == "true\n")
                let failed = try child(["settings", "set", "showMemory", "invalid"], directory: directory)
                precondition(failed.0 != 0 && failed.1.isEmpty && failed.2.contains("expects true/false"))
                let absent = try child(["settings", "list"], directory: directory + "-absent")
                precondition(absent.0 != 0 && absent.2.contains("Cannot connect"))
                completion.finish(nil)
            } catch { completion.finish(error) }
        }
        let deadline = Date().addingTimeInterval(20)
        while !completion.result().0 && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(completion.result().0, "CLI socket integration timed out")
        if let error = completion.result().1 { throw error }
        precondition(settings.showMemory)
        print("Passed: deferred settings, save/discard, concurrent CLI edits, idle sleep flags, CLI persistence, validation and socket integration")
    }

    private static func child(_ arguments: [String], directory: String) throws -> (Int32, String, String) {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--client", directory] + arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}
