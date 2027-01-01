import AppKit
import Foundation
import Testing
@testable import JustDaberApp

@Suite("Menu bar mark")
struct MenuBarMarkTests {
    private static let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources")

    /// The strongest alpha in the image, drawn at two pixels a point.
    private func strongestAlpha(_ image: NSImage) throws -> CGFloat {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36,
                                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = MenuBarMark.size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: MenuBarMark.size))
        var strongest: CGFloat = 0
        for x in 0..<36 { for y in 0..<36 { strongest = max(strongest, rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) } }
        return strongest
    }

    @Test("The shipped mark is an 18 pt template, dimmed while the model loads")
    func shippedMark() throws {
        let one = try #require(NSImageRep(contentsOf: Self.resources.appendingPathComponent("MenuBarIcon.png")))
        let two = try #require(NSImageRep(contentsOf: Self.resources.appendingPathComponent("MenuBarIcon@2x.png")))
        #expect(one.pixelsWide == 18 && one.pixelsHigh == 18)
        #expect(two.pixelsWide == 36 && two.pixelsHigh == 36)
        two.size = MenuBarMark.size
        let mark = NSImage(size: MenuBarMark.size)
        mark.addRepresentation(two)

        let ready = try #require(MenuBarMark.image(modelReady: true, mark: mark))
        let loading = try #require(MenuBarMark.image(modelReady: false, mark: mark))
        #expect(ready.isTemplate && loading.isTemplate)
        #expect(ready.size == MenuBarMark.size)
        #expect(try strongestAlpha(ready) > 0.9)
        #expect(try abs(strongestAlpha(loading) - MenuBarMark.loadingOpacity) < 0.05)
    }

    @Test("Without the file, Apple's symbol is shown")
    func missingFile() {
        #expect(MenuBarMark.image(modelReady: true, mark: nil)?.isTemplate == true)
        #expect(MenuBarMark.image(modelReady: false, mark: nil) != nil)
    }
}
