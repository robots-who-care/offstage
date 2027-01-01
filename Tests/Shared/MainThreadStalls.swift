import Darwin
import Dispatch
import Foundation
import Synchronization

// One source file, linked into WebKitEngineTests, ClipboardTests and SPIGuardTests (symlinks to Tests/Shared), the targets
// that link RegistryIsolation.swift, whose trait reports every test case's start and end here.

/// An opt-in recorder of main-thread stalls in a test process (`OFFSTAGE_MAIN_STALLS=1`; docs/architecture.md, "Main-thread
/// stalls").
///
/// Every test in a target's process shares one main thread, and under full-suite load it was seen held for 3.5 to 4.7 s
/// at a time (`MainActorLag`). This finds out by what, from inside the process, with no tool attached to it:
///
/// - A background thread posts a heartbeat block to the main queue every `tick` and notes when it runs. When one has gone
///   unanswered for more than `threshold`, a stall is under way: the recorder notes the test cases running (from
///   `RegistryIsolationTrait`, which reports each case's start and end) and samples the main thread's stack every
///   `sampleEvery` ticks (50 ms) until the heartbeat runs.
/// - A sample suspends the main thread, copies its registers into a buffer allocated up front, walks its frame-pointer
///   chain into another, and resumes it. While the thread is suspended nothing allocates, takes a lock, makes a generic
///   call or symbolizes (the main thread may hold the malloc or dyld lock), and every frame record is checked against the
///   main thread's stack bounds before it is read. Symbols come afterward, through `dladdr`, with Swift and C++ names
///   demangled.
/// - A stall is printed as one `main-stall:` line when it ends, naming the innermost of our own frames in its most common
///   stack (`heldIn`), and at exit every stall is printed again with the test cases that overlapped it and its most
///   frequent frames (`main-stall report` lines).
///
/// Without the variable nothing starts: no thread, no heartbeat, no exit handler; `caseBegan` returns nil at once.
enum MainStalls {
    /// Whether the recorder runs in this process. Also on for the recorder's own opt-in test.
    static let isEnabled: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["OFFSTAGE_MAIN_STALLS"] == "1" || environment["OFFSTAGE_MAIN_STALLS_SELFTEST"] == "1"
    }()

    /// Whether the recorder's own test, which blocks the main thread on purpose, runs.
    static let isSelfTestEnabled = ProcessInfo.processInfo.environment["OFFSTAGE_MAIN_STALLS_SELFTEST"] == "1"

    /// The recorder, started by the first test case that begins; nil when the recorder is off.
    static let recorder: StallRecorder? = isEnabled ? StallRecorder.start() : nil

    /// Notes that a test case started running (it holds the registry lock). Returns the token to end it with, or nil
    /// when the recorder is off. `name` is evaluated only when the recorder is on.
    static func caseBegan(_ name: @autoclosure () -> String) -> Int? {
        guard isEnabled, let recorder else { return nil }
        return recorder.caseBegan(name())
    }

    static func caseEnded(_ token: Int?) {
        guard let token, let recorder else { return }
        recorder.caseEnded(token)
    }
}

/// The heartbeat, the sampler and the record. See `MainStalls`.
///
/// `@unchecked Sendable`: the frame and register buffers are touched only by the sampler thread (its warm-up included);
/// everything else is immutable, a `Mutex` or an `Atomic`.
final class StallRecorder: @unchecked Sendable {
    /// How often the heartbeat is posted and checked.
    static let tick: Duration = .milliseconds(25)
    /// How long the main thread may leave the heartbeat unanswered before it counts as a stall.
    static let threshold: Duration = .milliseconds(500)
    /// How often a stall's stack is sampled (every second tick).
    static let sampleEvery = 2
    /// The most frames one sample keeps.
    static let maxFrames = 192

    struct Case: Sendable {
        let name: String
        let began: UInt64
        var ended: UInt64?
    }

    struct Stall: Sendable {
        /// When the unanswered heartbeat was posted, and when it ran (process clock, nanoseconds).
        let start: UInt64
        let end: UInt64
        /// Return addresses, innermost first: the pc, the link register, then the frame chain.
        let samples: [[UInt]]
        let stillGoing: Bool
        var length: UInt64 { end - start }
    }

    private struct Record {
        var cases: [Case] = []
        var stalls: [Stall] = []
    }

    // The main thread, read once.
    private let mainPort: mach_port_t
    private let stackLow: UInt
    private let stackHigh: UInt
    /// The process's start on `now()`'s clock, so times print relative to it.
    let processStart: UInt64

    /// Written only by the sampler thread, also while the main thread is suspended: the frames of a sample, and the
    /// registers `thread_get_state` copies (the same memory as `stateWords`).
    private let frameBuffer: UnsafeMutablePointer<UInt>
    private let stateBuffer: UnsafeMutablePointer<ThreadState>
    private let stateWords: UnsafeMutablePointer<natural_t>

    private let record = Mutex(Record())
    /// The heartbeat last answered: its sequence number and when the main thread ran it.
    private let answeredSequence = Atomic<UInt64>(0)
    private let answeredAt = Atomic<UInt64>(0)
    private let stopping = Atomic<Bool>(false)

    private init?() {
        // pthread_main_thread_np is in libpthread but not in the Swift overlay.
        typealias MainThread = @convention(c) () -> pthread_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "pthread_main_thread_np") else { return nil }
        let main = unsafeBitCast(symbol, to: MainThread.self)()
        mainPort = pthread_mach_thread_np(main)
        let top = UInt(bitPattern: pthread_get_stackaddr_np(main))
        stackHigh = top
        stackLow = top - UInt(pthread_get_stacksize_np(main))
        frameBuffer = .allocate(capacity: Self.maxFrames)
        frameBuffer.initialize(repeating: 0, count: Self.maxFrames)
        stateBuffer = .allocate(capacity: 1)
        stateBuffer.initialize(to: ThreadState())
        stateWords = UnsafeMutableRawPointer(stateBuffer).assumingMemoryBound(to: natural_t.self)
        processStart = Self.processStartOnClock()
    }

    static func start() -> StallRecorder? {
        guard let recorder = StallRecorder() else {
            print("main-stall recorder not started: pthread_main_thread_np not found")
            fflush(stdout)
            return nil
        }
        // The warm-up runs on the sampler thread itself, before its first heartbeat, so that nothing a sample touches is
        // set up for the first time on that thread while the main thread is suspended.
        let thread = Thread {
            recorder.warmUp()
            recorder.watch()
        }
        thread.name = "offstage-main-stalls"
        thread.qualityOfService = .userInteractive
        thread.stackSize = 1 << 20
        thread.start()
        atexit { MainStalls.recorder?.printReport() }
        print("main-stall recorder on: heartbeat every \(Self.milliseconds(Self.tick)) ms, stalls over "
            + "\(Self.milliseconds(Self.threshold)) ms sampled every \(Self.milliseconds(Self.tick) * Self.sampleEvery) ms; "
            + "main thread stack \(String(format: "0x%lx-0x%lx", recorder.stackLow, recorder.stackHigh))")
        fflush(stdout)
        return recorder
    }

    // MARK: Test cases

    func caseBegan(_ name: String) -> Int {
        let now = Self.now()
        return record.withLock { record in
            record.cases.append(Case(name: name, began: now))
            return record.cases.count - 1
        }
    }

    func caseEnded(_ token: Int) {
        let now = Self.now()
        record.withLock { record in
            guard record.cases.indices.contains(token) else { return }
            record.cases[token].ended = now
        }
    }

    /// The cases that ran at some point during `start...end`.
    func cases(overlapping start: UInt64, _ end: UInt64) -> [Case] {
        record.withLock { $0.cases }.filter { $0.began <= end && ($0.ended ?? .max) >= start }
    }

    /// The stalls recorded so far.
    var stalls: [Stall] { record.withLock { $0.stalls } }

    // MARK: The heartbeat and the sampler (the recorder's own thread)

    private func watch() {
        let tickNanoseconds = UInt64(Self.milliseconds(Self.tick)) * 1_000_000
        let thresholdNanoseconds = UInt64(Self.milliseconds(Self.threshold)) * 1_000_000
        var sequence: UInt64 = 0
        var postedAt: UInt64 = 0
        var samples: [[UInt]] = []
        var ticksStalled = 0
        while !stopping.load(ordering: .relaxed) {
            let now = Self.now()
            if sequence > 0, answeredSequence.load(ordering: .acquiring) != sequence {
                // The heartbeat is still waiting for the main thread.
                if now - postedAt > thresholdNanoseconds {
                    if ticksStalled % Self.sampleEvery == 0, let sample = sampleMainThread() { samples.append(sample) }
                    ticksStalled += 1
                }
            } else {
                if ticksStalled > 0 {
                    let answered = answeredAt.load(ordering: .acquiring)
                    finish(Stall(start: postedAt, end: max(answered, postedAt), samples: samples, stillGoing: false))
                    samples = []
                    ticksStalled = 0
                }
                sequence += 1
                postedAt = Self.now()
                let posted = sequence
                DispatchQueue.main.async { [self] in
                    answeredAt.store(Self.now(), ordering: .relaxed)
                    answeredSequence.store(posted, ordering: .releasing)
                }
            }
            var pause = timespec(tv_sec: 0, tv_nsec: Int(tickNanoseconds))
            nanosleep(&pause, nil)
        }
        if ticksStalled > 0 { finish(Stall(start: postedAt, end: Self.now(), samples: samples, stillGoing: true)) }
    }

    private func finish(_ stall: Stall) {
        record.withLock { $0.stalls.append(stall) }
        guard !stall.stillGoing else { return }
        let names = cases(overlapping: stall.start, stall.end).map(\.name)
        let held = Self.heldIn(stall).map { "; held in \($0.symbol) (\($0.count) of \(stall.samples.count) samples)" } ?? ""
        print("main-stall: \(seconds(stall.length)) at \(offset(stall.start)), \(stall.samples.count) samples\(held); tests: "
            + (names.isEmpty ? "none" : names.joined(separator: ", ")))
        fflush(stdout)
    }

    /// What held the main thread, for the line printed as a stall ends: the innermost of this package's own frames (a test's
    /// or the product's code) in the stall's most common stack, the process's `main` aside, and how many samples had that
    /// stack. Nil with no samples, or when the most common stack has none of our frames (the main queue draining system
    /// work). Runs on the recorder's thread, after the samples were taken, so symbolizing is safe.
    static func heldIn(_ stall: Stall) -> (symbol: String, count: Int)? {
        guard !stall.samples.isEmpty, let stack = summarize(stall).stacks.first,
              let frame = stack.frames.first(where: { $0.isOurs && $0.symbol != "main" }) else { return nil }
        let symbol = frame.symbol.count > 160 ? String(frame.symbol.prefix(157)) + "..." : frame.symbol
        return (symbol, stack.count)
    }

    /// One sample of the main thread's stack: suspends it, copies its registers, walks its frame chain into
    /// `frameBuffer`, resumes it, and only then copies the frames into an array.
    ///
    /// No `thread_abort_safely`: `thread_get_state` on a suspended thread returns the user registers saved when it last
    /// left user code (for a thread in a system call, the call's own frame, `read` with its callers), which is a
    /// consistent state to walk; aborting would interrupt the main thread's kernel call, which can cut a sleep or a
    /// wait short, and so change what is being measured. That is only needed before `thread_set_state`.
    private func sampleMainThread() -> [UInt]? {
        // Everything the suspended section needs, read beforehand.
        let port = mainPort, low = stackLow, high = stackHigh, buffer = frameBuffer, capacity = Self.maxFrames
        let state = stateBuffer, words = stateWords
        guard thread_suspend(port) == KERN_SUCCESS else { return nil }
        // ---- The main thread is suspended: no allocation, no locks, no generic calls, no symbols until thread_resume. ----
        let result = Self.readState(of: port, into: words)
        var count = 0
        if result == KERN_SUCCESS {
            let registers = Self.registers(of: state.pointee)
            count = Self.walk(pc: registers.pc, lr: registers.lr, fp: registers.fp, low: low, high: high,
                              into: buffer, capacity: capacity)
        }
        thread_resume(port)
        // ---- Resumed. ----
        guard result == KERN_SUCCESS, count > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: buffer, count: count))
    }

    /// Runs every step of a sample once without suspending anything (the main thread's registers, read while it runs,
    /// and a walk of a made-up chain), so nothing a sample touches is bound or set up for the first time while the main
    /// thread is suspended: a first use can take a lock (type metadata, a lazy global) that the main thread might hold.
    /// Called on the sampler thread, so whatever a sample sets up once per thread is set up here too.
    private func warmUp() {
        _ = Self.readState(of: mainPort, into: stateWords)
        _ = Self.registers(of: stateBuffer.pointee)
        let chain = UnsafeMutablePointer<UInt>.allocate(capacity: 8)
        defer { chain.deallocate() }
        chain.initialize(repeating: 0, count: 8)
        let base = UInt(bitPattern: chain)
        chain[0] = base + 4 * 8
        chain[1] = 0x1000
        chain[5] = 0x2000
        _ = Self.walk(pc: 0x10, lr: 0x20, fp: base, low: base, high: base + 8 * 8, into: frameBuffer, capacity: Self.maxFrames)
        frameBuffer.update(repeating: 0, count: Self.maxFrames)
    }

    /// `thread_get_state` for the register flavor of this architecture, into `words` (a `ThreadState`'s memory). No
    /// allocation and no lock: a Mach call.
    private static func readState(of port: mach_port_t, into words: UnsafeMutablePointer<natural_t>) -> kern_return_t {
        var count = threadStateCount
        return thread_get_state(port, threadStateFlavor, words, &count)
    }

    // MARK: The walk (runs while the main thread is suspended)

    /// What a user-space address can be: the top bits of a saved frame pointer or return address can hold a pointer
    /// signature (arm64e code in the shared cache) or Swift's async-frame flag (bit 60), neither part of the address.
    static var addressMask: UInt { 0x0000_7FFF_FFFF_FFFF }

    /// Writes `pc`, `lr` and the return addresses of the frame-pointer chain from `fp` into `buffer`, innermost first,
    /// and returns how many it wrote. A frame record is read only when it lies wholly inside `low..<high`, is 8-byte
    /// aligned and sits above the one before it (the stack grows down), so a corrupt or foreign chain ends the walk
    /// rather than a read. Touches nothing but its arguments: it runs while the main thread is suspended.
    static func walk(pc: UInt, lr: UInt, fp: UInt, low: UInt, high: UInt,
                     into buffer: UnsafeMutablePointer<UInt>, capacity: Int) -> Int {
        guard capacity >= 2 else { return 0 }
        buffer[0] = pc & addressMask
        buffer[1] = lr & addressMask
        var count = 2
        var frame = fp & addressMask
        while count < capacity, frame >= low, frame <= high &- 16, frame & 7 == 0 {
            guard let record = UnsafePointer<UInt>(bitPattern: frame) else { break }
            let next = record[0] & addressMask
            let returnAddress = record[1] & addressMask
            if returnAddress == 0 { break }
            buffer[count] = returnAddress
            count += 1
            if next <= frame { break }
            frame = next
        }
        return count
    }

    #if arch(arm64)
    typealias ThreadState = arm_thread_state64_t
    static var threadStateFlavor: thread_state_flavor_t { thread_state_flavor_t(ARM_THREAD_STATE64) }
    static func registers(of state: ThreadState) -> (pc: UInt, lr: UInt, fp: UInt) {
        (UInt(state.__pc), UInt(state.__lr), UInt(state.__fp))
    }
    #elseif arch(x86_64)
    // Never compiled or run here: macOS 27 runs on Apple silicon only, so this serves an x86_64 build under Rosetta at
    // most. The frame record has the same layout (saved frame pointer, then return address), so the walk is shared.
    typealias ThreadState = x86_thread_state64_t
    static var threadStateFlavor: thread_state_flavor_t { thread_state_flavor_t(x86_THREAD_STATE64) }
    static func registers(of state: ThreadState) -> (pc: UInt, lr: UInt, fp: UInt) {
        // No link register: the return address of a frameless function is at the stack pointer, which the walk does not
        // read, so the slot repeats the pc.
        (UInt(state.__rip), UInt(state.__rip), UInt(state.__rbp))
    }
    #endif

    static var threadStateCount: mach_msg_type_number_t {
        mach_msg_type_number_t(MemoryLayout<ThreadState>.size / MemoryLayout<natural_t>.size)
    }

    // MARK: Clock

    /// Nanoseconds on a clock that keeps running while the machine sleeps.
    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    /// The process's start time on `now()`'s clock: its start in wall time, moved by how far wall time is past it now.
    private static func processStartOnClock() -> UInt64 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let mono = now()
        guard proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size) == size else { return mono }
        var wall = timespec()
        clock_gettime(CLOCK_REALTIME, &wall)
        let wallNanoseconds = UInt64(wall.tv_sec) * 1_000_000_000 + UInt64(wall.tv_nsec)
        let startNanoseconds = info.pbi_start_tvsec * 1_000_000_000 + info.pbi_start_tvusec * 1_000
        guard wallNanoseconds > startNanoseconds, mono > wallNanoseconds - startNanoseconds else { return mono }
        return mono - (wallNanoseconds - startNanoseconds)
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    func seconds(_ nanoseconds: UInt64) -> String { String(format: "%.2f s", Double(nanoseconds) / 1e9) }

    func offset(_ instant: UInt64) -> String {
        String(format: "%.2f s", Double(Int64(bitPattern: instant &- processStart)) / 1e9)
    }

    // MARK: The report (at exit)

    /// One symbolized address.
    struct Frame: Hashable {
        let image: String
        let symbol: String
        let offset: UInt
        /// The image is one of this package's (built under its build directory).
        let isOurs: Bool

        /// Identifies the function, not the place in it.
        var function: String { "\(image)`\(symbol)" }
        var line: String { "\(isOurs ? "*" : " ") \(image) \(symbol) + \(String(offset, radix: 16).uppercased().prefixed)" }
    }

    /// Symbolizes `address`. `isReturnAddress` looks one byte back, into the call instruction, so a call that is the last
    /// instruction of its function is not charged to the next one.
    static func symbolize(_ address: UInt, isReturnAddress: Bool) -> Frame {
        let lookup = isReturnAddress && address > 0 ? address - 1 : address
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: lookup), dladdr(pointer, &info) != 0 else {
            // In no loaded image: JIT code (JavaScriptCore's runs on the main thread), or not code at all. Kept, not
            // dropped, so a sample in JIT code still counts.
            return Frame(image: "?", symbol: String(format: "0x%lx (in no image: JIT code, or not code)", address), offset: 0,
                         isOurs: false)
        }
        let path = info.dli_fname.map { String(cString: $0) } ?? "?"
        let image = (path as NSString).lastPathComponent
        let isOurs = path.contains("/build/swiftpm/")
        guard let name = info.dli_sname, let start = info.dli_saddr else {
            let base = info.dli_fbase.map { UInt(bitPattern: $0) } ?? 0
            return Frame(image: image, symbol: String(format: "0x%lx (image offset)", lookup &- base), offset: 0, isOurs: isOurs)
        }
        return Frame(image: image, symbol: demangle(String(cString: name)), offset: lookup &- UInt(bitPattern: start), isOurs: isOurs)
    }

    private typealias SwiftDemangle = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?,
                                                      UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?
    private typealias CxxDemangle = @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?,
                                                    UnsafeMutablePointer<Int>?, UnsafeMutablePointer<Int32>?) -> UnsafeMutablePointer<CChar>?

    private static let swiftDemangle: SwiftDemangle? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle")
        .map { unsafeBitCast($0, to: SwiftDemangle.self) }
    private static let cxxDemangle: CxxDemangle? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__cxa_demangle")
        .map { unsafeBitCast($0, to: CxxDemangle.self) }

    /// A Swift or C++ symbol's readable name, cut to 240 characters; any other name as it is.
    static func demangle(_ symbol: String) -> String {
        var demangled: String?
        if symbol.hasPrefix("$s") || symbol.hasPrefix("_$s") || symbol.hasPrefix("$S") {
            demangled = symbol.withCString { name in
                swiftDemangle?(name, strlen(name), nil, nil, 0).map { pointer in
                    defer { free(pointer) }
                    return String(cString: pointer)
                }
            }
        } else if symbol.hasPrefix("_Z") || symbol.hasPrefix("__Z") {
            let name = symbol.hasPrefix("__Z") ? String(symbol.dropFirst()) : symbol
            demangled = name.withCString { name in
                var status: Int32 = 0
                return cxxDemangle?(name, nil, nil, &status).map { pointer in
                    defer { free(pointer) }
                    return String(cString: pointer)
                }
            }
        }
        let text = demangled ?? symbol
        return text.count > 240 ? String(text.prefix(237)) + "..." : text
    }

    /// One sample as frames, innermost first. The link register is kept only when it names another function than the pc
    /// and the first frame of the chain: in a function with a frame it is stale or repeats the first return address.
    static func frames(of sample: [UInt]) -> [Frame] {
        guard sample.count >= 2 else { return sample.map { symbolize($0, isReturnAddress: false) } }
        let pc = symbolize(sample[0], isReturnAddress: false)
        let lr = symbolize(sample[1], isReturnAddress: true)
        let chain = sample.dropFirst(2).map { symbolize($0, isReturnAddress: true) }
        var result = [pc]
        if sample[1] != 0, lr.function != pc.function, lr.function != chain.first?.function { result.append(lr) }
        return result + chain
    }

    /// What the report prints about one stall: its most common stacks (by function), each with how many samples it
    /// accounts for, and the functions found in the most samples.
    struct Summary {
        /// `offsets[depth]`: how many of the stack's samples had each offset at that depth, which tells call sites in one
        /// function apart.
        let stacks: [(frames: [Frame], count: Int, offsets: [[UInt: Int]])]
        let functions: [(frame: Frame, count: Int)]
    }

    static func summarize(_ stall: Stall) -> Summary {
        let symbolized = stall.samples.map(frames(of:))
        var stackCounts: [[String]: (frames: [Frame], count: Int, offsets: [[UInt: Int]])] = [:]
        var functionCounts: [String: (frame: Frame, count: Int)] = [:]
        for frames in symbolized {
            let key = frames.prefix(64).map(\.function)
            stackCounts[key, default: (frames, 0, Array(repeating: [:], count: frames.count))].count += 1
            for (depth, frame) in frames.enumerated() where depth < stackCounts[key]!.offsets.count {
                stackCounts[key]!.offsets[depth][frame.offset, default: 0] += 1
            }
            for frame in Set(frames.map(\.function)).compactMap({ name in frames.first { $0.function == name } }) {
                functionCounts[frame.function, default: (frame, 0)].count += 1
            }
        }
        let stacks = stackCounts.values.sorted { $0.count > $1.count }
        // Ties in the order of the most common stack, innermost first.
        let depth = Dictionary((stacks.first?.frames ?? []).enumerated().map { ($0.element.function, $0.offset) }) { first, _ in first }
        let functions = functionCounts.values.sorted {
            $0.count > $1.count || ($0.count == $1.count && depth[$0.frame.function, default: .max] < depth[$1.frame.function, default: .max])
        }
        return Summary(stacks: stacks.map { ($0.frames, $0.count, $0.offsets) }, functions: functions.map { ($0.frame, $0.count) })
    }

    /// The report printed at exit, one line per entry.
    func reportLines() -> [String] {
        let all = stalls
        let module = String(#fileID.prefix { $0 != "/" })
        return ["main-stall report \(module): \(all.count) stall(s) over \(Self.milliseconds(Self.threshold)) ms"]
            + all.enumerated().flatMap { reportLines(for: $0.element, number: $0.offset + 1) }
    }

    /// One stall's part of the report: its length and place, the test cases that overlapped it, its three most common
    /// stacks and the functions in the most samples. Our own frames (this package's images) are starred.
    func reportLines(for stall: Stall, number: Int) -> [String] {
        let prefix = "main-stall report \(number)"
        var lines = ["\(prefix): \(seconds(stall.length)) from \(offset(stall.start)) to \(offset(stall.end))"
            + (stall.stillGoing ? " (still going at exit)" : "") + ", \(stall.samples.count) samples"]
        for testCase in cases(overlapping: stall.start, stall.end) {
            let ended = testCase.ended.map { offset($0) } ?? "not ended"
            lines.append("\(prefix) test: \(testCase.name) (ran \(offset(testCase.began)) to \(ended))")
        }
        guard !stall.samples.isEmpty else { return lines }
        let summary = Self.summarize(stall)
        for (rank, stack) in summary.stacks.prefix(3).enumerated() {
            lines.append("\(prefix) stack \(rank + 1) (\(stack.count) of \(stall.samples.count) samples):")
            for (depth, frame) in stack.frames.prefix(60).enumerated() {
                // Our frames name every place they were seen at, when there was more than one.
                let places = stack.offsets[depth].sorted { $0.value > $1.value }
                let seen = frame.isOurs && places.count > 1
                    ? " (at " + places.map { "0x\(String($0.key, radix: 16).uppercased()) in \($0.value)" }.joined(separator: ", ") + ")" : ""
                lines.append("\(prefix)   #\(depth) \(frame.line)\(seen)")
            }
            if stack.frames.count > 60 { lines.append("\(prefix)   ... \(stack.frames.count - 60) more") }
        }
        // When the samples differ, the functions found in the most of them.
        guard summary.stacks.count > 1 else { return lines }
        lines.append("\(prefix) functions in the most samples:")
        for entry in summary.functions.prefix(30) {
            lines.append("\(prefix)   \(entry.count)/\(stall.samples.count) \(entry.frame.isOurs ? "*" : " ") "
                + "\(entry.frame.image) \(entry.frame.symbol)")
        }
        return lines
    }

    private func printReport() {
        stopping.store(true, ordering: .relaxed)
        let lines = reportLines()
        print(lines.joined(separator: "\n"))
        fflush(stdout)
    }
}

private extension String {
    var prefixed: String { "0x" + self }
}
