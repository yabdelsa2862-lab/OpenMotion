// Renders the OpenMotion app icon (1024x1024 PNG). Run: swift scripts/make-icon.swift out.png
import AppKit
import CoreGraphics

let size = 1024
let out = CommandLine.arguments.dropFirst().first ?? "icon.png"
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(colorSpace: cs, components: [r, g, b, a])! }
let S = CGFloat(size), C = CGPoint(x: S / 2, y: S / 2)

// Background: deep indigo to near-black, lit from the top.
let bg = CGGradient(colorsSpace: cs, colors: [rgb(0.17, 0.16, 0.42), rgb(0.05, 0.05, 0.14)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(bg, startCenter: CGPoint(x: S * 0.5, y: S * 0.78), startRadius: 0, endCenter: CGPoint(x: S * 0.5, y: S * 0.78), endRadius: S * 1.05, options: [.drawsAfterEndLocation])

// Orbit ring: the path a gimbal sweeps, open at the bottom right where the subject sits.
ctx.setLineCap(.round)
ctx.setLineWidth(34)
ctx.setStrokeColor(rgb(1, 1, 1, 0.92))
let R: CGFloat = 318
ctx.addArc(center: C, radius: R, startAngle: CGFloat(-20) * .pi / 180, endAngle: CGFloat(-20 + 295) * .pi / 180, clockwise: false)
ctx.strokePath()

// Viewfinder corners.
ctx.setLineWidth(30)
ctx.setStrokeColor(rgb(0.45, 0.88, 1, 0.95))
let h: CGFloat = 150, arm: CGFloat = 84
for (sx, sy) in [(-1.0, 1.0), (1.0, 1.0), (-1.0, -1.0), (1.0, -1.0)] {
    let cx = C.x + CGFloat(sx) * h, cy = C.y + CGFloat(sy) * h
    ctx.move(to: CGPoint(x: cx - CGFloat(sx) * arm, y: cy))
    ctx.addLine(to: CGPoint(x: cx, y: cy))
    ctx.addLine(to: CGPoint(x: cx, y: cy - CGFloat(sy) * arm))
    ctx.strokePath()
}

// The tracked subject: a glowing dot on the ring.
let a = CGFloat(-20) * .pi / 180
let dot = CGPoint(x: C.x + R * cos(a), y: C.y + R * sin(a))
let glow = CGGradient(colorsSpace: cs, colors: [rgb(0.45, 1, 0.75, 0.55), rgb(0.45, 1, 0.75, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: dot, startRadius: 0, endCenter: dot, endRadius: 120, options: [])
ctx.setFillColor(rgb(0.55, 1, 0.8))
ctx.fillEllipse(in: CGRect(x: dot.x - 46, y: dot.y - 46, width: 92, height: 92))
ctx.setFillColor(rgb(1, 1, 1))
ctx.fillEllipse(in: CGRect(x: dot.x - 18, y: dot.y - 18, width: 36, height: 36))

// Centre dot: the camera.
ctx.setFillColor(rgb(1, 1, 1, 0.95))
ctx.fillEllipse(in: CGRect(x: C.x - 26, y: C.y - 26, width: 52, height: 52))

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
