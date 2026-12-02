import SwiftUI

/// The colours of the approved design, light and dark.
struct Theme {
    let panel, border, fg, fg2, fg3, sep, track, control: Color
    let segTrack, segSel, segShadow, zebra: Color
    let orange, orangeTint, red, redTint, redText, amber, amberTint, green: Color
    let neutralTint, neutralIcon, ladderGray: Color
    let blue, readLine, grid, base, fan1, fan2, tooltip, tipShadow, bandTint, barGray, rule: Color

    static func of(_ scheme: ColorScheme) -> Theme { scheme == .dark ? dark : light }

    static let light = Theme(
        panel: hex(0xF5F5F7), border: .black.opacity(0.12), fg: hex(0x1D1D1F), fg2: hex(0x5E5E63), fg3: hex(0x68686D),
        sep: .black.opacity(0.10), track: .black.opacity(0.08), control: .black.opacity(0.06),
        segTrack: .black.opacity(0.06), segSel: .white, segShadow: .black.opacity(0.14), zebra: .black.opacity(0.035),
        orange: hex(0xE67E00), orangeTint: hex(0xFF9500, 0.13), red: hex(0xD93025), redTint: hex(0xFBE5E3), redText: hex(0xB3261E),
        amber: hex(0x8F6400), amberTint: hex(0xFFC400, 0.18), green: hex(0x1E9E3A),
        neutralTint: .black.opacity(0.045), neutralIcon: hex(0x5E5E63), ladderGray: hex(0x8E8E93),
        blue: hex(0x257DE0), readLine: hex(0x9A9AA0), grid: .black.opacity(0.08), base: .black.opacity(0.25),
        fan1: hex(0x00B894), fan2: hex(0x6A4CE2), tooltip: .white, tipShadow: .black.opacity(0.16),
        bandTint: hex(0xFF9500, 0.10), barGray: hex(0xAEAEB2), rule: .black.opacity(0.30))

    static let dark = Theme(
        panel: hex(0x28282B), border: .white.opacity(0.10), fg: hex(0xF5F5F7), fg2: hex(0xB0B0B5), fg3: hex(0x98989D),
        sep: .white.opacity(0.10), track: .white.opacity(0.11), control: .white.opacity(0.09),
        segTrack: .white.opacity(0.08), segSel: .white.opacity(0.20), segShadow: .black.opacity(0.35), zebra: .white.opacity(0.04),
        orange: hex(0xFF9F0A), orangeTint: hex(0xFF9F0A, 0.15), red: hex(0xFF453A), redTint: hex(0xFF453A, 0.18), redText: hex(0xFF8A80),
        amber: hex(0xFFD60A), amberTint: hex(0xFFD60A, 0.12), green: hex(0x32D74B),
        neutralTint: .white.opacity(0.06), neutralIcon: hex(0xB0B0B5), ladderGray: hex(0x8E8E93),
        blue: hex(0x338CED), readLine: hex(0x7C7C82), grid: .white.opacity(0.09), base: .white.opacity(0.28),
        fan1: hex(0x00A888), fan2: hex(0x9887EF), tooltip: hex(0x3A3A3E), tipShadow: .black.opacity(0.45),
        bandTint: hex(0xFF9F0A, 0.12), barGray: hex(0x6E6E73), rule: .white.opacity(0.35))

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
