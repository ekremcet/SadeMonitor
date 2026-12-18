# SadeMonitor

A small macOS menu bar app that shows CPU, memory and GPU load, lists the apps using the most of each, and lets you force quit one from the same panel.

*Sade* is Turkish for "plain".

In the menu bar it is three numbers:

<img src="docs/menubar.png" width="111" alt="The menu bar item: CPU 27%, MEM 52%, GPU 18%">

Clicking them opens the panel. Each tile sorts the app list by its metric, and the ✕ on a row asks before it force quits:

<p>
  <img src="docs/panel-cpu.png" width="200" alt="The panel sorted by CPU, with load per core and the top eight apps">
  <img src="docs/panel-memory.png" width="200" alt="The panel sorted by memory, with app, wired, compressed and cached memory">
  <img src="docs/panel-gpu.png" width="200" alt="The panel sorted by GPU, listing only the apps that use it">
  <img src="docs/panel-force-quit.png" width="200" alt="A row asking to confirm a force quit of Safari and its 14 processes">
</p>

The screenshots use built-in sample data (`--demo-shots`), not a real machine's app list. Click one to see it full size.

## What it does

- **Menu bar:** three live numbers (CPU, MEM, GPU), refreshed every 2 seconds.
- **Tiles:** click CPU, Memory or GPU to sort the app list by it. Each tile draws the last two minutes.
- **Detail strip:** load per core for CPU; app, wired, compressed and cached for memory; memory in use for the GPU.
- **Top apps:** the eight biggest consumers. Helper processes are folded into their app, so a browser's 30 processes are one row with a count.
- **Force quit:** the ✕ on a row asks for confirmation, then sends `SIGKILL` to every process in that row. Right-click a row for a normal Quit or Show in Finder.
- **Start at login:** `SadeMonitor.app/Contents/MacOS/SadeMonitor --login-item on` (or `off`, or `status`).

With the panel closed it uses about 15 MB and almost no CPU: the per-process sweep only runs while the panel is open.

## Install

Download `SadeMonitor-<version>-arm64.dmg` from the [latest release](https://github.com/ekremcet/SadeMonitor/releases/latest), open it and drag SadeMonitor to Applications. The same file is on [ekrcet.com/projects/sademonitor](https://ekrcet.com/projects/sademonitor).

The released app is built for Apple silicon and signed with a Developer ID certificate (WITE BILISIM TEKNOLOJILERI ANONIM SIRKETI, team 7SZG9WY248). It is notarized by Apple, so it opens like any other downloaded app.

## Build

There is no Xcode project. You need the Command Line Tools (`xcode-select --install`), then:

```bash
./build.sh
```

That compiles `Sources/*.swift` with `swiftc`, assembles `build/SadeMonitor.app` and signs it ad hoc. Copy the app to `/Applications` and open it.

`./package.sh` builds the release instead: it signs with the Developer ID certificate in your keychain (or `SIGN_IDENTITY`), packs `dist/SadeMonitor-<version>-<arch>.dmg`, and notarizes it when `NOTARY_PROFILE` names a `notarytool` keychain profile.

With the macOS 27 SDK and no Xcode, SwiftUI's `@State` fails to compile, because its macro plugin ships only with Xcode. `build.sh` notices and falls back to the newest macOS 26 SDK in the Command Line Tools.

## Read this before relying on it

- **Tested on one machine.** macOS 27.2 on an Apple M5 Max. It targets macOS 14 and later, but nothing else has been tried, Intel Macs included.
- **Force quit is by row, not by process.** Command-line tools are grouped by name, so a row like "node 38" ends all 38 `node` processes on the Mac. The confirmation states the count.
- **Some processes can't be quit.** macOS only lets an app signal processes of the same user. Those rows show a lock. `WindowServer`, `loginwindow`, `launchd` and `kernel_task` are blocked as well, since killing them ends the login session.
- **Not exercised by a real pointer.** The automated checks open the real panel, show the confirmation row and run the Force Quit action on throwaway processes. They do not click the buttons, so hover behaviour, the right-click menu and click-away dismissal are not covered by any automated check.

## How the numbers are read

| Number | Source |
|---|---|
| CPU total and per core | `host_processor_info` tick deltas |
| Memory | `host_statistics64`, split the way Activity Monitor splits it; swap and pressure from `sysctl` |
| GPU load and memory | the `PerformanceStatistics` dictionary of the `IOAccelerator` entry in the I/O Registry |
| Per-app CPU and memory | `proc_pid_rusage` (CPU time deltas, physical footprint) |
| Per-app GPU share | each GPU client's `accumulatedGPUTime` in the I/O Registry, as a delta |
| Processes of other users | `/bin/ps`, since `proc_pid_rusage` refuses them |

Two of these are not public API and could change in a macOS update:

- The I/O Registry keys for GPU load are undocumented driver counters. There is no public API for GPU utilisation.
- `responsibility_get_pid_responsible_for_pid`, a private libSystem function, is used to attach XPC services (such as WebKit content processes) to the app they work for.

## Checking it

The binary has a few command-line modes for testing without the menu bar:

| Flag | What it does |
|---|---|
| `--dump` | prints one reading as JSON |
| `--selftest-kill FILE` | runs `FILE` twice, checks the two show up as one group, force quits them |
| `--selftest-panel PNG` | opens the real panel from the menu bar item and saves a picture of it |
| `--selftest-ui FILE PNG` | shows the confirmation row for `FILE` in the real panel, then kills it |
| `--soak N` | runs `N` sweeps back to back and reports the app's own memory |
| `--demo-shots DIR` | fills the panel with sample data and saves the README screenshots |

`FILE` should be a throwaway busy loop, for example:

```bash
echo 'int main(void){volatile unsigned long i=0;for(;;){i++;}}' | cc -x c - -o /tmp/sademonitor-killtest
```

## License

MIT. See [LICENSE](LICENSE).
