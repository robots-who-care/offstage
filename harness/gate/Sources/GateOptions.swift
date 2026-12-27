import Foundation
import WebKit

/// A command line the gate cannot run. The standalone binary prints it and exits 2; inside the
/// app the same text is returned to the caller, so a bad request never ends the app.
struct GateUsageError: Error, CustomStringConvertible {
    let description: String
}

/// Command-line options. Lists are comma-separated. `harness/gate.zsh` builds the same list for
/// the standalone binary and for the in-app run.
struct SpikeOptions {
    /// The product's hosting modes for hidden sessions, the rows of `--product` cells.
    static let productModes = ["hidden", "live"]
    /// The product's input routes, the columns of `--product` cells: the production SPI driver, and the production NSEvent
    /// driver (ofs-5uz.3), which needs the live host window.
    static let productRouteNames = [ProductTrialRunner.spiRoute, ProductTrialRunner.nseventRoute]

    var modes = HostingMode.allCases
    var routes = InputRoute.allCases
    var policyName = "none"
    var forcesActiveApp = false
    var backgroundExtraction = false
    var extended = false
    /// Product cells (ofs-vhe.21): every step through the app's own engine (`ProductTrialRunner`), the modes being the
    /// product's (`productModes`) and the routes `production-spi` or `production-nsevent` (ofs-5uz.3). Inside the app
    /// only: the binary has no product.
    var product = false
    var productModeNames: [String] = []
    var productRoutes: [String] = []
    /// Private symbols the gate's own SPI calls treat as missing, on top of `OFFSTAGE_SPI_DISABLE` (which the app,
    /// started by launchd, does not have): `gate.zsh --target app` passes its `OFFSTAGE_SPI_DISABLE` here and to the
    /// product in the request.
    var spiDisable: [String] = []
    /// Upper bound for the hidden dwell; 0 means no dwell. The dwell ends as soon as
    /// the WebContent process reads "suspended".
    var dwellCapSeconds = 0
    var fixturePath = ""
    var outputPath = ""

    /// Parses the flags (without the program name).
    static func parse(_ arguments: [String]) throws -> SpikeOptions {
        var options = SpikeOptions()
        var modeNames: [String]?
        var routeNames: [String]?
        var iterator = arguments.makeIterator()
        while let flag = iterator.next() {
            switch flag {
            case "--modes": modeNames = list(iterator.next())
            case "--routes": routeNames = list(iterator.next())
            case "--policy": options.policyName = iterator.next() ?? "none"
            case "--force-active-app": options.forcesActiveApp = true
            case "--background-extraction": options.backgroundExtraction = true
            case "--extended": options.extended = true
            case "--product": options.product = true
            case "--spi-disable": options.spiDisable = list(iterator.next())
            case "--dwell-cap-seconds": options.dwellCapSeconds = Int(iterator.next() ?? "") ?? 0
            case "--fixture": options.fixturePath = iterator.next() ?? ""
            case "--out": options.outputPath = iterator.next() ?? ""
            default: throw GateUsageError(description: "unknown option \(flag)")
            }
        }
        if options.fixturePath.isEmpty || options.outputPath.isEmpty {
            throw GateUsageError(description: "--fixture and --out are required")
        }
        if options.product {
            options.productModeNames = modeNames ?? productModes
            if let unknown = options.productModeNames.first(where: { !productModes.contains($0) }) {
                throw GateUsageError(description: "unknown product hosting mode \(unknown); use \(productModes.joined(separator: ", "))")
            }
            options.productRoutes = routeNames ?? [ProductTrialRunner.spiRoute]
            if let unknown = options.productRoutes.first(where: { !productRouteNames.contains($0) }) {
                throw GateUsageError(description: "product cells take the routes \(productRouteNames.joined(separator: ", ")), not \(unknown)")
            }
            if options.productRoutes.contains(ProductTrialRunner.nseventRoute), options.productModeNames.contains("hidden") {
                throw GateUsageError(description: "\(ProductTrialRunner.nseventRoute) needs the live host window: use --modes live")
            }
            return options
        }
        if let modeNames {
            options.modes = try modeNames.map { name in
                guard let mode = HostingMode(rawValue: name) else { throw GateUsageError(description: "unknown hosting mode \(name)") }
                return mode
            }
        }
        if let routeNames {
            options.routes = try routeNames.map { name in
                guard let route = InputRoute(rawValue: name) else { throw GateUsageError(description: "unknown route \(name)") }
                return route
            }
        }
        _ = try options.resolvedSchedulingPolicy()
        return options
    }

    func resolvedSchedulingPolicy() throws -> WKPreferences.InactiveSchedulingPolicy {
        switch policyName {
        case "suspend": return .suspend
        case "throttle": return .throttle
        case "none": return .none
        default: throw GateUsageError(description: "unknown policy \(policyName); use none, throttle or suspend")
        }
    }

    private static func list(_ value: String?) -> [String] {
        (value ?? "").split(separator: ",").map(String.init)
    }
}
