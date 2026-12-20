import AppKit

// Renders the Mango Loom app icon (1024×1024) to the path given as argv[1].
let size = 1024.0
guard CommandLine.arguments.count > 1 else { fatalError("usage: icongen <out.png>") }
let outPath = CommandLine.arguments[1]

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let full = CGRect(x: 0, y: 0, width: size, height: size)

// Rounded "squircle" background with a mango gradient.
let radius = size * 0.2237
let bg = NSBezierPath(roundedRect: full, xRadius: radius, yRadius: radius)
bg.addClip()
let gradient = NSGradient(colors: [
    NSColor(calibratedRed: 1.00, green: 0.70, blue: 0.20, alpha: 1),   // mango
    NSColor(calibratedRed: 0.97, green: 0.42, blue: 0.13, alpha: 1)    // deep orange
])!
gradient.draw(in: full, angle: -90)

// Camera bubble: a white ring with a soft fill.
let d = size * 0.52
let center = CGRect(x: (size - d) / 2, y: (size - d) / 2 + size * 0.015, width: d, height: d)
NSColor.white.withAlphaComponent(0.16).setFill()
NSBezierPath(ovalIn: center).fill()
NSColor.white.setStroke()
let ring = NSBezierPath(ovalIn: center)
ring.lineWidth = size * 0.055
ring.stroke()

// Red record dot in the middle.
let dot = size * 0.17
let dotRect = CGRect(x: (size - dot) / 2, y: (size - dot) / 2 + size * 0.015, width: dot, height: dot)
NSColor(calibratedRed: 0.95, green: 0.23, blue: 0.19, alpha: 1).setFill()
NSBezierPath(ovalIn: dotRect).fill()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png failed") }
try! png.write(to: URL(fileURLWithPath: outPath))
print("wrote \(outPath)")
