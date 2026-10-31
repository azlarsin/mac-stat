import SwiftUI
import AppKit

/// Runs the bundled, unmodified Mole cleanup engine as a separate program.
/// Only previews run inside MacStat; actual cleanup requires an explicit action
/// and uses a terminal so Mole's interactive prompts and sudo continue to work.
final class MoleCleaner: ObservableObject {
    @Published private(set) var output = ""
    @Published private(set) var isScanning = false
    @Published private(set) var previewReady = false
    @Published private(set) var error: String?
    private var process: Process?

    static var scriptURL: URL? {
        Bundle.main.url(forResource: "Mole", withExtension: nil)?
            .appendingPathComponent("bin/clean.sh")
    }

    func scan() {
        guard !isScanning else { return }
        guard let script = Self.scriptURL,
              FileManager.default.fileExists(atPath: script.path) else {
            error = String(localized: "The bundled Mole cleanup tool is missing. Reinstall MacStat.")
            return
        }
        output = ""
        error = nil
        previewReady = false
        let child = Process()
        let pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/bash")
        child.arguments = [script.path, "--dry-run"]
        child.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        environment["MOLE_DRY_RUN"] = "1"
        environment["TERM"] = "dumb"
        environment["NO_COLOR"] = "1"
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak child] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, self.process === child else { return }
                self.appendOutput(data)
            }
        }
        child.terminationHandler = { [weak self] child in
            pipe.fileHandleForReading.readabilityHandler = nil
            let remaining = pipe.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async {
                guard let self, self.process === child else { return }
                self.appendOutput(remaining)
                self.process = nil
                self.isScanning = false
                self.previewReady = child.terminationStatus == 0
                if child.terminationStatus != 0 {
                    self.error = String(localized: "The scan did not finish. Review the output and try again.")
                }
            }
        }
        do {
            process = child
            isScanning = true
            try child.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            process = nil
            isScanning = false
            self.error = error.localizedDescription
        }
    }

    func cancel() {
        let child = process
        process = nil
        child?.terminate()
        isScanning = false
        previewReady = false
    }

    func cleanInTerminal() {
        guard previewReady, let script = Self.scriptURL else { return }
        do {
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("MacStat", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let command = directory.appendingPathComponent("Mole Cleanup.command")
            let content = """
            #!/bin/bash
            /bin/bash \(Self.shellQuote(script.path))
            result=$?
            printf '\\n'
            read -r -p 'Press Return to close this window. ' _
            exit "$result"

            """
            try content.write(to: command, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
            guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                throw CocoaError(.fileNoSuchFile)
            }
            NSWorkspace.shared.open([command], withApplicationAt: terminal, configuration: .init()) { _, failure in
                if let failure {
                    DispatchQueue.main.async { self.error = failure.localizedDescription }
                }
            }
            previewReady = false
        } catch { self.error = error.localizedDescription }
    }

    func showReport() {
        let report = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mole/clean-list.txt")
        NSWorkspace.shared.open(report)
    }

    private func appendOutput(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{001B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "")
        output = String((output + text).suffix(300_000))
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct MoleCleanerView: View {
    @ObservedObject var cleaner: MoleCleaner
    @State private var confirmCleanup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Clean Files").font(.title2.bold())
            Text("Preview caches, logs, and leftovers with Mole. Cleanup opens in Terminal so you can follow its prompts.")
                .foregroundStyle(.secondary)
            ScrollView {
                Text(cleaner.output.isEmpty ? String(localized: "Scan to see what Mole can clean. Nothing is deleted during a scan.") : cleaner.output)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            if let error = cleaner.error {
                Text(error).foregroundStyle(.red).font(.callout)
            }
            HStack {
                if cleaner.isScanning {
                    ProgressView().controlSize(.small)
                    Button("Stop Scan") { cleaner.cancel() }
                } else {
                    Button("Scan Files") { cleaner.scan() }
                }
                Button("Show Detailed Report") { cleaner.showReport() }
                    .disabled(!cleaner.previewReady)
                Spacer()
                Button("Clean Files…") { confirmCleanup = true }
                    .disabled(!cleaner.previewReady || cleaner.isScanning)
            }
            HStack {
                Link("Powered by Mole", destination: URL(string: "https://github.com/tw93/Mole")!)
                Spacer()
                Button("Mole License") {
                    if let url = Bundle.main.url(forResource: "Mole", withExtension: nil)?.appendingPathComponent("LICENSE") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.link)
            }
            .font(.caption)
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 440)
        .alert("Run Mole cleanup?", isPresented: $confirmCleanup) {
            Button("Cancel", role: .cancel) {}
            Button("Continue in Terminal", role: .destructive) { cleaner.cleanInTerminal() }
        } message: {
            Text("Mole will remove cleanup candidates. Review the scan report first, then follow Mole's prompts in Terminal. System cleanup may require your administrator password.")
        }
    }
}
