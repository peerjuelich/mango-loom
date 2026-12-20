import AppKit

// DMG window background. Window content is 660×420 pt; render @2x (1320×840),
// tagged as 660×420 pt so Finder shows it at the right size.
let scale = 2.0
let Wpt = 660.0, Hpt = 420.0
let W = Wpt * scale, H = Hpt * scale
guard CommandLine.arguments.count > 1 else { fatalError("usage: bggen <out.png>") }
let outPath = CommandLine.arguments[1]

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(W), pixelsHigh: Int(H),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = ctx

func px(_ pt: Double) -> Double { pt * scale }
func fromTop(_ topPt: Double) -> Double { H - px(topPt) }

// Smooth dark gradient — clean, no glow patch.
NSGradient(colors: [
    NSColor(calibratedWhite: 0.10, alpha: 1),
    NSColor(calibratedWhite: 0.17, alpha: 1)
])!.draw(in: CGRect(x: 0, y: 0, width: W, height: H), angle: 90)

func text(_ s: String, fontPt: Double, weight: NSFont.Weight, color: NSColor,
          topPt: Double, centerXPt: Double) {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: px(fontPt), weight: weight),
        .foregroundColor: color
    ]
    let size = s.size(withAttributes: attrs)
    s.draw(at: NSPoint(x: px(centerXPt) - size.width / 2, y: fromTop(topPt) - size.height),
           withAttributes: attrs)
}

text("Mango Loom", fontPt: 30, weight: .semibold, color: .white, topPt: 60, centerXPt: 330)
text("Zum Installieren in „Programme\u{201C} ziehen",
     fontPt: 14, weight: .regular, color: NSColor(calibratedWhite: 0.62, alpha: 1),
     topPt: 100, centerXPt: 330)

// Arrow between the two icons (icon centers at 255 pt from top).
let arrowY = fromTop(255)
let aGrad = NSGradient(colors: [
    NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.20, alpha: 1),
    NSColor(calibratedRed: 1.0, green: 0.48, blue: 0.12, alpha: 1)
])!
let shaft = NSBezierPath(roundedRect: CGRect(x: px(266), y: arrowY - px(6), width: px(86), height: px(12)),
                         xRadius: px(6), yRadius: px(6))
let head = NSBezierPath()
head.move(to: NSPoint(x: px(346), y: arrowY + px(16)))
head.line(to: NSPoint(x: px(346), y: arrowY - px(16)))
head.line(to: NSPoint(x: px(382), y: arrowY))
head.close()
let arrow = NSBezierPath()
arrow.append(shaft)
arrow.append(head)
aGrad.draw(in: arrow, angle: 0)

NSGraphicsContext.restoreGraphicsState()
rep.size = NSSize(width: Wpt, height: Hpt)   // tag as @2x so Finder sizes it correctly
guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png failed") }
try! png.write(to: URL(fileURLWithPath: outPath))
print("wrote \(outPath)")
