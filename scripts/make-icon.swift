// Renders the AudioSplit app icon (one signal splitting into two outputs) to a 1024px PNG.
// usage: swift make-icon.swift out.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// macOS squircle-ish tile with margin
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let path = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
ctx.saveGState()
path.addClip()
NSGradient(colors: [NSColor(red: 0.06, green: 0.09, blue: 0.20, alpha: 1),
                    NSColor(red: 0.09, green: 0.22, blue: 0.55, alpha: 1)])!.draw(in: tile, angle: -60)
ctx.restoreGState()

func stroke(_ p: NSBezierPath, _ color: NSColor, _ width: CGFloat) {
    p.lineWidth = width; p.lineCapStyle = .round; p.lineJoinStyle = .round
    color.setStroke(); p.stroke()
}

// incoming waveform (left)
let wave = NSBezierPath()
wave.move(to: NSPoint(x: 210, y: 512))
let amps: [CGFloat] = [0, 60, -110, 150, -80, 40, 0]
for (i, a) in amps.enumerated() { wave.line(to: NSPoint(x: 210 + CGFloat(i) * 42, y: 512 + a)) }
stroke(wave, .white, 30)

// split point
let split = NSPoint(x: 470, y: 512)
func branch(_ to: NSPoint) -> NSBezierPath {
    let p = NSBezierPath(); p.move(to: split)
    p.curve(to: to, controlPoint1: NSPoint(x: 600, y: 512), controlPoint2: NSPoint(x: 600, y: to.y)); return p
}
let blue = NSColor(red: 0.36, green: 0.66, blue: 1.0, alpha: 1)
let yellow = NSColor(red: 1.0, green: 0.80, blue: 0.16, alpha: 1)
stroke(branch(NSPoint(x: 760, y: 700)), blue, 34)
stroke(branch(NSPoint(x: 760, y: 324)), yellow, 34)

// output dots
for (pt, c) in [(NSPoint(x: 790, y: 700), blue), (NSPoint(x: 790, y: 324), yellow)] {
    c.setFill(); NSBezierPath(ovalIn: NSRect(x: pt.x - 52, y: pt.y - 52, width: 104, height: 104)).fill()
}
NSColor.white.setFill(); NSBezierPath(ovalIn: NSRect(x: split.x - 26, y: split.y - 26, width: 52, height: 52)).fill()

image.unlockFocus()
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
