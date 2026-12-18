import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// Owns the menu bar item and the panel that drops down from it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store = StatsStore()
    private(set) var panel: NSPanel?
    private var statusItem: NSStatusItem?
    private var imageUpdates: AnyCancellable?
    private var outsideClicks: Any?
    private var closedAt = Date.distantPast

    var isPanelShown: Bool { panel?.isVisible ?? false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = store.menuBarImage
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.setAccessibilityLabel("System stats")
        statusItem = item
        imageUpdates = store.$menuBarImage.sink { [weak item] in item?.button?.image = $0 }
    }

    @objc func togglePanel() {
        if isPanelShown {
            closePanel()
        } else if Date().timeIntervalSince(closedAt) > 0.25 {
            // A click on the menu bar item first takes focus from the open panel, which
            // closes it; without the pause that same click would open it again.
            openPanel()
        }
    }

    private func openPanel() {
        guard let button = statusItem?.button, let anchor = button.window?.frame else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel

        let size = panel.contentView?.fittingSize ?? NSSize(width: 372, height: 480)
        let screen = button.window?.screen?.visibleFrame ?? .zero
        var x = anchor.midX - size.width / 2
        x = min(max(x, screen.minX + 8), max(screen.minX + 8, screen.maxX - size.width - 8))
        panel.setFrame(NSRect(x: x, y: anchor.minY - size.height - 6, width: size.width, height: size.height), display: true)

        store.setPanelOpen(true)
        button.highlight(true)
        panel.makeKeyAndOrderFront(nil)
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.closePanel() }
        }
    }

    func closePanel() {
        guard isPanelShown else { return }
        panel?.orderOut(nil)
        closedAt = Date()
        statusItem?.button?.highlight(false)
        store.setPanelOpen(false)
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
    }

    func windowDidResignKey(_ notification: Notification) { closePanel() }

    private func makePanel() -> NSPanel {
        let panel = KeyPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self

        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true

        let content = NSHostingView(rootView: PanelContent().environmentObject(store))
        content.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            content.topAnchor.constraint(equalTo: background.topAnchor),
            content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        panel.contentView = background
        return panel
    }
}

/// A borderless panel refuses keyboard focus unless told otherwise; the panel
/// needs it for Escape, the Quit shortcut and to notice when focus leaves.
private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { (delegate as? AppDelegate)?.closePanel() }
}

@main
enum Main {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.count > index + 1 else { return nil }
            return arguments[index + 1]
        }

        if let choice = value(after: "--login-item") {
            Diagnostics.loginItem(choice)
        } else if arguments.contains("--dump") {
            runThenExit { await Diagnostics.dump() }
        } else if let executable = value(after: "--selftest-kill") {
            runThenExit { await Diagnostics.killTest(executable: executable) }
        } else if let count = value(after: "--soak").flatMap(Int.init) {
            runThenExit { await Diagnostics.soak(sweeps: count) }
        } else if let directory = value(after: "--snapshot") {
            runThenExit { await Diagnostics.snapshot(to: directory) }
        } else {
            let delegate = AppDelegate()
            if let picture = value(after: "--selftest-panel") {
                Diagnostics.openPanelThenCapture(delegate, to: picture)
            } else if let directory = value(after: "--demo-shots") {
                Diagnostics.captureDemo(delegate, to: directory)
            } else if let executable = value(after: "--selftest-ui"), let picture = arguments.last {
                Diagnostics.forceQuitThroughPanel(delegate, executable: executable, picture: picture)
            }
            let app = NSApplication.shared
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.run()
        }
    }

    @MainActor
    private static func runThenExit(_ work: @escaping @MainActor () async -> Void) {
        _ = NSApplication.shared
        Task { @MainActor in
            await work()
            exit(0)
        }
        RunLoop.main.run()
    }
}

/// Command-line modes for checking the numbers and the layout without the menu bar:
/// `SadeMonitor --login-item on|off|status` controls whether macOS starts the app at login.
/// `SadeMonitor --dump` prints one reading as JSON, `SadeMonitor --snapshot DIR` renders the UI to PNGs,
/// `SadeMonitor --selftest-kill FILE` runs FILE twice and force quits those two processes,
/// `SadeMonitor --selftest-panel PNG` starts normally, clicks its own menu bar item and saves a picture of the panel,
/// `SadeMonitor --selftest-ui FILE PNG` runs FILE twice, shows their "Force quit?" row in the panel, then kills them,
/// `SadeMonitor --demo-shots DIR` fills the panel with sample data and saves screenshots that show no real apps.
@MainActor
enum Diagnostics {
    /// Registers this copy of the app with macOS as a login item, or removes it.
    /// It then shows under System Settings > General > Login Items.
    static func loginItem(_ choice: String) {
        let service = SMAppService.mainApp
        do {
            switch choice {
            case "on": try service.register()
            case "off": try service.unregister()
            default: break
            }
        } catch {
            print("FAIL: \(error.localizedDescription)")
            exit(1)
        }
        let status: String
        switch service.status {
        case .enabled: status = "enabled"
        case .notRegistered: status = "not registered"
        case .requiresApproval: status = "needs approval in System Settings > General > Login Items"
        case .notFound: status = "not found"
        @unknown default: status = "unknown"
        }
        print("start at login: \(status) (\(Bundle.main.bundlePath))")
        exit(0)
    }

    static func dump() async {
        let store = StatsStore(autostart: false)
        await store.sampleOnce(includeProcesses: true)
        try? await Task.sleep(for: .seconds(2))
        let start = uptimeNanoseconds()
        await store.sampleOnce(includeProcesses: true)
        let sweepMilliseconds = Double(uptimeNanoseconds() - start) / 1_000_000

        let state = store.state
        func rows(_ metric: Metric) -> [[String: Any]] {
            store.topApps(by: metric, limit: 8).map {
                [
                    "name": $0.name,
                    "cpu": ($0.cpu * 10).rounded() / 10,
                    "memoryMB": Int($0.memory / 1_048_576),
                    "gpu": ($0.gpu * 10).rounded() / 10,
                    "processes": $0.processCount,
                    "canForceQuit": $0.canForceQuit,
                ]
            }
        }
        let report: [String: Any] = [
            "cpu": [
                "totalPercent": (state.cpu.total * 1000).rounded() / 10,
                "userPercent": (state.cpu.user * 1000).rounded() / 10,
                "systemPercent": (state.cpu.system * 1000).rounded() / 10,
                "cores": state.cpu.perCore.count,
                "sumOfAppsPercentOfOneCore": state.apps.reduce(0) { $0 + $1.cpu }.rounded(),
            ],
            "memory": [
                "totalMB": Int(state.memory.total / 1_048_576),
                "usedMB": Int(state.memory.used / 1_048_576),
                "appMB": Int(state.memory.app / 1_048_576),
                "wiredMB": Int(state.memory.wired / 1_048_576),
                "compressedMB": Int(state.memory.compressed / 1_048_576),
                "cachedMB": Int(state.memory.cached / 1_048_576),
                "swapUsedMB": Int(state.memory.swapUsed / 1_048_576),
                "pressure": "\(state.memory.pressure)",
            ],
            "gpu": [
                "name": state.gpu?.name ?? "none",
                "utilizationPercent": ((state.gpu?.utilization ?? 0) * 100).rounded(),
                "memoryInUseMB": Int((state.gpu?.memoryInUse ?? 0) / 1_048_576),
                "sumOfAppsPercent": (state.apps.reduce(0) { $0 + $1.gpu } * 10).rounded() / 10,
            ],
            "processCount": state.processCount,
            "groupCount": state.apps.count,
            "sweepMilliseconds": (sweepMilliseconds * 10).rounded() / 10,
            "topByCPU": rows(.cpu),
            "topByMemory": rows(.memory),
            "topByGPU": rows(.gpu),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            print(String(decoding: data, as: UTF8.self))
        }
    }

    /// Starts two copies of a busy-looping executable, checks that they show up as one
    /// group using about two cores, then force quits the group and checks they are gone.
    /// Only ever kills a group made of exactly the processes it started.
    static func killTest(executable: String) async {
        let children = (0..<2).compactMap { _ -> Process? in
            let child = Process()
            child.executableURL = URL(fileURLWithPath: executable)
            child.standardOutput = FileHandle.nullDevice
            return (try? child.run()) == nil ? nil : child
        }
        let started = Set(children.map(\.processIdentifier))
        defer { children.forEach { $0.terminate() } }

        let store = StatsStore(autostart: false)
        await store.sampleOnce(includeProcesses: true)
        try? await Task.sleep(for: .seconds(2))
        await store.sampleOnce(includeProcesses: true)

        let name = (executable as NSString).lastPathComponent
        guard let group = store.state.apps.first(where: { $0.name == name }) else {
            print("FAIL: no group named \(name)")
            return
        }
        print("group \(group.name): processes=\(group.processCount) cpu=\(Format.load(group.cpu)) canForceQuit=\(group.canForceQuit)")
        guard Set(group.targets.map(\.pid)) == started, started.count == 2 else {
            print("FAIL: group does not match the two started processes")
            return
        }
        store.forceQuit(group)
        try? await Task.sleep(for: .milliseconds(500))
        let alive = started.filter { kill($0, 0) == 0 && !executablePath(of: $0).isEmpty }
        await store.sampleOnce(includeProcesses: true)
        let stillListed = store.state.apps.contains { $0.name == name }
        print(alive.isEmpty && !stillListed ? "PASS: both processes killed and gone from the list" : "FAIL: alive=\(alive) listed=\(stillListed)")
    }

    /// Runs alongside the real app: clicks the menu bar item through its own action,
    /// waits for the list to fill, captures the panel's window, then closes it again
    /// and checks that the per-app sweep stops.
    static func openPanelThenCapture(_ delegate: AppDelegate, to path: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard let button = NSApp.windows.lazy.compactMap({ statusButton(in: $0.contentView) }).first else {
                print("FAIL: no menu bar item found")
                exit(1)
            }
            // The panel closes on any click elsewhere, so on a Mac in use it may not
            // stay up for long: capture early, and try again if it was dismissed.
            var window: NSWindow?
            for _ in 0..<4 where window == nil {
                if !delegate.isPanelShown { button.performClick(nil) }
                try? await Task.sleep(for: .milliseconds(1700))
                if delegate.isPanelShown { window = delegate.panel }
            }
            guard let window else {
                print("FAIL: the panel did not stay open")
                exit(1)
            }
            let state = delegate.store.state
            print("panel open \(Int(window.frame.width))x\(Int(window.frame.height)), sweeping=\(delegate.store.isPanelOpen), apps=\(state.apps.count), processes=\(state.processCount), own memory=\(Format.bytes(footprint())), peak \(Format.bytes(footprint(peak: true)))")

            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", path]
            try? capture.run()
            capture.waitUntilExit()

            if delegate.isPanelShown { button.performClick(nil) }
            try? await Task.sleep(for: .seconds(1))
            let closed = !delegate.isPanelShown && !delegate.store.isPanelOpen
            print(closed && !state.apps.isEmpty ? "PASS: opens, lists apps, closes and stops sweeping" : "FAIL: closed=\(closed)")
            exit(closed ? 0 : 1)
        }
    }

    /// Force quit as the panel does it, on two throwaway processes: open the panel, put
    /// their row into its "Force quit?" state, capture that, then run the Force Quit
    /// button's action and check they died. The buttons themselves are not pressed.
    static func forceQuitThroughPanel(_ delegate: AppDelegate, executable: String, picture: String) {
        let name = (executable as NSString).lastPathComponent
        let children = (0..<2).compactMap { _ -> Process? in
            let child = Process()
            child.executableURL = URL(fileURLWithPath: executable)
            return (try? child.run()) == nil ? nil : child
        }
        let started = Set(children.map(\.processIdentifier))
        func finish(_ message: String, ok: Bool) -> Never {
            children.forEach { $0.terminate() }
            print(message)
            exit(ok ? 0 : 1)
        }
        Task { @MainActor in
            let store = delegate.store
            try? await Task.sleep(for: .seconds(2))
            // The panel closes on any click elsewhere, so try a few times on a Mac in use.
            var captured = false
            for _ in 0..<5 where !captured {
                if !delegate.isPanelShown { delegate.togglePanel() }
                try? await Task.sleep(for: .milliseconds(1500))
                guard delegate.isPanelShown, let window = delegate.panel,
                      let group = store.topApps(by: .cpu, limit: 8).first(where: { $0.name == name }) else {
                    let top = store.topApps(by: .cpu, limit: 8).map { "\($0.name) \(Format.load($0.cpu))" }
                    print("retry: shown=\(delegate.isPanelShown) sweeping=\(store.isPanelOpen) top=\(top)")
                    continue
                }
                store.confirmingAppID = group.id
                try? await Task.sleep(for: .milliseconds(400))
                guard delegate.isPanelShown else { continue }
                let capture = Process()
                capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", picture]
                try? capture.run()
                capture.waitUntilExit()
                captured = true
            }
            guard captured, let group = store.state.apps.first(where: { $0.name == name }) else {
                finish("FAIL: \(name) never showed in the open panel's top rows", ok: false)
            }
            guard Set(group.targets.map(\.pid)) == started else { finish("FAIL: row does not match the started processes", ok: false) }
            store.confirmingAppID = nil
            store.forceQuit(group)
            try? await Task.sleep(for: .milliseconds(600))
            let alive = started.filter { !executablePath(of: $0).isEmpty }
            finish(alive.isEmpty ? "PASS: confirmation shown, both processes killed" : "FAIL: still alive \(alive)", ok: alive.isEmpty)
        }
    }

    /// Screenshots for the README: the real panel, drawn from sample data instead of this Mac's apps.
    static func captureDemo(_ delegate: AppDelegate, to directory: String) {
        Task { @MainActor in
            let store = delegate.store
            try? await Task.sleep(for: .seconds(1))
            store.showDemoData()

            @MainActor func capture(_ name: String, prepare: () -> Void) async -> Bool {
                // The panel closes on any click elsewhere, so try a few times on a Mac in use.
                for _ in 0..<6 {
                    if !delegate.isPanelShown { delegate.togglePanel() }
                    prepare()
                    try? await Task.sleep(for: .milliseconds(600))
                    guard delegate.isPanelShown, let window = delegate.panel else { continue }
                    let shot = Process()
                    shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    shot.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", "\(directory)/\(name).png"]
                    try? shot.run()
                    shot.waitUntilExit()
                    if delegate.isPanelShown { return true }
                }
                return false
            }
            var ok = await capture("panel-cpu") { store.metric = .cpu }
            ok = await capture("panel-memory") { store.metric = .memory } && ok
            ok = await capture("panel-gpu") { store.metric = .gpu } && ok
            // Changing the sort clears any open confirmation, so switch back first and let that settle.
            store.metric = .cpu
            try? await Task.sleep(for: .milliseconds(300))
            ok = await capture("panel-force-quit") { store.confirmingAppID = "/Applications/Safari.app" } && ok

            let label = store.menuBarImage
            let bar = NSImage(size: NSSize(width: label.size.width + 24, height: 24), flipped: false) { rect in
                NSColor(white: 0.93, alpha: 1).setFill()
                rect.fill()
                label.draw(in: NSRect(x: 12, y: 1, width: label.size.width, height: label.size.height))
                return true
            }
            write(bar, to: "\(directory)/menubar.png")
            print(ok ? "PASS: demo screenshots saved" : "FAIL: the panel did not stay open for every shot")
            exit(ok ? 0 : 1)
        }
    }

    private static func statusButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        return view.subviews.lazy.compactMap { statusButton(in: $0) }.first
    }

    /// This process's own memory footprint, in bytes.
    private static func footprint(peak: Bool = false) -> UInt64 {
        var usage = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return peak ? usage.ri_lifetime_max_phys_footprint : usage.ri_phys_footprint
    }

    /// Runs many full sweeps back to back and reports this process's own memory, to catch leaks.
    static func soak(sweeps: Int) async {
        let store = StatsStore(autostart: false)
        await store.sampleOnce(includeProcesses: true)
        let before = footprint()
        let start = uptimeNanoseconds()
        for _ in 0..<sweeps { await store.sampleOnce(includeProcesses: true) }
        let perSweep = Double(uptimeNanoseconds() - start) / 1_000_000 / Double(sweeps)
        print("after 1 sweep: \(Format.bytes(before)), after \(sweeps + 1): \(Format.bytes(footprint())), \(String(format: "%.1f", perSweep)) ms per sweep")
    }

    static func snapshot(to directory: String) async {
        let store = StatsStore(autostart: false)
        for _ in 0..<4 {
            await store.sampleOnce(includeProcesses: true)
            try? await Task.sleep(for: .milliseconds(1600))
        }
        await store.sampleOnce(includeProcesses: true)

        for metric in Metric.allCases {
            for scheme in [ColorScheme.light, .dark] {
                store.metric = metric
                let view = PanelContent()
                    .environmentObject(store)
                    .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.96))
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                write(renderer.nsImage, to: "\(directory)/panel-\(metric.rawValue)-\(scheme == .dark ? "dark" : "light").png")
            }
        }

        // The menu bar label is a template image, black on clear: show it on a light bar.
        let label = store.menuBarImage
        let bar = NSImage(size: NSSize(width: label.size.width + 24, height: 24), flipped: false) { rect in
            NSColor(white: 0.92, alpha: 1).setFill()
            rect.fill()
            label.draw(in: NSRect(x: 12, y: 1, width: label.size.width, height: label.size.height))
            return true
        }
        write(bar, to: "\(directory)/menubar.png")
    }

    private static func write(_ image: NSImage?, to path: String) {
        guard let image,
              let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * 2), pixelsHigh: Int(image.size.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
