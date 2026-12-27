/// SplitMix64 (Steele, Lea and Flood, 2014; Vigna's reference `splitmix64.c`): a 64-bit generator that is fully
/// determined by its seed, the same on every machine and Swift version. `SystemRandomNumberGenerator` is not seedable,
/// and Swift's standard library promises no stable seeded generator, so the oracle carries its own.
struct SplitMix64: RandomNumberGenerator {
    private(set) var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in `0..<bound`, by rejection, so small bounds carry no modulo bias. Spelled out rather than taken from
    /// the standard library's `next(upperBound:)`, whose algorithm is not promised to stay the same.
    mutating func uniform(below bound: UInt64) -> UInt64 {
        precondition(bound > 0)
        let threshold = (0 &- bound) % bound
        while true {
            let value = next()
            if value >= threshold { return value % bound }
        }
    }
}

/// Which refs of a page the oracle clicks: `size` distinct positions in `0..<population`, drawn by a partial
/// Fisher-Yates shuffle from SplitMix64, returned in ascending order (read order). The generator's seed is the run's
/// seed mixed with the page id, so one `--seed` gives each page its own draw; the same seed, page id and population
/// size give the same positions on every run.
enum RefSampler {
    static func sample(population: Int, size: Int, seed: UInt64, salt: String) -> [Int] {
        guard population > 0, size > 0 else { return [] }
        var generator = SplitMix64(seed: seed ^ fnv1a(salt))
        var positions = Array(0..<population)
        let count = min(size, population)
        for index in 0..<count {
            let other = index + Int(generator.uniform(below: UInt64(population - index)))
            positions.swapAt(index, other)
        }
        return positions.prefix(count).sorted()
    }

    /// 64-bit FNV-1a of the UTF-8 bytes.
    static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    /// A short fingerprint of a list, to compare populations and samples across runs: 16 hex digits of FNV-1a over
    /// the items joined by newlines.
    static func digest(_ items: [String]) -> String {
        let hex = String(fnv1a(items.joined(separator: "\n")), radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }
}
