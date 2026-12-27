import Darwin
import Foundation

/// Loads the input gate's dylib into the running app, for `harness/gate.zsh --bundle` (`--target app`).
///
/// It lives here because this is the one target allowed to resolve names at run time. Nothing in
/// it touches private API: the gate dylib does, through its own guarded wrapper. The caller
/// (`Sources/Offstage/DevGateHook.swift`) decides whether loading is allowed at all and checks the
/// dylib's signature first; this type only opens the file and calls its entry point.
///
/// Since ofs-vhe.21 the entry point takes the app's product link, an Objective-C block the gate calls with one JSON
/// request at a time (`DevGateProduct`), so the gate's cells drive the product's own engine, never a copy of it. The
/// entry point is `offstage_gate_run_with_product`. (ofs-5uz.1 added an injection link for the gate's own NSEvent cells
/// under `offstage_gate_run_with_links`; ofs-5uz.3 removed it with those cells, since the product's own NSEvent route now
/// runs through the product link, and a dylib with only that name is refused as stale.)
public enum DevGateLoader {
    /// Why the dylib could not be started.
    public enum LoadError: Error, CustomStringConvertible, Equatable {
        case cannotOpen(String)
        case entryPointMissing

        public var description: String {
            switch self {
            case .cannotOpen(let reason): "cannot open the gate dylib: \(reason)"
            case .entryPointMissing: "the gate dylib has no \(DevGateLoader.entryPointName) entry point (rebuild it: harness/gate/build.zsh --dylib)"
            }
        }
    }

    /// The dylib's C entry point.
    public static let entryPointName = "offstage_gate_run_with_product"

    /// The product link: the gate sends a JSON request and gets one JSON reply, on the main thread.
    public typealias ProductLink = @convention(block) (NSString, @escaping @convention(block) (NSString) -> Void) -> Void

    private typealias Completion = @convention(c) (UnsafePointer<CChar>?) -> Void
    private typealias Entry = @convention(c) (UnsafePointer<CChar>, UnsafeRawPointer?, Completion) -> Void

    /// The Swift side of the C completion; there is one run at a time, so one slot is enough.
    private nonisolated(unsafe) static var pending: (@MainActor (String?) -> Void)?
    /// Kept alive for the run: the dylib holds the link only as an unretained pointer until it copies the block.
    private nonisolated(unsafe) static var liveLink: AnyObject?

    /// Starts one gate run from the dylib and returns at once. `completion` runs on the main
    /// thread with nil on success, or the reason the run failed. Call on the main thread.
    /// The dylib stays loaded for the life of the process; `product` is released when the run ends.
    @MainActor
    public static func start(
        dylibPath: String,
        argumentsJSON: String,
        product: ProductLink?,
        completion: @escaping @MainActor (String?) -> Void
    ) throws {
        guard let handle = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL) else {
            throw LoadError.cannotOpen(dlerror().map { String(cString: $0) } ?? "unknown error")
        }
        guard let symbol = dlsym(handle, entryPointName) else { throw LoadError.entryPointMissing }
        let entry = unsafeBitCast(symbol, to: Entry.self)
        pending = completion
        let link: AnyObject? = product.map { unsafeBitCast($0, to: AnyObject.self) }
        liveLink = link
        let linkPointer = link.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
        argumentsJSON.withCString { arguments in
            entry(arguments, linkPointer) { failure in
                let reason = failure.map { String(cString: $0) }
                MainActor.assumeIsolated {
                    let finished = DevGateLoader.pending
                    DevGateLoader.pending = nil
                    DevGateLoader.liveLink = nil
                    finished?(reason)
                }
            }
        }
    }
}
