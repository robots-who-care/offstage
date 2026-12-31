import AppKit
import ObjectiveC
import OffstageSPI
import Synchronization

/// Sees every color, date and time, and datalist picker a page asks WebKit's app process for, with the view it is for, and
/// refuses the color picker for a view the engine claims (ofs-5uz.15; docs/architecture.md, "Native UI surfaces").
///
/// WebKit makes one app-side object per picker request (`WKColorPopoverMac`, `WKDateTimePicker`,
/// `WKDataListSuggestionsController`), passing the web view, before it shows anything. Hidden sessions never see the
/// date picker or the suggestion list: they are child windows a windowless view has nowhere to attach (and a live
/// session's `HostWindow` refuses). But for a windowless view nothing past this point names the web view, so the gate
/// wraps the three initializers and tells the engine which view asked.
///
/// The color picker is refused here, not only observed: WebKit's `setAndShowPicker:...` makes the shared `NSColorPanel`
/// (it becomes the panel's delegate) before it shows its popover, and `PopoverGate` can only swallow the popover after
/// that. Measured on macOS 27.3 (NativeSurfaceTests): one `color.showPicker()` in a hidden session left an `NSColorPanel`
/// in the process, never ordered in. For a view the handler claims, the initializer is not run: the allocated object is
/// released and nil returned, which WebKit's `WebColorPickerMac` keeps as a nil picker, so every later message to it does
/// nothing. The page's `showPicker()` returns normally and the input stays logically open until the page changes, as the
/// date picker does when it is not attached (harness/fixtures/notes/native-popups.md).
///
/// Private API (`popups.picker-requests`), declared in `OffstageSPI.h`. The initializers' first argument is a C++
/// reference and their ownership is the init family's (the receiver consumed, a retained object returned), so the
/// replacement passes the raw pointers through untouched and never retains or reads them, apart from looking at the view
/// and releasing a receiver it refuses.
@MainActor
public enum PickerRequestGate {
    /// The picker WebKit was asked for.
    public enum Picker: String, Sendable, CaseIterable {
        case color, dateTime, datalist
    }

    /// Hears each request, on the main thread, before WebKit builds the picker. Returning true refuses a color picker
    /// (the initializer returns nil); for the date picker and the suggestion list the answer is ignored.
    public typealias Handler = @MainActor (Picker, NSView) -> Bool

    /// Installs the wrappers once per process; later calls replace the handler.
    ///
    /// - Throws: `SPIError.unavailable` when a class or initializer is missing or disabled, `SPIError.webKitFailure`
    ///   when a method cannot be found to replace. Nothing is replaced unless all three are found.
    public static func install(reporting handler: @escaping Handler) throws(SPIError) {
        try SPIRegistry.require(.pickerRequests)
        currentHandler = handler
        guard !isInstalled else { return }
        var methods: [(Method, Selector, Picker)] = []
        for (className, selectorName, picker) in targets {
            guard let cls = NSClassFromString(className), let method = class_getInstanceMethod(cls, NSSelectorFromString(selectorName)),
                  definesOwnMethod(cls, NSSelectorFromString(selectorName)) else {
                throw .webKitFailure(operation: "picker request gate", message: "\(className) \(selectorName) was not found")
            }
            methods.append((method, NSSelectorFromString(selectorName), picker))
        }
        for (method, selector, picker) in methods { wrap(method, selector, picker) }
        isInstalled = true
    }

    /// True once the wrappers are in place.
    public private(set) static var isInstalled = false

    /// Picker requests seen since launch, for any view. Readable from any thread.
    public nonisolated static var requestCount: Int { requests.withLock { $0 } }

    /// Color pickers refused since launch. Readable from any thread.
    public nonisolated static var refusedColorPickers: Int { refusedColors.withLock { $0 } }

    private nonisolated static let requests = Mutex(0)
    private nonisolated static let refusedColors = Mutex(0)
    private static var currentHandler: Handler = { _, _ in false }

    private static let targets: [(String, String, Picker)] = [
        ("WKColorPopoverMac", "initWithFrame:inView:", .color),
        ("WKDateTimePicker", "initWithParams:inView:", .dateTime),
        ("WKDataListSuggestionsController", "initWithInformation:inView:", .datalist),
    ]

    private typealias InitFunction = @convention(c) (UnsafeRawPointer?, Selector, UnsafeRawPointer?, UnsafeRawPointer?) -> UnsafeRawPointer?
    private typealias InitBlock = @convention(block) (UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?) -> UnsafeRawPointer?

    private static func wrap(_ method: Method, _ selector: Selector, _ picker: Picker) {
        let original = unsafeBitCast(method_getImplementation(method), to: InitFunction.self)
        let replacement: InitBlock = { receiver, argument, view in
            var refuses = false
            if let view, Thread.isMainThread {
                // Borrowed, not owned: the caller keeps its reference, and this one ends with the call.
                let object = Unmanaged<AnyObject>.fromOpaque(view).takeUnretainedValue()
                if let view = object as? NSView {
                    refuses = MainActor.assumeIsolated { notice(picker, for: view) } && picker == .color
                }
            }
            guard refuses, let receiver else { return original(receiver, selector, argument, view) }
            // The init family consumes the receiver: a refused one is released here, as a failing initializer would.
            refusedColors.withLock { $0 += 1 }
            Unmanaged<AnyObject>.fromOpaque(receiver).release()
            return nil
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private static func notice(_ picker: Picker, for view: NSView) -> Bool {
        requests.withLock { $0 += 1 }
        return currentHandler(picker, view)
    }

    private static func definesOwnMethod(_ cls: AnyClass, _ selector: Selector) -> Bool {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(cls, &count) else { return false }
        defer { free(methods) }
        return (0..<Int(count)).contains { method_getName(methods[$0]) == selector }
    }
}

/// The file chooser's accepted types (`files.accept-types`, ofs-5uz.15): `accept`'s MIME types and extensions as WebKit
/// parsed them. Page text: the engine reports them only in the untrusted block.
@MainActor
public enum SPIOpenPanel {
    /// The MIME types, then the extensions; empty when the input names none or the SPI is unavailable.
    public static func acceptedTypes(of parameters: WKOpenPanelParameters, features: SPIFeatures = .processWide) -> [String] {
        guard features.isUsable(.fileChooserTypes) else { return [] }
        return parameters._acceptedMIMETypes + parameters._acceptedFileExtensions
    }
}
