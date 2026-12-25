<p align="center">
  <img src="docs/icon.png" width="96" alt="MacStat">
</p>

<h1 align="center">MacStat</h1>

<p align="center">
  A no-frills macOS menubar monitor. Live stats, zero clutter.
</p>

<p align="center">
  <img src="docs/screenshots/menubar.png" alt="Menubar">
</p>

---

## What it shows

Pick exactly what appears in your menubar and popover — everything is toggleable and reorderable.

| | |
|---|---|
| **Temperature** | CPU · GPU · Battery |
| **CPU** | Usage % · Thermal state / speed limit · Low Power Mode |
| **Memory** | Used GB or % |
| **Fan** | RPM or % |
| **Network** | Download · Upload |
| **Disk** | Free space · Read / write speed |
| **Battery** | Charge % · Charging speed (W) |

MacStat samples the enabled menu bar items and adds the selected popover items
while the stats panel is open. Opening Settings stops the extra sampling.

| Metric | Menu bar (closed) | Stats popover (open) |
|---|---|---|
| CPU usage, memory, network, disk throughput, fan speed | Every 5 seconds (aligned) | Every 2 seconds |
| Temperatures and charging power | Every 5 seconds (charging power skipped on battery) | Every 5 seconds |
| Battery level | Every 30 seconds | Every 5 seconds |
| Thermal state, CPU limits and Low Power Mode | On system notifications | On system notifications |
| Free disk space | Every 60 seconds | Every 60 seconds |

On battery or in Low Power Mode, closed-panel sampling doubles to a 10-second
aligned grid. Menu bar items are only redrawn when their content or appearance
changes.

Disk space shows free filesystem blocks and excludes reclaimable caches.
Throughput comes from system counters. A dash appears while MacStat gathers the
first two samples. Sampling pauses during display sleep, screen lock, inactive
user sessions, and system sleep, including background wakes with the display
off. Keep Awake works independently.

Settings include five persistent Keep Awake checkboxes.

- **T3 Tasks on AC Power** — follow the T3 Code desktop app’s built-in Keep awake while agents work option. On external power, MacStat requests network activity during T3 jobs, including background wakes. Lid-closed mode applies when selected.
- **Keep Awake on AC Power** — prevent system sleep while plugged in.
- **Keep Awake on Battery** — prevent idle system sleep on battery (off by default).
- **Keep Awake While Idle** — prevent idle sleep on the selected power sources (on by default). On AC power this adds `caffeinate -i` alongside `-s`, keeping apps such as Qsync running after the display turns off.
- **Keep Awake with Lid Closed** — also prevent lid-close sleep on the selected power sources (off by default). For example, select AC Power and Lid Closed to keep running with the lid closed only while plugged in; also select Battery to allow it when unplugged.

The display can still turn off. Lid-closed mode uses IOKit's undocumented `kPMSetClamshellSleepState` interface ([Apple's implementation](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/Kernel/RootDomainUserClient.cpp)), without administrator privileges or changing `pmset` preferences. A helper restores lid-close sleep when the option is disabled or MacStat exits, including an unexpected exit of the main app. If macOS rejects the interface, MacStat unchecks the lid option and shows an error. Physical lid behavior may vary with hardware and macOS versions.

To let an unattended Mac sleep between T3 jobs, enable **T3 Tasks on AC Power** and
**Keep Awake with Lid Closed**, leave the two continuous power options off, and
enable **Launch at Login**. Leave T3’s own task keep-awake option on. MacStat
recognizes the desktop server’s active idle assertion and watches its helper
exit, including T3’s grace period. Idle discovery checks the macOS assertion
list every three seconds. It does not read the T3 database or keep the screen on.
Other apps such as Screen Sharing can hold independent assertions. macOS retains
control over low battery, thermal emergencies and forced sleep.

Settings changes are staged until **Save & Close**, including visibility, ordering,
Keep Awake, and Launch at Login. Closing the panel or returning to stats discards
unsaved edits. Press **⌘,** while MacStat is active to open this same settings panel.

## File cleanup with Mole

Click the cleanup button in the popover or **Clean Files…** in the menu bar context
menu. **Scan Files** runs a read-only preview using the bundled open-source
[Mole](https://github.com/tw93/Mole) cleanup engine. Review the output and detailed
report, then choose **Clean Files…** and confirm to continue with Mole's interactive
cleanup in Terminal. System-level cleanup may request an administrator password.
Opening the cleanup window or scanning does not delete files.

Mole's shell source is bundled unchanged under GPL-3.0 with its license, upstream
revision, and attribution in `MacStat/MacStat/Mole/`. No separate Mole installation
is required. The Go disk analyzer and status tool are not included.

The interface follows your macOS language preference and supports English, Simplified Chinese, and Traditional Chinese.

## Screenshots

<p align="center">
  <img src="docs/screenshots/popover.png" width="260" alt="Popover">
  &nbsp;&nbsp;
  <img src="docs/screenshots/settings.png" width="260" alt="Settings">
</p>

## Install

1. Download `MacStat.dmg` from [Releases](https://github.com/azlarsin/mac-stat/releases)
2. Open the DMG and drag **MacStat** to `/Applications`
3. Launch — it lives quietly in your menubar

> Installing to `/Applications` is required for **Launch at Login**.

**Requirements:** macOS 13 Ventura or later · Intel & Apple Silicon

## Command line / SSH

1. Open MacStat's **Settings** from the menu bar.
2. Click **Install Command Line Tool** at the bottom of the panel
   (**安装命令行工具** / **安裝命令列工具** in Chinese).
3. The panel shows whether installation succeeded. The command is installed at
   `~/.local/bin/mac-stat` without administrator privileges.

You can also install from Terminal:

```bash
/Applications/MacStat.app/Contents/MacOS/MacStat install-cli
```

This installs `mac-stat` into `~/.local/bin`. Add that directory to your shell's `PATH`
if needed (`export PATH="$HOME/.local/bin:$PATH"` in `~/.zshrc`). You can also pass a
different directory to `install-cli`, or call the app executable directly with the
same commands. Re-run the installer or click the button again if you move the app.
Reinstalling updates MacStat's own launcher; an unrelated existing `mac-stat`
command is left untouched and an error is shown.

```bash
mac-stat awake status [--json]
mac-stat awake on [--lid] [--idle] [--battery] [--json]
mac-stat awake off [--json]

mac-stat settings list
mac-stat settings get keepAwakeOnACPower
mac-stat settings set keepAwakeOnACPower on
mac-stat settings set keepAwakeOnBattery off
mac-stat settings set keepAwakeWhenIdle on
mac-stat settings set keepAwakeWithLidClosed on
mac-stat settings list --json

# From another machine; use the same account that runs MacStat.
ssh your-mac '~/.local/bin/mac-stat awake on'
ssh your-mac '~/.local/bin/mac-stat awake off'
ssh your-mac '~/.local/bin/mac-stat awake status --json'
```

`mac-stat awake on` enables AC Keep Awake (plus optional `--lid`, `--idle`, and
`--battery` flags) and launches MacStat in the background if it is not running.
`mac-stat awake off` disables AC and battery Keep Awake while preserving your
other Keep Awake preferences (`keepAwakeWhenIdle`, `keepAwakeWithLidClosed`, and
`keepAwakeForT3OnAC`). `mac-stat awake status` reports the current power source,
active assertions, saved settings, and `keepAwakeError`.

MacStat must be running in that user's logged-in desktop session (or launched
automatically by `awake on`). If necessary, start it with `open -g -a MacStat`. The desktop can stay locked while commands run.
Use `~/.local/bin/mac-stat` over SSH so the remote shell does not need a `PATH`
change. The CLI connects through a local socket; it works
over SSH without opening a network port or requiring `sudo`. Changes take effect
through the same settings logic as confirmed UI changes and are saved for future
launches. An explicit CLI `settings set` applies immediately; pending panel edits
remain separate and saving them preserves CLI changes to untouched fields.
The CLI exits with `0` on success and `1` on failure, with errors on stderr.
`--json` returns an object mapping setting names to boolean, array, or string values.

Boolean values accept `true`/`false`, `on`/`off`, or `1`/`0`. Available settings:

| Keys | Values |
|---|---|
| `keepAwakeForT3OnAC` | Boolean. Additional network and optional lid protection while T3 works on external power. |
| `t3KeepAwakeActive` | Read-only. True while MacStat holds the T3 network assertion. |
| `keepAwakeOnACPower`, `keepAwakeOnBattery`, `keepAwakeWhenIdle`, `keepAwakeWithLidClosed` | Boolean; power source choices still govern whether Keep Awake is active |
| `launchAtLogin` | Boolean; macOS may require approval in System Settings → General → Login Items |
| `showCPUTemp`, `showGPUTemp`, `showBatteryTemp`, `showCPUUsage`, `showThrottle`, `showMemory`, `showFan`, `showNetwork`, `showDisk`, `showDiskIO`, `showBattery`, `showBatteryChargeRate` | Boolean; controls popover visibility |
| `menuBarEnabled` | Comma-separated item IDs, `all`, or `none` |
| `menuBarOrder`, `popoverOrder` | Comma-separated item IDs; omitted items follow in their default order; `''` restores the default order |
| `keepAwakeError` | Read-only string containing the latest reported Keep Awake error, or an empty string |

Use `settings get menuBarOrder` or `settings get popoverOrder` to see the valid IDs.
For example:

```bash
mac-stat settings set menuBarEnabled cpuTemp,cpuThrottle,batteryPct
mac-stat settings set menuBarOrder batteryPct,cpuTemp
mac-stat settings set popoverOrder battery,memory,cpuTemp
```

`get` and `set` also accept a final `--json`. Keep Awake values describe the saved
choices; hardware-dependent lid-mode failures may be reported asynchronously in
`keepAwakeError`. Run `mac-stat --help` for usage.

## Build from source

```bash
xcodebuild \
  -project MacStat/MacStat.xcodeproj \
  -scheme MacStat \
  -configuration Debug \
  build \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO
```

Run the CLI, sampling and sensor tests with `bash Tests/run-cli-tests.sh`. They use
isolated preferences, sockets and workspace notifications. The hardware checks
read system counters without changing sleep policy or login items.

## Author

[azlar](https://github.com/azlarsin)
