import AppKit
import SwiftUI

// Renders the panel's tabs, every Overview state and the menu bar item to PNG, light and dark, from sample data.
@main
@MainActor
enum Preview {
    static let now = Date(timeIntervalSince1970: 1_764_680_002)

    static func status(_ changes: [String: Any] = [:]) -> FancurveStatus? {
        var object: [String: Any] = [
            "version": 1, "pid": 4242, "updated": now.timeIntervalSince1970 - 2, "state": "running", "warming": false,
            "warm_readings": 5, "average": 84.1, "reading": 85.0, "sensor": "TVD0", "failed_readings": 0,
            "level": 3, "curve_level": 3, "target_rpm": 4000, "reason": "curve", "down_in": NSNull(), "down_to_rpm": NSNull(),
            "curve": ["thresholds": [68, 75, 82, 88, 94], "rpm": [0, 2500, 3200, 4000, 4800, -1],
                      "hysteresis": 4, "hold": 180, "emergency_on": 105, "emergency_off": 100],
            "fans": [["by_apple": false, "error": false], ["by_apple": false, "error": false]],
        ]
        object.merge(changes) { $1 }
        return FancurveStatus.current(from: try! JSONSerialization.data(withJSONObject: object), now: now)
    }

    static func smc(_ rpm: [Double], manual: Bool, top: Double, key: String = "TVD0") -> SMCSample {
        var seed: UInt64 = 20_261_202
        func random() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 33) / Double(1 << 31)
        }
        let groups = [("Tp0", 40), ("Tg0", 24), ("Tm0", 12), ("Tf0", 8), ("TPD", 16), ("TCM", 14), ("TVD", 10), ("TVV", 12)]
        let letters = Array("123456789ABCDEFGHIJKLMNOPQRSTUVWXYZacdefghijklmn")
        var sensors = [SensorReading(key: key, value: top), SensorReading(key: key == "TVD0" ? "TCMb" : "TVD0", value: top - 0.4)]
        for (prefix, count) in groups {
            for index in 0..<count { sensors.append(SensorReading(key: prefix + String(letters[index]), value: 35 + (top - 36) * (0.55 + 0.45 * random()))) }
        }
        return SMCSample(
            fans: zip(rpm, [5349.0, 5777]).map { FanReading(current: $0, target: $0, minimum: 1350, maximum: $1, isManual: manual) },
            sensors: SMCSample.sorted(sensors))
    }

    static func model(_ changes: [String: Any]?, _ smc: SMCSample) -> PanelModel {
        PanelModel.make(status: changes.flatMap { status($0) }, smc: smc, fallbackCurve: .standard, now: now)
    }

    static var history: History {
        var history = History()
        var average = 70.2
        for index in 0...120 {
            let t = Double(index) * 5
            let s = min(1, max(0, (t - 40) / 440)), ease = s * s * (3 - 2 * s)
            let reading = 69.6 + 15.6 * ease + 1.1 * sin(t / 23) + 0.7 * sin(t / 9.7 + 1.3) + 0.45 * sin(t / 4.1 + 0.5)
            average += (reading - average) / 6
            let level = max(1, Curve.standard.level(for: average))
            let rpm = Curve.standard.rpm[level]
            history.append(HistorySample(
                time: now.addingTimeInterval(t - 600), average: average, reading: reading,
                fans: [rpm + 7 * sin(Double(index) * 1.7), rpm - 6 + 6 * sin(Double(index) * 2.3 + 1)], level: level))
        }
        return history
    }

    static func main() {
        guard CommandLine.arguments.count == 2 else { fatalError("preview OUTPUT-FOLDER") }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        let byApple = [["by_apple": true, "error": false], ["by_apple": true, "error": false]]
        let working = model([:], smc([4012, 3994], manual: true, top: 85.0))
        let panels: [(String, PanelModel, PanelTab)] = [
            ("overview-working", working, .overview),
            ("overview-cool", model(["average": 52.1, "reading": 52.4, "level": 0, "curve_level": 0, "target_rpm": 0],
                                    smc([0, 0], manual: false, top: 52.4)), .overview),
            ("overview-coming-down", model(["average": 76.9, "reading": 74.2, "sensor": "TCMb", "down_in": 132, "down_to_rpm": 3200],
                                           smc([4006, 3991], manual: true, top: 74.2, key: "TCMb")), .overview),
            ("overview-apple-higher", model(["average": 70.8, "reading": 72.5, "sensor": "TCMb", "level": 1, "curve_level": 1, "target_rpm": 2500, "fans": byApple],
                                            smc([2710, 2930], manual: false, top: 72.5, key: "TCMb")), .overview),
            ("overview-emergency", model(["average": 101.2, "reading": 105.8, "level": 6, "curve_level": 5, "target_rpm": -1, "reason": "emergency"],
                                         smc([5104, 5512], manual: true, top: 105.8)), .overview),
            ("overview-measuring", model(["warming": true, "warm_readings": 3, "average": NSNull(), "reading": 58.2, "sensor": "TCMb", "level": 0, "curve_level": 0, "target_rpm": 0],
                                         smc([1352, 1455], manual: false, top: 58.2, key: "TCMb")), .overview),
            ("overview-not-running", model(nil, smc([1357, 1462], manual: false, top: 84.1)), .overview),
            ("sensors", working, .sensors),
            ("history", working, .history),
        ]
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            for (name, model, tab) in panels {
                let view = PanelView(model: model, history: history, tab: tab).padding(20)
                    .background(scheme == .dark ? Color(white: 0.07) : Color(white: 0.86))
                write(render(view, scheme), to: folder.appendingPathComponent("\(name)-\(suffix).png"))
            }
            let theme = Theme.of(scheme)
            let hover = HistoryView(model: working, history: history, t: theme, hover: 0.62).padding(16).background(theme.panel)
            write(render(hover, scheme), to: folder.appendingPathComponent("history-hover-\(suffix).png"))
        }
        write(menuBar(panels.map(\.1.menu)), to: folder.appendingPathComponent("menu-bar.png"))
        print("Rendered to \(folder.path)")
    }

    static func render(_ view: some View, _ scheme: ColorScheme) -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * 2, pixelsHigh: Int(host.bounds.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// One row per appearance, one item per state, on the menu bar colours of the design.
    static func menuBar(_ states: [MenuBarState]) -> NSBitmapImageRep {
        let cell = NSSize(width: 70, height: 28)
        let size = NSSize(width: cell.width * Double(states.count), height: cell.height * 2)
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        for (row, dark) in [false, true].enumerated() {
            let text = dark ? NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1) : NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
            (dark ? NSColor(srgbRed: 0.12, green: 0.125, blue: 0.15, alpha: 1) : NSColor(srgbRed: 0.914, green: 0.918, blue: 0.937, alpha: 1)).setFill()
            let y = size.height - cell.height * Double(row + 1)
            NSRect(x: 0, y: y, width: size.width, height: cell.height).fill()
            for (column, state) in states.enumerated() {
                let title = MenuBarLabel.title(state, dark: dark, plain: text)
                let width = title.size().width + (state.warning ? 17 : 0)
                let x = cell.width * Double(column) + (cell.width - width) / 2
                title.draw(at: NSPoint(x: x, y: y + (cell.height - title.size().height) / 2))
                if state.warning, let image = MenuBarLabel.warningImage {
                    let tinted = image.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [text])) ?? image
                    tinted.draw(in: NSRect(x: x + title.size().width + 4, y: y + (cell.height - 13) / 2, width: 13, height: 13))
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    static func write(_ bitmap: NSBitmapImageRep, to url: URL) {
        try! bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }
}
