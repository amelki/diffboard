// Draws the app icon: swift scripts/make-icon.swift <out.png>
import AppKit
let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(calibratedRed: 0.16, green: 0.20, blue: 0.32, alpha: 1),
                    NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.15, alpha: 1)])!.draw(in: path, angle: -90)
// Diff bars
let bars: [(CGFloat, CGFloat, NSColor)] = [
    (620, 520, NSColor.systemGreen), (540, 380, NSColor.systemGreen),
    (460, 460, NSColor.systemRed), (380, 300, NSColor.white.withAlphaComponent(0.35)),
    (300, 420, NSColor.systemGreen),
]
for (y, w, c) in bars {
    c.setFill()
    NSBezierPath(roundedRect: NSRect(x: 230, y: y, width: w, height: 46), xRadius: 23, yRadius: 23).fill()
}
// Branch glyph
let config = NSImage.SymbolConfiguration(pointSize: 230, weight: .semibold)
if let sym = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
    let tinted = NSImage(size: sym.size)
    tinted.lockFocus()
    sym.draw(in: NSRect(origin: .zero, size: sym.size))
    NSColor.white.set()
    NSRect(origin: .zero, size: sym.size).fill(using: .sourceAtop)
    tinted.unlockFocus()
    tinted.draw(in: NSRect(x: 600, y: 160, width: sym.size.width, height: sym.size.height))
}
image.unlockFocus()
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
