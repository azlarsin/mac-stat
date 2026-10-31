import SwiftUI
import AppKit
import Combine

extension Notification.Name {
    static let macStatResizePopover = Notification.Name("com.azlar.macstat.resizePopover")
    static let macStatClosePopover  = Notification.Name("com.azlar.macstat.closePopover")
    static let macStatOpenSettings  = Notification.Name("com.azlar.macstat.openSettings")
    static let macStatShowStats     = Notification.Name("com.azlar.macstat.showStats")
    static let macStatRequestSettings = Notification.Name("com.azlar.macstat.requestSettings")
    static let macStatOpenCleanup = Notification.Name("com.azlar.macstat.openCleanup")
}

@main
enum MacStatEntryPoint {
    static let controlServer = SettingsControlServer()

    static func main() {
        if CommandLine.arguments.dropFirst() == [LidSleepController.helperArgument] {
            exit(LidSleepController.runHelper())
        }
        if let arguments = MacStatCLI.arguments(Array(CommandLine.arguments.dropFirst())) {
            exit(MacStatCLI.run(arguments))
        }
        do {
            guard try controlServer.start(handler: {
                SettingsCommand.handle($0, settings: AppSettings.shared)
            }) else { return }
        } catch {
            // A CLI endpoint failure must not prevent normal menu bar use.
            NSLog("MacStat CLI unavailable: %@", error.localizedDescription)
        }
        MacStatApp.main()
    }
}

struct MacStatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings") {
                        NotificationCenter.default.post(name: .macStatRequestSettings, object: nil)
                    }
                    .keyboardShortcut(",", modifiers: .command)
                }
            }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    var statusItem: NSStatusItem?
    var popover: NSPopover?
    var model = StatsModel()
    private var cancellables = Set<AnyCancellable>()
    private var hostingController: NSHostingController<AnyView>?
    private var aboutWindow: NSWindow?
    private var cleanupWindow: NSWindow?
    private let cleaner = MoleCleaner()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.action = #selector(handleButtonClick)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.target = self
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let hc = NSHostingController(rootView: AnyView(ContentView().environmentObject(model)))
        popover.contentViewController = hc
        hostingController = hc
        self.popover = popover

        model.$menuBarParts
            .receive(on: RunLoop.main)
            .sink { [weak self] parts in
                self?.applyMenuBarParts(parts)
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updatePopoverSize),
            name: .macStatResizePopover,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(closePopoverFromSettings),
            name: .macStatClosePopover,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openSettings),
            name: .macStatRequestSettings,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(openCleanup), name: .macStatOpenCleanup, object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        MacStatEntryPoint.controlServer.stop()
        AppSettings.shared.stopKeepAwakeProcess()
        cleaner.cancel()
    }

    func popoverDidClose(_ notification: Notification) {
        model.suppressLabelUpdates = false
        model.menuBarParts = model.buildParts()
        NotificationCenter.default.post(name: .macStatShowStats, object: nil)
    }

    @objc func closePopoverFromSettings() {
        popover?.performClose(nil)
    }

    private func applyMenuBarParts(_ parts: [MenuBarPart]) {
        guard let button = statusItem?.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .baselineOffset: 0,
        ]

        let result = NSMutableAttributedString()

        // 固定前缀：芯片图标
        if let chipImg = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) {
            let att = NSTextAttachment()
            att.image = chipImg
            let s = NSMutableAttributedString(attachment: att)
            s.addAttributes(baseAttrs, range: NSRange(location: 0, length: s.length))
            result.append(s)
        }

        for (i, part) in parts.enumerated() {
            result.append(NSAttributedString(string: "  ", attributes: baseAttrs))
            _ = i  // suppress unused warning
            let img = part.image
                ?? NSImage(systemSymbolName: part.symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg)
            if let img {
                let attachment = NSTextAttachment()
                attachment.image = img
                let attachStr = NSMutableAttributedString(attachment: attachment)
                attachStr.addAttributes(baseAttrs, range: NSRange(location: 0, length: attachStr.length))
                result.append(attachStr)
                result.append(NSAttributedString(string: "\u{200A}", attributes: baseAttrs))
            }
            result.append(NSAttributedString(string: part.text, attributes: baseAttrs))
        }


        button.image = nil
        button.attributedTitle = result
    }

    @objc func updatePopoverSize() {
        guard let pop = popover, let hc = hostingController else { return }
        hc.view.needsLayout = true
        hc.view.layoutSubtreeIfNeeded()
        let h = hc.view.fittingSize.height
        guard h > 0 else { return }
        pop.contentSize = NSSize(width: 240, height: h)
    }

    @objc func handleButtonClick(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover(sender)
        }
    }

    @objc func togglePopover(_ sender: AnyObject?) {
        guard let pop = popover else { return }
        if pop.isShown {
            pop.performClose(sender)
        } else {
            showPopover()
        }
    }

    // Show the popover and make its window key, so the NSVisualEffectView
    // background renders in its active (vibrant) appearance instead of the
    // washed-out inactive state it shows when the app isn't frontmost.
    private func showPopover() {
        guard let button = statusItem?.button, let pop = popover else { return }
        model.suppressLabelUpdates = true
        updatePopoverSize()
        NSApp.activate(ignoringOtherApps: true)
        pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        pop.contentViewController?.view.window?.makeKey()
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "About MacStat"), action: #selector(showAbout), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Clean Files…"), action: #selector(openCleanup), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: String(localized: "Settings"), action: #selector(openSettings), keyEquivalent: ",")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Quit MacStat"), action: #selector(quitApp), keyEquivalent: "q")
            .target = self
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func showAbout() {
        if aboutWindow?.isVisible == true {
            aboutWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "1.0"
        let build = (info?["CFBundleVersion"] as? String) ?? "1"

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = String(localized: "About MacStat")
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.center()
        panel.hidesOnDeactivate = false

        let view = AboutView(version: version, build: build) { [weak self] in
            self?.aboutWindow?.close()
        }
        panel.contentView = NSHostingView(rootView: view)
        panel.makeKeyAndOrderFront(nil)
        aboutWindow = panel
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openSettings() {
        guard let pop = popover else { return }
        if !pop.isShown { showPopover() }
        NotificationCenter.default.post(name: .macStatOpenSettings, object: nil)
    }

    @objc private func openCleanup() {
        popover?.performClose(nil)
        if cleanupWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = String(localized: "Clean Files")
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: MoleCleanerView(cleaner: cleaner))
            window.center()
            cleanupWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        cleanupWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === cleanupWindow {
            cleaner.cancel()
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

private struct AboutView: View {
    let version: String
    let build: String
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)

            Text("MacStat")
                .font(.title2)
                .fontWeight(.semibold)

            Text("A minimal macOS menubar system monitor.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            VStack(spacing: 2) {
                Text("Version \(version) (\(build))")
                Text("Author: azlar")
                Link("https://github.com/azlarsin/mac-stat",
                     destination: URL(string: "https://github.com/azlarsin/mac-stat")!)
                    .foregroundStyle(.blue)
                    .underline()
                Text("© 2026")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)

            Button("OK", action: onClose)
                .keyboardShortcut(.defaultAction)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
