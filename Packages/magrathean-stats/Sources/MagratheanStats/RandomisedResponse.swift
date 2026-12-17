import Foundation

/// k-ary randomised response (generalised RR), done on the device before an answer is queued.
///
/// For k choices and privacy parameter epsilon, the true answer is kept with probability
/// p = e^epsilon / (e^epsilon + k - 1); otherwise one of the other k - 1 answers is reported, each with
/// q = 1 / (e^epsilon + k - 1). The server de-biases the totals. Randomise once per answer and keep the result:
/// re-randomising the same answer for a resend lets an observer average the noise away.
public nonisolated enum RandomisedResponse {
    /// The contract's epsilon for Unsaid answers: e^2 = 7.39, so p = 0.649 for five choices.
    public static let defaultEpsilon = 2.0

    /// Probability of keeping the true answer.
    public static func keepProbability(choices k: Int, epsilon: Double = defaultEpsilon) -> Double {
        let e = exp(epsilon)
        return e / (e + Double(k - 1))
    }

    /// One noised answer; `truth` and the result are 0-based. Tests pass their own generator; the app always
    /// uses the system generator.
    public static func noisedAnswer<G: RandomNumberGenerator>(
        _ truth: Int,
        choices k: Int,
        epsilon: Double = defaultEpsilon,
        using generator: inout G
    ) -> Int {
        precondition(k >= 2 && (0..<k).contains(truth) && epsilon > 0)
        if Double.random(in: 0..<1, using: &generator) < keepProbability(choices: k, epsilon: epsilon) {
            return truth
        }
        let other = Int.random(in: 0..<(k - 1), using: &generator)
        return other >= truth ? other + 1 : other
    }

    /// Probability of reporting a yes/no truthfully: e^epsilon / (e^epsilon + 1), 0.881 at epsilon 2.
    public static func binaryKeepProbability(epsilon: Double = defaultEpsilon) -> Double {
        let e = exp(epsilon)
        return e / (e + 1)
    }

    /// One noised yes/no (binary randomised response): the truth with `binaryKeepProbability`, else flipped.
    public static func noisedBit<G: RandomNumberGenerator>(
        _ truth: Bool, epsilon: Double = defaultEpsilon, using generator: inout G
    ) -> Bool {
        Double.random(in: 0..<1, using: &generator) < binaryKeepProbability(epsilon: epsilon) ? truth : !truth
    }

    public static func noisedAnswer(_ truth: Int, choices k: Int, epsilon: Double = defaultEpsilon) -> Int {
        var generator = SystemRandomNumberGenerator()
        return noisedAnswer(truth, choices: k, epsilon: epsilon, using: &generator)
    }
}
