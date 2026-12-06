// Draws Fan Monitor's app icon and the dmg window's background, the same pixels on every run. scripts/icon.sh runs it.
//   icon iconset FOLDER       every PNG iconutil needs: icon_<n>x<n>.png and icon_<n>x<n>@2x.png, n = 16…512
//   icon background FOLDER    background.png (660×392) and background@2x.png, for the dmg window
// The art is "Heat Ring", ported from its SVG master. A new design replaces the bodies of drawIcon and drawBackground,
// nothing else; svg() takes path data as the SVG has it.
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// The dmg window: a 660×392 picture under Finder's 28-point title bar, and the centres of its two 128-point icons.
/// release.sh sets the same window and icon positions.
enum DMGLayout {
    static let size = CGSize(width: 660, height: 392)
    static let app = CGPoint(x: 170, y: 148)
    static let applications = CGPoint(x: 490, y: 148)
}

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}

/// SVG path data with the commands the art uses: M L C A Z, and m l c a in lower case. Arcs are circular and unrotated.
func svg(_ data: String) -> CGPath {
    let path = CGMutablePath()
    var tokens: [String] = []
    var number = ""
    for character in data {
        if character.isLetter && character != "e" {
            if !number.isEmpty { tokens.append(number); number = "" }
            tokens.append(String(character))
        } else if character == " " || character == "," || (character == "-" && !number.isEmpty && !number.hasSuffix("e")) {
            if !number.isEmpty { tokens.append(number); number = "" }
            if character == "-" { number = "-" }
        } else {
            number.append(character)
        }
    }
    if !number.isEmpty { tokens.append(number) }
    var index = 0, command = "M", current = CGPoint.zero
    func next() -> CGFloat { defer { index += 1 }; return CGFloat(Double(tokens[index])!) }
    func point(_ relative: Bool) -> CGPoint {
        let x = next(), y = next()
        return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
    }
    while index < tokens.count {
        if Double(tokens[index]) == nil { command = tokens[index]; index += 1 }
        let relative = command == command.lowercased()
        switch command.uppercased() {
        case "M": current = point(relative); path.move(to: current); command = relative ? "l" : "L"
        case "L": current = point(relative); path.addLine(to: current)
        case "C":
            let base = current, x1 = next(), y1 = next(), x2 = next(), y2 = next(), x = next(), y = next()
            let offset = relative ? base : .zero
            current = CGPoint(x: offset.x + x, y: offset.y + y)
            path.addCurve(to: current, control1: CGPoint(x: offset.x + x1, y: offset.y + y1),
                          control2: CGPoint(x: offset.x + x2, y: offset.y + y2))
        case "A":
            let radius = next(); _ = next(); _ = next()
            let large = next() != 0, sweep = next() != 0
            let start = current, end = point(relative)
            let dx = end.x - start.x, dy = end.y - start.y, chord = (dx * dx + dy * dy).squareRoot()
            let r = max(radius, chord / 2), h = (r * r - chord * chord / 4).squareRoot() * (large != sweep ? 1 : -1)
            let centre = CGPoint(x: (start.x + end.x) / 2 - h * dy / chord, y: (start.y + end.y) / 2 + h * dx / chord)
            path.addArc(center: centre, radius: r, startAngle: atan2(start.y - centre.y, start.x - centre.x),
                        endAngle: atan2(end.y - centre.y, end.x - centre.x), clockwise: !sweep)
            current = end
        case "Z": path.closeSubpath(); command = "M"
        default: fatalError("svg: \(command) is not supported")
        }
    }
    return path
}

/// The icon on a 1024×1024 canvas, origin at the top left as in the SVG. `scale` is pixels per canvas unit: shadow
/// offsets and blurs are in pixels. macOS 26 grid: an 824×824 body at 100, 100, continuous corners of radius 185.
func drawIcon(_ c: CGContext, scale: CGFloat) {
    let body = svg("M 628 100 c 103.61 0 155.41 0 194.99 20.16 a 185 185 0 0 1 80.85 80.85 c 20.16 39.57 20.16 91.38 20.16 194.99 L 924 628 c 0 103.61 0 155.41 -20.16 194.99 a 185 185 0 0 1 -80.85 80.85 c -39.57 20.16 -91.38 20.16 -194.99 20.16 L 396 924 c -103.61 0 -155.41 0 -194.99 -20.16 a 185 185 0 0 1 -80.85 -80.85 c -20.16 -39.57 -20.16 -91.38 -20.16 -194.99 L 100 396 c 0 -103.61 0 -155.41 20.16 -194.99 a 185 185 0 0 1 80.85 -80.85 c 39.57 -20.16 91.38 -20.16 194.99 -20.16 Z")

    // Graphite body with its drop shadow: y 12, blur 14 (an SVG standard deviation; CoreGraphics' blur is about twice it).
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale, color: color(0x000000, 0.30))
    c.addPath(body)
    c.setFillColor(color(0x000000))
    c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(body)
    c.clip()
    c.drawLinearGradient(gradient([(0, color(0x363A42)), (1, color(0x16181D))]),
                         start: CGPoint(x: 0, y: 100), end: CGPoint(x: 0, y: 924), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.drawRadialGradient(gradient([(0, color(0xFF9F0A, 0.16)), (1, color(0xFF9F0A, 0))]),
                         startCenter: CGPoint(x: 512, y: 512), startRadius: 0, endCenter: CGPoint(x: 512, y: 512), endRadius: 400, options: [])

    // The level scale bent into an arc: four steps lit, two waiting.
    let steps: [(String, CGColor)] = [
        ("M 306.9 717.1 A 290 290 0 0 1 223.1 537.3", color(0xFFD15C)),
        ("M 222.0 506.9 A 290 290 0 0 1 293.1 321.7", color(0xFFB834)),
        ("M 314.2 299.9 A 290 290 0 0 1 496.8 222.4", color(0xFF9F0A)),
        ("M 527.2 222.4 A 290 290 0 0 1 709.8 299.9", color(0xFF7A1A)),
        ("M 730.9 321.7 A 290 290 0 0 1 802.0 506.9", color(0xFFFFFF, 0.16)),
        ("M 800.9 537.3 A 290 290 0 0 1 717.1 717.1", color(0xFFFFFF, 0.16)),
    ]
    c.setLineWidth(78)
    c.setLineCap(.butt)
    for (data, stroke) in steps {
        c.addPath(svg(data))
        c.setStrokeColor(stroke)
        c.strokePath()
    }

    // Five blades, each with its own white-to-silver gradient.
    let blade = svg("M -18 -58 C -62 -104 -78 -176 -34 -216 C 6 -252 92 -244 122 -196 C 84 -186 46 -150 22 -104 C 12 -84 6 -68 18 -56 Z")
    let silver = gradient([(0, color(0xFFFFFF)), (1, color(0xD5D9E0))])
    for turn in 0..<5 {
        c.saveGState()
        c.translateBy(x: 512, y: 512)
        c.rotate(by: CGFloat(turn) * 72 * .pi / 180)
        c.scaleBy(x: 0.8, y: 0.8)
        c.addPath(blade)
        c.clip()
        c.drawLinearGradient(silver, start: CGPoint(x: 0, y: -230), end: CGPoint(x: 0, y: -60),
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()
    }

    // The hub, and fancurve's orange at its centre.
    let hub = CGRect(x: 512 - 58, y: 512 - 58, width: 116, height: 116)
    c.setFillColor(color(0x24272D))
    c.fillEllipse(in: hub)
    c.setStrokeColor(color(0xFFFFFF))
    c.setLineWidth(14)
    c.strokeEllipse(in: hub)
    c.setFillColor(color(0xFF9F0A))
    c.fillEllipse(in: CGRect(x: 512 - 20, y: 512 - 20, width: 40, height: 40))

    // A light edge along the top, inside the body.
    c.addPath(body)
    c.setLineWidth(6)
    c.replacePathWithStrokedPath()
    c.clip()
    c.drawLinearGradient(gradient([(0, color(0xFFFFFF, 0.55)), (0.35, color(0xFFFFFF, 0))]),
                         start: CGPoint(x: 0, y: 100), end: CGPoint(x: 0, y: 924), options: [.drawsAfterEndLocation])
    c.restoreGState()
}

/// The dmg window's background in points, origin at the top left as in Finder; the icons sit at DMGLayout's centres.
/// One picture serves both appearances, and Finder writes the names under the icons in black (light) or white (dark):
/// the board's gradient is moved to a mid grey that both read on, with the arcs and the line adjusted to it.
func drawBackground(_ c: CGContext) {
    let size = DMGLayout.size
    c.drawLinearGradient(gradient([(0, color(0x7E8188)), (1, color(0x6E7178))]),
                         start: .zero, end: CGPoint(x: 0, y: size.height), options: [])

    // The icon's arc, large and faint behind the window.
    let arcs: [(String, CGColor)] = [
        ("M 163.1 314.9 A 236 236 0 0 1 94.9 168.6", color(0xFF9F0A, 0.16)),
        ("M 94.0 143.9 A 236 236 0 0 1 151.9 -6.8", color(0xFF9F0A, 0.16)),
        ("M 169.0 -24.6 A 236 236 0 0 1 317.6 -87.7", color(0xFF9F0A, 0.16)),
        ("M 342.4 -87.7 A 236 236 0 0 1 491.0 -24.6", color(0xFF9F0A, 0.16)),
        ("M 508.1 -6.8 A 236 236 0 0 1 566.0 143.9", color(0xFFFFFF, 0.08)),
        ("M 565.1 168.6 A 236 236 0 0 1 496.9 314.9", color(0xFFFFFF, 0.08)),
    ]
    c.setLineWidth(30)
    for (data, stroke) in arcs {
        c.addPath(svg(data))
        c.setStrokeColor(stroke)
        c.strokePath()
    }

    // Five steps that brighten towards Applications, and a chevron.
    for (step, alpha) in [0.30, 0.45, 0.60, 0.75, 0.90].enumerated() {
        c.addPath(CGPath(roundedRect: CGRect(x: 268 + 24 * CGFloat(step), y: 143, width: 18, height: 10), cornerWidth: 5, cornerHeight: 5, transform: nil))
        c.setFillColor(color(0xFF9F0A, alpha))
        c.fillPath()
    }
    c.addPath(svg("M 388 136 L 400 148 L 388 160"))
    c.setStrokeColor(color(0xFF9F0A))
    c.setLineWidth(5)
    c.setLineCap(.round)
    c.setLineJoin(.round)
    c.strokePath()

    let text = NSAttributedString(string: "Drag Fan Monitor to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor(cgColor: color(0xFFFFFF))!,
    ])
    let line = CTLineCreateWithAttributedString(text)
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    c.saveGState()
    c.textMatrix = CGAffineTransform(scaleX: 1, y: -1)  // the context is flipped to Finder's top-left origin
    c.textPosition = CGPoint(x: 330 - width / 2, y: 318)
    CTLineDraw(line, c)
    c.restoreGState()
}

/// A bitmap of `width`×`height` pixels with a top-left origin, `scale` pixels per unit, written as PNG.
func render(width: Int, height: Int, scale: CGFloat, dpi: CGFloat = 72, to url: URL, _ draw: (CGContext) -> Void) {
    let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.translateBy(x: 0, y: CGFloat(height))
    c.scaleBy(x: scale, y: -scale)
    draw(c)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, c.makeImage()!, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { fatalError("icon: could not write \(url.path)") }
}

let arguments = CommandLine.arguments
guard arguments.count == 3, ["iconset", "background"].contains(arguments[1]) else {
    FileHandle.standardError.write(Data("usage: icon iconset|background FOLDER\n".utf8))
    exit(2)
}
let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
if arguments[1] == "iconset" {
    for points in [16, 32, 128, 256, 512] {
        for factor in [1, 2] {
            let pixels = points * factor, scale = CGFloat(pixels) / 1024
            let name = "icon_\(points)x\(points)\(factor == 2 ? "@2x" : "").png"
            render(width: pixels, height: pixels, scale: scale, to: folder.appendingPathComponent(name)) { drawIcon($0, scale: scale) }
        }
    }
} else {
    for factor in [1, 2] {
        render(width: Int(DMGLayout.size.width) * factor, height: Int(DMGLayout.size.height) * factor, scale: CGFloat(factor),
               dpi: CGFloat(72 * factor), to: folder.appendingPathComponent(factor == 2 ? "background@2x.png" : "background.png"), drawBackground)
    }
}
