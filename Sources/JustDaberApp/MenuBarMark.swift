import AppKit

/// The JD mark shown in the menu bar while nothing is being dictated.
/// A template image, so macOS colours it for light and dark menu bars.
enum MenuBarMark {
    static let size = NSSize(width: 18, height: 18)
    /// How strong the mark is while the model is still loading.
    static let loadingOpacity: CGFloat = 0.45

    /// The mark, or Apple's symbol used before it when the file is missing from the bundle.
    static func image(modelReady: Bool, mark: NSImage? = NSImage(named: "MenuBarIcon")) -> NSImage? {
        guard let mark, mark.isValid else {
            let symbol = NSImage(systemSymbolName: "waveform", accessibilityDescription: "JustDaber")
            symbol?.isTemplate = true
            return symbol
        }
        let opacity = modelReady ? 1 : loadingOpacity
        let image = NSImage(size: size, flipped: false) { rect in
            mark.draw(in: rect, from: .zero, operation: .sourceOver, fraction: opacity)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = modelReady ? "JustDaber" : "JustDaber, loading"
        return image
    }
}
