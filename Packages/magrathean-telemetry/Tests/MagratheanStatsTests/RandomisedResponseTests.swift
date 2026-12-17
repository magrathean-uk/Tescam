import Foundation
import Testing
@testable import MagratheanStats

/// A deterministic generator for tests only; the app always uses the system generator.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("Randomised response")
struct RandomisedResponseTests {
    @Test func keepProbabilityMatchesTheContract() {
        // k = 5, epsilon = 2: p = e^2 / (e^2 + 4) = 0.649, q = 0.088.
        #expect(abs(RandomisedResponse.keepProbability(choices: 5) - 0.6488) < 0.0005)
        #expect(abs(RandomisedResponse.keepProbability(choices: 2, epsilon: log(7)) - 7.0 / 8.0) < 1e-12)
    }

    @Test func answersStayInRangeAndFollowTheDistribution() {
        var generator = SplitMix64(state: 42)
        let runs = 100_000
        var counts = [Int](repeating: 0, count: 5)
        for _ in 0..<runs {
            let answer = RandomisedResponse.noisedAnswer(2, choices: 5, using: &generator)
            #expect((0..<5).contains(answer))
            counts[answer] += 1
        }
        let p = RandomisedResponse.keepProbability(choices: 5)
        let q = (1 - p) / 4
        #expect(abs(Double(counts[2]) / Double(runs) - p) < 0.01)
        for other in [0, 1, 3, 4] {
            #expect(abs(Double(counts[other]) / Double(runs) - q) < 0.01, "answer \(other)")
        }
    }

    @Test func everyAnswerCanBeReported() {
        var generator = SplitMix64(state: 7)
        for k in 2...10 {
            for truth in 0..<k {
                var seen = Set<Int>()
                for _ in 0..<2_000 { seen.insert(RandomisedResponse.noisedAnswer(truth, choices: k, using: &generator)) }
                #expect(seen == Set(0..<k), "k \(k) truth \(truth)")
            }
        }
    }
}
