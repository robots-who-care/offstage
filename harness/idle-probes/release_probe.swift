import AppKit
import Darwin
import WebKit

// Which WebKit helper processes does a public release step end? (ofs-3jg.9)
//
//   release_probe --variant views|views+stores|views+stores+wipe --pages-file P [--observe 90]
//
// Loads two corpus pages in two non-persistent stores (like two Claude sessions), then lets go in
// the stated way, using public API only, and prints one JSON line every 5 s with every process
// macOS holds responsible to this probe (pid, name, footprint MB). Never activates, never shows a
// window (the web views have no window), prints an ABORT line and exits 3 if the process owns one.
//
//   views          close the web views, keep the stores referenced.
//   views+stores   close the web views, drop the stores.
//   views+stores+wipe  as above, but remove all website data from each store first.

@_silgen_name("responsibility_get_pid_responsible_for_pid")
func responsiblePid(_ pid: pid_t) -> pid_t

func processName(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    return proc_name(pid, &buffer, 256) > 0 ? String(cString: buffer) : "?"
}

func footprintMB(_ pid: pid_t) -> Double {
    var usage = rusage_info_current()
    let status = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0) }
    }
    return status == 0 ? Double(usage.ri_phys_footprint) / 1_048_576 : 0
}

func group() -> [[String: Any]] {
    let me = getpid()
    var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    return pids.prefix(Int(max(count, 0))).filter { $0 > 0 && $0 != me && responsiblePid($0) == me }.map {
        ["pid": Int($0), "name": processName($0), "mb": (footprintMB($0) * 10).rounded() / 10]
    }
}

func emit(_ label: String, _ started: Date) {
    let line: [String: Any] = ["t": Int(Date().timeIntervalSince(started)), "label": label, "host_mb": footprintMB(getpid()), "processes": group()]
    let data = try! JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    fflush(stdout)
}

@MainActor
final class Probe: NSObject, WKNavigationDelegate {
    var views: [WKWebView?] = []
    var stores: [WKWebsiteDataStore?] = []
    var pending = 0
    var onAllLoaded: (() -> Void)?

    func load(_ urls: [URL]) {
        pending = urls.count
        for url in urls {
            let store = WKWebsiteDataStore.nonPersistent()
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = store
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            view.navigationDelegate = self
            stores.append(store)
            views.append(view)
            view.load(URLRequest(url: url))
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pending -= 1
        if pending == 0 { onAllLoaded?() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { self.webView(webView, didFinish: navigation) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        self.webView(webView, didFinish: navigation)
    }

    func release(variant: String, then done: @escaping () -> Void) {
        let wipe = variant.hasSuffix("+wipe")
        let work = {
            for index in self.views.indices {
                self.views[index]?.stopLoading()
                self.views[index]?.navigationDelegate = nil
                self.views[index] = nil
            }
            self.views.removeAll()
            if variant != "views" { self.stores.removeAll() }
            done()
        }
        guard wipe else { work(); return }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        var remaining = stores.count
        for store in stores {
            store?.removeData(ofTypes: types, modifiedSince: .distantPast) {
                remaining -= 1
                if remaining == 0 { work() }
            }
        }
    }
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    let probe = Probe()
    let variant: String
    let urls: [URL]
    let observeSeconds: Int

    init(variant: String, urls: [URL], observeSeconds: Int) {
        self.variant = variant
        self.urls = urls
        self.observeSeconds = observeSeconds
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let started = Date()
        probe.onAllLoaded = { [self] in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))
                if NSApp.windows.contains(where: \.isVisible) { print("ABORT visible window"); exit(3) }
                emit("loaded", started)
                probe.release(variant: variant) {
                    Task { @MainActor in
                        emit("released", started)
                        for _ in 0..<(self.observeSeconds / 5) {
                            try? await Task.sleep(for: .seconds(5))
                            if NSApp.windows.contains(where: \.isVisible) { print("ABORT visible window"); exit(3) }
                            emit("observe", started)
                        }
                        exit(0)
                    }
                }
            }
        }
        probe.load(urls)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            if probe.pending > 0 { print("ABORT pages did not load"); exit(2) }
        }
    }
}

var variant = "views+stores"
var pagesFile = ""
var observeSeconds = 90
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let flag = arguments.next() {
    switch flag {
    case "--variant": variant = arguments.next() ?? variant
    case "--pages-file": pagesFile = arguments.next() ?? ""
    case "--observe": observeSeconds = Int(arguments.next() ?? "") ?? observeSeconds
    default: print("unknown option \(flag)"); exit(2)
    }
}
guard let data = FileManager.default.contents(atPath: pagesFile),
      let pages = try? JSONDecoder().decode([String].self, from: data), pages.count >= 2 else {
    print("--pages-file must name a JSON array of at least two URLs"); exit(2)
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    let delegate = Delegate(variant: variant, urls: pages.prefix(2).compactMap(URL.init(string:)), observeSeconds: observeSeconds)
    application.delegate = delegate
    application.run()
}
