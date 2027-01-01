// Draws Resources/AppIcon.icns and the menu bar PNGs from the SVG files in Resources/Logo.
// Run from the project folder: swift Scripts/make_icons.swift
import AppKit

let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")

func canvas(_ pixels: Int, _ draw: (NSRect) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!.retagging(with: .sRGB)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.imageInterpolation = .high
    draw(NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func svg(_ name: String) -> NSImage {
    NSImage(contentsOf: resources.appendingPathComponent("Logo/\(name).svg"))!
}

func write(_ rep: NSBitmapImageRep, _ url: URL) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

// App icon: one 1024 px drawing with a soft shadow, reduced to every size.
let icon = svg("AppIcon")
let full = canvas(1024) { rect in
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.shadowBlurRadius = 20 // sigma 10
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.set()
    icon.draw(in: rect)
}
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaber-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let rep = pixels == 1024 ? full : canvas(pixels) { rect in
            _ = full.draw(in: rect, from: .zero, operation: .copy, fraction: 1, respectFlipped: false,
                          hints: [.interpolation: NSImageInterpolation.high.rawValue])
        }
        try write(rep, iconset.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
    }
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("AppIcon.icns").path]
try tool.run()
tool.waitUntilExit()
guard tool.terminationStatus == 0 else { fatalError("iconutil failed") }

// Menu bar: 18 points, for ordinary and Retina screens.
let mark = svg("MenuBarIcon")
for (pixels, name) in [(18, "MenuBarIcon"), (36, "MenuBarIcon@2x")] {
    let rep = canvas(pixels) { mark.draw(in: $0) }
    rep.size = NSSize(width: 18, height: 18)
    try write(rep, resources.appendingPathComponent("\(name).png"))
}
