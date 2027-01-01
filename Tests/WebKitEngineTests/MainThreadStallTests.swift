import Darwin
import Foundation
import Testing

/// The main-thread stall recorder (`Tests/Shared/MainThreadStalls.swift`): the frame walk's bounds, symbols, that it is
/// inert without `OFFSTAGE_MAIN_STALLS=1`, and, opt-in with `OFFSTAGE_MAIN_STALLS_SELFTEST=1`, that a deliberate block
/// of the main thread is recorded with the test's name and a stack through the test's own frame.
@MainActor
@Suite("Main-thread stall recorder", .registryIsolated, .timeLimit(.hangBackstop))
struct MainThreadStallTests {
    /// A made-up stack: `words` 8-byte words, frame records placed by the test.
    private final class FakeStack {
        let words: UnsafeMutablePointer<UInt>
        let count: Int
        init(words count: Int) {
            self.count = count
            words = .allocate(capacity: count)
            words.initialize(repeating: 0, count: count)
        }
        deinit { words.deallocate() }
        var low: UInt { UInt(bitPattern: words) }
        var high: UInt { low + UInt(count * 8) }
        func address(_ index: Int) -> UInt { low + UInt(index * 8) }
        /// A frame record at `index`: the caller's frame pointer, then the return address.
        func frame(at index: Int, next: UInt, returnAddress: UInt) {
            words[index] = next
            words[index + 1] = returnAddress
        }
    }

    private func walk(_ stack: FakeStack, fp: UInt, capacity: Int = 32) -> [UInt] {
        let buffer = UnsafeMutablePointer<UInt>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        let count = StallRecorder.walk(pc: 0xA0, lr: 0xB0, fp: fp, low: stack.low, high: stack.high, into: buffer, capacity: capacity)
        return Array(UnsafeBufferPointer(start: buffer, count: count))
    }

    @Test("the frame walk reads only frame records inside the stack, strips signatures and the async flag, stops on a loop",
          .runLimit(.minutes(1)))
    func walkStaysInBounds() {
        let stack = FakeStack(words: 32)
        // Three frames climbing the stack; the second return address carries a pointer signature, the second saved frame
        // pointer Swift's async-frame flag (bit 60).
        stack.frame(at: 2, next: stack.address(8), returnAddress: 0x1_0000_1000)
        stack.frame(at: 8, next: stack.address(14) | (1 << 60), returnAddress: 0x002A_0001_0000_2000)
        stack.frame(at: 14, next: 0, returnAddress: 0x1_0000_3000)
        #expect(walk(stack, fp: stack.address(2)) == [0xA0, 0xB0, 0x1_0000_1000, 0x1_0000_2000, 0x1_0000_3000])

        // A chain that leaves the stack, below or above it, ends before the read.
        stack.frame(at: 14, next: stack.high + 64, returnAddress: 0x1_0000_3000)
        #expect(walk(stack, fp: stack.address(2)) == [0xA0, 0xB0, 0x1_0000_1000, 0x1_0000_2000, 0x1_0000_3000])
        #expect(walk(stack, fp: stack.low - 64) == [0xA0, 0xB0])
        #expect(walk(stack, fp: stack.high - 8) == [0xA0, 0xB0], "a record that would end past the top is not read")
        // Misaligned, or a frame pointer that does not climb (a loop), ends it too.
        #expect(walk(stack, fp: stack.address(2) + 3) == [0xA0, 0xB0])
        stack.frame(at: 14, next: stack.address(8), returnAddress: 0x1_0000_3000)
        #expect(walk(stack, fp: stack.address(2)) == [0xA0, 0xB0, 0x1_0000_1000, 0x1_0000_2000, 0x1_0000_3000])
        // The buffer's capacity bounds it.
        #expect(walk(stack, fp: stack.address(2), capacity: 3) == [0xA0, 0xB0, 0x1_0000_1000])
    }

    @Test("symbols come from dladdr, demangled; this package's own frames are marked, and an address in no image is kept",
          .runLimit(.minutes(1)))
    func symbolizes() {
        let probe: @convention(c) () -> Void = { }
        let address = UInt(bitPattern: unsafeBitCast(probe, to: UnsafeRawPointer.self))
        let frame = StallRecorder.symbolize(address, isReturnAddress: false)
        #expect(frame.isOurs, "\(frame)")
        #expect(frame.symbol.contains("MainThreadStallTests.symbolizes"), "\(frame)")
        #expect(StallRecorder.demangle("$sSS5countSivg").contains("String.count"))
        #expect(StallRecorder.demangle("__ZN3WTF10StringImpl7destroyEPS0_").contains("WTF::StringImpl::destroy"))
        let usleepFrame = StallRecorder.symbolize(UInt(bitPattern: unsafeBitCast(usleep as @convention(c) (UInt32) -> Int32,
                                                                                   to: UnsafeRawPointer.self)), isReturnAddress: false)
        #expect(!usleepFrame.isOurs && usleepFrame.symbol == "usleep" && usleepFrame.offset == 0, "\(usleepFrame)")
        // An address in no image (JIT code, or a bad pc) is kept and says so.
        let nowhere = StallRecorder.symbolize(0x10, isReturnAddress: false)
        #expect(nowhere.image == "?" && !nowhere.isOurs && nowhere.symbol == "0x10 (in no image: JIT code, or not code)", "\(nowhere)")

        // What a stall's line says held the main thread: the innermost of our frames in its most common stack, under
        // system frames (usleep here, as a pc); none when that stack has no frame of ours.
        let usleepAddress = UInt(bitPattern: unsafeBitCast(usleep as @convention(c) (UInt32) -> Int32, to: UnsafeRawPointer.self))
        let ours = StallRecorder.Stall(start: 0, end: 1, samples: [[usleepAddress, 0, address + 1], [usleepAddress, 0, address + 1], [0x10, 0]],
                                       stillGoing: false)
        let held = StallRecorder.heldIn(ours)
        #expect(held?.symbol.contains("MainThreadStallTests.symbolizes") == true && held?.count == 2, "\(String(describing: held))")
        let systemOnly = StallRecorder.Stall(start: 0, end: 1, samples: [[usleepAddress, 0]], stillGoing: false)
        #expect(StallRecorder.heldIn(systemOnly) == nil)
        #expect(StallRecorder.heldIn(StallRecorder.Stall(start: 0, end: 1, samples: [], stillGoing: false)) == nil)
    }

    @Test("without OFFSTAGE_MAIN_STALLS the recorder starts nothing", .enabled(if: !MainStalls.isEnabled), .runLimit(.minutes(1)))
    func inertWhenOff() {
        #expect(MainStalls.caseBegan("a case") == nil)
        #expect(MainStalls.recorder == nil)
        #expect(!Self.threadNames().contains("offstage-main-stalls"), "\(Self.threadNames())")
    }

    /// The names of this process's threads.
    private static func threadNames() -> [String] {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return [] }
        defer {
            for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[index]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_t>.size))
        }
        return (0..<Int(count)).compactMap { index in
            guard let thread = pthread_from_mach_thread_np(list[index]) else { return nil }
            var name = [CChar](repeating: 0, count: 64)
            pthread_getname_np(thread, &name, name.count)
            return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    /// Opt-in: blocks the main thread for 1.5 s, which stalls every test running beside it, so it runs alone and only
    /// with `OFFSTAGE_MAIN_STALLS_SELFTEST=1` (which also turns the recorder on).
    @Test("a deliberate 1.5 s block of the main thread is recorded with this test's name and a stack through this test's frame",
          .enabled(if: MainStalls.isSelfTestEnabled), .runsAlone, .runLimit(.minutes(1)))
    func catchesADeliberateBlock() async throws {
        let recorder = try #require(MainStalls.recorder)
        let known = recorder.stalls.count
        let before = StallRecorder.now()
        Self.blockMainThreadOnPurpose(seconds: 1.5)
        let after = StallRecorder.now()
        // The heartbeat runs once the main thread is free; the recorder closes the stall on its next tick.
        var found: (stall: StallRecorder.Stall, number: Int)?
        for _ in 0..<40 where found == nil {
            try await Task.sleep(for: .milliseconds(50))
            let stalls = recorder.stalls
            if let index = stalls.indices.dropFirst(known).first(where: { stalls[$0].end >= before && stalls[$0].start <= after }) {
                found = (stalls[index], index + 1)
            }
        }
        let (stall, number) = try #require(found, "no stall recorded over the deliberate block")
        print(recorder.reportLines(for: stall, number: number).joined(separator: "\n"))

        let seconds = Double(stall.length) / 1e9
        #expect(seconds >= 1.3 && seconds < 2.5, "recorded \(seconds) s for a 1.5 s block")
        let names = recorder.cases(overlapping: stall.start, stall.end).map(\.name)
        #expect(names == ["MainThreadStallTests/catchesADeliberateBlock()"], "the test, alone (.runsAlone): \(names)")
        #expect(stall.samples.count >= 15, "sampled every 50 ms for about 1 s: \(stall.samples.count)")

        let summary = StallRecorder.summarize(stall)
        let stack = try #require(summary.stacks.first)
        #expect(stack.count == stall.samples.count, "one stack throughout the block: \(summary.stacks.map(\.count))")
        let blocker = stack.frames.firstIndex { $0.isOurs && $0.symbol.contains("blockMainThreadOnPurpose") }
        let test = stack.frames.firstIndex { $0.isOurs && $0.symbol.contains("catchesADeliberateBlock") }
        #expect(blocker != nil && test != nil && blocker! < test!, "\(stack.frames.map(\.line))")
        #expect(stack.frames.prefix(blocker ?? 0).contains { $0.symbol == "usleep" }, "\(stack.frames.map(\.line))")
        // The line printed as the stall ended names the blocking function, from the most common stack.
        let held = try #require(StallRecorder.heldIn(stall))
        #expect(held.symbol.contains("blockMainThreadOnPurpose") && held.count == stack.count, "\(held)")
    }

    @inline(never)
    private static func blockMainThreadOnPurpose(seconds: Double) {
        usleep(UInt32(seconds * 1_000_000))
    }
}
