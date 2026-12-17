import AppKit
import SwiftUI

// MARK: - Colors

/// Chart colors. Marks only: text always stays in the system's text colors.
enum Palette {
    static let series = dynamic(light: 0x257DE0, dark: 0x338CED)      // blue
    static let wired = dynamic(light: 0xF47230, dark: 0xE76624)       // orange
    static let compressed = dynamic(light: 0x00B894, dark: 0x00A888)  // aqua
    static let cached = Color.primary.opacity(0.22)
    static let track = Color.primary.opacity(0.08)

    private static func dynamic(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1)
        })
    }
}

// MARK: - Panel

struct PanelContent: View {
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(Metric.allCases) { MetricTile(metric: $0) }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)

            DetailStrip()
                .padding(.horizontal, 14)
                .frame(height: 78)

            Divider()
            AppList()
            Divider()
            Footer()
        }
        .frame(width: 372)
    }
}

// MARK: - Metric tiles

private struct MetricTile: View {
    @EnvironmentObject private var store: StatsStore
    let metric: Metric

    private var isSelected: Bool { store.metric == metric }

    var body: some View {
        Button {
            store.metric = metric
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(metric.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Sparkline(values: history)
                    .frame(height: 22)
                    .padding(.vertical, 2)
                Text(caption)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? Palette.series.opacity(0.13) : Color.primary.opacity(0.05)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Palette.series.opacity(isSelected ? 0.55 : 0), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(metric.title), \(value), \(caption)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help("Sort apps by \(metric.title)")
    }

    private var value: String {
        switch metric {
        case .cpu: Format.percent(store.state.cpu.total)
        case .memory: Format.percent(store.state.memory.usedFraction)
        case .gpu: store.state.gpu.map { Format.percent($0.utilization) } ?? "–"
        }
    }

    private var caption: String {
        let state = store.state
        switch metric {
        case .cpu:
            return "\(state.cpu.perCore.count) cores"
        case .memory:
            return "\(Format.gigabytes(state.memory.used)) of \(Format.gigabytes(state.memory.total)) GB"
        case .gpu:
            return state.gpu.map { "\(Format.bytes($0.memoryInUse)) in use" } ?? "Not available"
        }
    }

    private var history: [Double] {
        switch metric {
        case .cpu: store.state.cpuHistory
        case .memory: store.state.memoryHistory
        case .gpu: store.state.gpuHistory
        }
    }
}

/// The last two minutes of one value, on a fixed 0...100% scale.
private struct Sparkline: View {
    let values: [Double]

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let line = path(in: size)
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: size.height - 0.5))
                    path.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
                }
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)

                if values.count > 1 {
                    area(under: line, in: size)
                        .fill(LinearGradient(
                            colors: [Palette.series.opacity(0.28), Palette.series.opacity(0.02)],
                            startPoint: .top, endPoint: .bottom))
                    line.stroke(Palette.series, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func path(in size: CGSize) -> Path {
        // Newest value sits at the right edge; the line grows in from there.
        let step = size.width / CGFloat(StatsStore.historyLength - 1)
        let offset = size.width - step * CGFloat(values.count - 1)
        var path = Path()
        for (index, value) in values.enumerated() {
            let point = CGPoint(
                x: offset + step * CGFloat(index),
                y: 1 + (size.height - 2) * (1 - min(max(value, 0), 1)))
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }

    private func area(under line: Path, in size: CGSize) -> Path {
        let step = size.width / CGFloat(StatsStore.historyLength - 1)
        let offset = size.width - step * CGFloat(values.count - 1)
        var path = line
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.addLine(to: CGPoint(x: offset, y: size.height))
        path.closeSubpath()
        return path
    }
}

// MARK: - Detail strip

private struct DetailStrip: View {
    @EnvironmentObject private var store: StatsStore

    var body: some View {
        switch store.metric {
        case .cpu: cpu
        case .memory: memory
        case .gpu: gpu
        }
    }

    private var cpu: some View {
        HStack(alignment: .center, spacing: 14) {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(store.state.cpu.perCore.enumerated()), id: \.offset) { index, load in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Palette.track)
                        .overlay(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Palette.series)
                                .frame(height: max(2, 44 * load))
                        }
                        .frame(height: 44)
                        .help("Core \(index + 1): \(Format.percent(load))")
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Load per core")

            VStack(alignment: .leading, spacing: 3) {
                LabeledValue(label: "User", value: Format.percent(store.state.cpu.user))
                LabeledValue(label: "System", value: Format.percent(store.state.cpu.system))
            }
            .frame(width: 84)
        }
    }

    private var memory: some View {
        let memory = store.state.memory
        let parts: [(String, UInt64, Color)] = [
            ("App", memory.app, Palette.series),
            ("Wired", memory.wired, Palette.wired),
            ("Compressed", memory.compressed, Palette.compressed),
            ("Cached", memory.cached, Palette.cached),
        ]
        return VStack(alignment: .leading, spacing: 7) {
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(parts, id: \.0) { name, bytes, color in
                        let share = memory.total == 0 ? 0 : CGFloat(bytes) / CGFloat(memory.total)
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(color)
                            .frame(width: max(2, (proxy.size.width - 8) * share))
                            .help("\(name): \(Format.bytes(bytes))")
                    }
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Palette.track)
                        .help("Free: \(Format.bytes(memory.free))")
                }
            }
            .frame(height: 8)

            HStack(alignment: .top, spacing: 0) {
                ForEach(parts, id: \.0) { name, bytes, color in
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 7, height: 7)
                            Text(name).foregroundStyle(.secondary)
                        }
                        Text(Format.bytes(bytes)).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(.caption2)
            .lineLimit(1)

            HStack(spacing: 4) {
                Image(systemName: pressureSymbol)
                Text("Pressure \(pressureLabel)  ·  Swap used \(Format.bytes(memory.swapUsed))")
            }
            .font(.caption2)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }

    private var gpu: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let gpu = store.state.gpu {
                Text(gpu.name).font(.callout.weight(.medium))
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Palette.track)
                    .overlay(alignment: .leading) {
                        GeometryReader { proxy in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Palette.series)
                                .frame(width: max(2, proxy.size.width * gpu.utilization))
                        }
                    }
                    .frame(height: 8)
                Text("\(Format.percent(gpu.utilization)) busy  ·  \(Format.bytes(gpu.memoryInUse)) of memory in use")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else {
                Text("This Mac doesn't report GPU load.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var pressureLabel: String {
        switch store.state.memory.pressure {
        case .normal: "normal"
        case .warning: "elevated"
        case .critical: "critical"
        }
    }

    private var pressureSymbol: String {
        switch store.state.memory.pressure {
        case .normal: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .critical: "exclamationmark.octagon.fill"
        }
    }
}

private struct LabeledValue: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value).monospacedDigit()
        }
        .font(.caption)
    }
}

// MARK: - App list

private enum Column {
    static let cpu: CGFloat = 52
    static let memory: CGFloat = 66
    static let gpu: CGFloat = 46
    static let action: CGFloat = 22
}

private struct AppList: View {
    @EnvironmentObject private var store: StatsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// While the pointer is over the list the row order is held still, so a
    /// row can't slide out from under a click.
    @State private var heldOrder: [String]?
    private static let rowCount = 8
    private static let listHeight = 22 + CGFloat(rowCount) * 35

    var body: some View {
        let apps = rows
        VStack(spacing: 0) {
            header
            if apps.isEmpty {
                Text(emptyMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 72)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 1) {
                    ForEach(apps) { app in
                        AppRow(app: app)
                    }
                }
                .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: apps.map(\.id))
                Spacer(minLength: 0)
            }
        }
        // Room for a full list, so the panel keeps its size when a list is short.
        .frame(height: Self.listHeight, alignment: .top)
        .padding(.horizontal, 6)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .onHover { inside in
            heldOrder = inside ? rows.map(\.id) : nil
            if !inside { store.confirmingAppID = nil }
        }
        .onChange(of: store.metric) {
            store.confirmingAppID = nil
            if heldOrder != nil { heldOrder = store.topApps(by: store.metric, limit: Self.rowCount).map(\.id) }
        }
    }

    private var rows: [AppUsage] {
        let top = store.topApps(by: store.metric, limit: Self.rowCount)
        guard let heldOrder else { return top }
        let current = Dictionary(uniqueKeysWithValues: store.state.apps.map { ($0.id, $0) })
        return heldOrder.compactMap { current[$0] }
    }

    private var emptyMessage: String {
        store.metric == .gpu && !store.state.apps.isEmpty ? "No app is using the GPU right now." : "Reading processes…"
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text("Top apps")
                .frame(maxWidth: .infinity, alignment: .leading)
            sortButton(.cpu, width: Column.cpu)
            sortButton(.memory, width: Column.memory)
            sortButton(.gpu, width: Column.gpu)
            Spacer().frame(width: Column.action + 4)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private func sortButton(_ metric: Metric, width: CGFloat) -> some View {
        Button {
            store.metric = metric
        } label: {
            HStack(spacing: 2) {
                if store.metric == metric {
                    Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
                }
                Text(metric.title)
            }
            .foregroundStyle(store.metric == metric ? .primary : .secondary)
            .frame(width: width, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sort by \(metric.title)")
    }
}

private struct AppRow: View {
    @EnvironmentObject private var store: StatsStore
    let app: AppUsage
    @State private var hovering = false

    private var isConfirming: Bool { store.confirmingAppID == app.id }

    var body: some View {
        HStack(spacing: 0) {
            Image(nsImage: IconCache.shared.icon(for: app))
                .resizable()
                .interpolation(.high)
                .frame(width: 20, height: 20)
                .padding(.trailing, 8)

            if isConfirming { confirmation } else { usage }
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(isConfirming ? 0.09 : hovering ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { menu }
    }

    private var usage: some View {
        Group {
            HStack(spacing: 5) {
                Text(app.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if app.processCount > 1 {
                    Text("\(app.processCount)")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                        .help("\(app.processCount) processes")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            value(Format.load(app.cpu), for: .cpu, width: Column.cpu)
            value(Format.bytes(app.memory), for: .memory, width: Column.memory)
            value(app.gpu >= 0.05 ? Format.load(app.gpu) : "–", for: .gpu, width: Column.gpu)

            action
                .frame(width: Column.action, alignment: .trailing)
                .padding(.leading, 4)
        }
        .font(.callout)
    }

    private func value(_ text: String, for metric: Metric, width: CGFloat) -> some View {
        Text(text)
            .monospacedDigit()
            .foregroundStyle(store.metric == metric ? .primary : .secondary)
            .fontWeight(store.metric == metric ? .medium : .regular)
            .lineLimit(1)
            .frame(width: width, alignment: .trailing)
    }

    @ViewBuilder
    private var action: some View {
        if app.canForceQuit {
            Button {
                store.confirmingAppID = app.id
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0.35)
            .help("Force quit \(app.name)")
            .accessibilityLabel("Force quit \(app.name)")
        } else {
            Image(systemName: "lock.fill")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .opacity(hovering ? 1 : 0.5)
                .help("System process: can't be quit from here")
                .accessibilityLabel("Can't be quit from here")
        }
    }

    private var confirmation: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Force quit \(app.name)?")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                // A row can stand for many processes; say so before they all go.
                Text(app.processCount > 1
                    ? "Ends all \(app.processCount) of its processes."
                    : "Unsaved changes will be lost.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("Cancel") { store.confirmingAppID = nil }
                .keyboardShortcut(.cancelAction)
            Button("Force Quit", role: .destructive) {
                store.confirmingAppID = nil
                store.forceQuit(app)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private var menu: some View {
        if app.canForceQuit {
            if app.bundlePath != nil {
                Button("Quit \(app.name)") { store.quit(app) }
            }
            Button("Force Quit \(app.name)…") { store.confirmingAppID = app.id }
            Divider()
        }
        Button("Show in Finder") {
            let path = app.bundlePath ?? app.executablePath
            guard !path.isEmpty else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }
}

@MainActor
final class IconCache {
    static let shared = IconCache()
    private static let points = 20
    private var icons: [String: NSImage] = [:]

    func icon(for app: AppUsage) -> NSImage {
        if let icon = icons[app.id] { return icon }
        let path = app.bundlePath ?? app.executablePath
        let source = path.isEmpty
            ? NSWorkspace.shared.icon(for: .unixExecutable)
            : NSWorkspace.shared.icon(forFile: path)
        let icon = Self.thumbnail(of: source)
        icons[app.id] = icon
        return icon
    }

    /// A system icon carries every size up to 1024 px, and drawing it decodes
    /// several megabytes. Keep only a bitmap at the size the row shows.
    private static func thumbnail(of source: NSImage) -> NSImage {
        let pixels = points * 2
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return source }
        let size = NSSize(width: points, height: points)
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        source.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }
}

// MARK: - Footer

private struct Footer: View {
    @EnvironmentObject private var store: StatsStore

    var body: some View {
        HStack {
            Button("Open Activity Monitor") {
                let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
            Spacer()
            if store.state.processCount > 0 {
                Text("\(store.state.processCount) processes")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Quit SadeMonitor") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .buttonStyle(FooterButtonStyle())
        .font(.caption)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct FooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .opacity(configuration.isPressed ? 0.5 : 0.85)
            .contentShape(Rectangle())
    }
}
