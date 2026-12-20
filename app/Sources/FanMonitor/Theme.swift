import SwiftUI

/// The colours of the approved design, light and dark.
struct Theme {
    let panel, border, fg, fg2, fg3, sep, track, control: Color
    let segTrack, segSel, segShadow, zebra: Color
    let orange, orangeTint, red, redTint, redText, amber, amberTint, green, greenTint: Color
    let neutralTint, neutralIcon, ladderGray: Color
    let blue, readLine, macDraw, grid, base, fan1, fan2, tooltip, tipShadow, bandTint, barGray, rule: Color
    let manual, manualButton, manualTint, bandFill, bandSwatch, sleep, sleepIcon, menuBg, menuShadow, menuHi: Color
    let group, groupBorder, switchOff, tile, tileFg, exec, execFg, processOther, sheetDim: Color
    /// The six series of Processes over time.
    let process: [Color]
    /// Chip temperature from 55 to 100 °C, as the colours of the strip above the power chart.
    let heatStops: [(Double, UInt32)]

    func heat(_ temperature: Double) -> Color {
        let value = min(max(temperature, heatStops[0].0), heatStops[heatStops.count - 1].0)
        let index = max(0, (heatStops.firstIndex { value <= $0.0 } ?? heatStops.count - 1) - 1)
        let low = heatStops[index], high = heatStops[index + 1], fraction = (value - low.0) / (high.0 - low.0)
        func channel(_ shift: UInt32) -> Double {
            let from = Double((low.1 >> shift) & 0xFF), to = Double((high.1 >> shift) & 0xFF)
            return (from + (to - from) * fraction) / 255
        }
        return Color(.sRGB, red: channel(16), green: channel(8), blue: channel(0), opacity: 1)
    }

    static func of(_ scheme: ColorScheme) -> Theme { scheme == .dark ? dark : light }

    static let light = Theme(
        panel: hex(0xF5F5F7), border: .black.opacity(0.12), fg: hex(0x1D1D1F), fg2: hex(0x5E5E63), fg3: hex(0x68686D),
        sep: .black.opacity(0.10), track: .black.opacity(0.08), control: .black.opacity(0.06),
        segTrack: .black.opacity(0.06), segSel: .white, segShadow: .black.opacity(0.14), zebra: .black.opacity(0.035),
        orange: hex(0xE67E00), orangeTint: hex(0xFF9500, 0.13), red: hex(0xD93025), redTint: hex(0xFBE5E3), redText: hex(0xB3261E),
        amber: hex(0x8F6400), amberTint: hex(0xFFC400, 0.18), green: hex(0x1E9E3A), greenTint: hex(0x1E9E3A, 0.16),
        neutralTint: .black.opacity(0.045), neutralIcon: hex(0x5E5E63), ladderGray: hex(0x8E8E93),
        blue: hex(0x257DE0), readLine: hex(0x9A9AA0), macDraw: hex(0x6E6E73), grid: .black.opacity(0.08), base: .black.opacity(0.25),
        fan1: hex(0x00B894), fan2: hex(0x6A4CE2), tooltip: .white, tipShadow: .black.opacity(0.16),
        bandTint: hex(0xFF9500, 0.10), barGray: hex(0xAEAEB2), rule: .black.opacity(0.30),
        manual: hex(0x0A60CC), manualButton: hex(0x0A60CC), manualTint: hex(0x0A7AFF, 0.11), bandFill: hex(0x257DE0, 0.16),
        bandSwatch: hex(0x257DE0, 0.50), sleep: .black.opacity(0.05), sleepIcon: hex(0x8E8E93), menuBg: hex(0xFCFCFD),
        menuShadow: .black.opacity(0.18), menuHi: hex(0x0A7AFF, 0.12),
        group: .white, groupBorder: .black.opacity(0.07), switchOff: .black.opacity(0.14), tile: hex(0xE4E5EA), tileFg: hex(0x3A3A3F),
        exec: hex(0x2C2C2E), execFg: hex(0xE5E5EA), processOther: hex(0xB4B4B9), sheetDim: .black.opacity(0.16),
        process: [hex(0x257DE0), hex(0x00B894), hex(0xF2A600), hex(0xEE7FAC), hex(0x008A17), hex(0x6A4CE2)],
        heatStops: [(55, 0xFBEBDD), (68, 0xF9CFA6), (80, 0xF3A15A), (90, 0xE2711F), (100, 0xB9470A)])

    static let dark = Theme(
        panel: hex(0x28282B), border: .white.opacity(0.10), fg: hex(0xF5F5F7), fg2: hex(0xB0B0B5), fg3: hex(0x98989D),
        sep: .white.opacity(0.10), track: .white.opacity(0.11), control: .white.opacity(0.09),
        segTrack: .white.opacity(0.08), segSel: .white.opacity(0.20), segShadow: .black.opacity(0.35), zebra: .white.opacity(0.04),
        orange: hex(0xFF9F0A), orangeTint: hex(0xFF9F0A, 0.15), red: hex(0xFF453A), redTint: hex(0xFF453A, 0.18), redText: hex(0xFF8A80),
        amber: hex(0xFFD60A), amberTint: hex(0xFFD60A, 0.12), green: hex(0x32D74B), greenTint: hex(0x32D74B, 0.20),
        neutralTint: .white.opacity(0.06), neutralIcon: hex(0xB0B0B5), ladderGray: hex(0x8E8E93),
        blue: hex(0x338CED), readLine: hex(0x7C7C82), macDraw: hex(0x7C7C82), grid: .white.opacity(0.09), base: .white.opacity(0.28),
        fan1: hex(0x00A888), fan2: hex(0x9887EF), tooltip: hex(0x3A3A3E), tipShadow: .black.opacity(0.45),
        bandTint: hex(0xFF9F0A, 0.12), barGray: hex(0x6E6E73), rule: .white.opacity(0.35),
        manual: hex(0x5AA9FF), manualButton: hex(0x0A6CDB), manualTint: hex(0x0A84FF, 0.20), bandFill: hex(0x338CED, 0.24),
        bandSwatch: hex(0x338CED, 0.60), sleep: .white.opacity(0.055), sleepIcon: hex(0x8E8E93), menuBg: hex(0x333337),
        menuShadow: .black.opacity(0.55), menuHi: hex(0x0A84FF, 0.28),
        group: .white.opacity(0.05), groupBorder: .white.opacity(0.08), switchOff: .white.opacity(0.20), tile: hex(0x4A4A4F),
        tileFg: hex(0xF5F5F7), exec: hex(0x1A1A1C), execFg: hex(0xD1D1D6), processOther: hex(0x5E5E63), sheetDim: .black.opacity(0.42),
        process: [hex(0x338CED), hex(0x00A888), hex(0xD28E05), hex(0xE24D8B), hex(0x0AAC23), hex(0x9887EF)],
        heatStops: [(55, 0x3E3129), (68, 0x6B4524), (80, 0xA8611F), (90, 0xE07E22), (100, 0xFFA14A)])

    private static func hex(_ value: UInt32, _ opacity: Double = 1) -> Color {
        Color(
            .sRGB, red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255, opacity: opacity)
    }
}

extension Font {
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func key(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}
