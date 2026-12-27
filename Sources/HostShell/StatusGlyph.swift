import AppKit

/// The menubar glyph: the Lucide spotlight chosen on 2026-12-17 (assets/menubar/README.md).
public enum StatusGlyph {
    /// The outline glyph's file in `Contents/Resources`. `scripts/bundle.zsh` copies
    /// `assets/menubar/lucide-spotlight.svg` to this name.
    public static let resourceName = "MenubarSpotlight"
    /// The filled glyph, copied from `assets/menubar/lucide-extended-spotlight-filled.svg`.
    public static let filledResourceName = "MenubarSpotlightFilled"
    public static let resourceExtension = "svg"

    /// The size to draw at, on the 24 pt menubar (assets/menubar/README.md).
    public static let pointSize = NSSize(width: 18, height: 18)

    /// Loads the outline glyph as a template image, so AppKit tints it for light, dark and tinted
    /// menubars. Nil when the resource is missing or unreadable, as it is outside an app bundle.
    public static func load(from bundle: Bundle = .main) -> NSImage? {
        load(named: resourceName, from: bundle)
    }

    /// Loads one of the glyph files as a template image.
    public static func load(named name: String, from bundle: Bundle = .main) -> NSImage? {
        guard let url = bundle.url(forResource: name, withExtension: resourceExtension) else { return nil }
        return load(contentsOf: url)
    }

    /// Loads a glyph file from any location (the tests read `assets/menubar` directly).
    public static func load(contentsOf url: URL) -> NSImage? {
        guard let image = NSImage(contentsOf: url) else { return nil }
        image.size = pointSize
        image.isTemplate = true
        return image
    }
}
