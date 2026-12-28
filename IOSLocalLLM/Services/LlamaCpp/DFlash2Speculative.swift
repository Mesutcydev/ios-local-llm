import Accelerate
import Foundation

// MARK: - DFlash2 speculative decoding (pure Swift selector & rejection logic)
//
// Matches the upstream MIT llama.cpp DFlash2 selector walk
// (`common_speculative_impl_draft_dflash2::draft`) and Leviathan rejection
// sampling (`common_sampler_sample_and_accept_n_rejection`), kept independent of
// C handles so it can be unit-tested without external model weights.

struct DFlash2Candidate: Equatable, Sendable {
    let token: Int32
    let probability: Float
}

struct DFlash2DraftResult: Equatable, Sendable {
    let tokens: [Int32]
    /// Per-position draft proposal distribution `q`, populated only for
    /// non-greedy sampling (`temperature > 0`).
    let distributions: [[DFlash2Candidate]]?
}

/// Speculative verification layout selected from DFlash2's selector lattice.
/// Both modes fit inside one 8-row Metal `mul_mv_mma` tile: either a single
/// chain (`1 + k <= 8` tokens) or a 2-branch tree (`2 × 4 = 8` tokens).
enum DFlash2VerifyPlan: Equatable, Sendable {
    case chain(DFlash2DraftResult)
    case twoBranch(
        forkDepth: Int,
        branch0: DFlash2DraftResult,
        branch1: DFlash2DraftResult,
        forkSecondaryDistribution: [DFlash2Candidate]?
    )
}

/// Deterministic SplitMix64 PRNG returning values in `[0, 1)`.
/// When initialized with a fixed seed,XORs with `0x85ebca6b` to keep the draft
/// stream decorrelated from the target sampler (mirroring llama.cpp).
struct DFlash2RNG: Sendable {
    private var state: UInt64

    init(seed: UInt32? = nil) {
        if let seed {
            self.state = UInt64(seed ^ 0x85eb_ca6b)
        } else {
            self.state = UInt64.random(in: UInt64.min...UInt64.max)
        }
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    /// Uniform `Double` strictly in `[0, 1)`.
    mutating func nextUnitDouble() -> Double {
        let top53 = nextUInt64() >> 11
        return Double(top53) * (1.0 / 9_007_199_254_740_992.0)
    }

    /// Uniform `Float` strictly in `[0, 1)`.
    mutating func nextUnitFloat() -> Float {
        let value = Float(nextUnitDouble())
        return value >= 1.0 ? value.nextDown : value
    }
}

enum DFlash2Selector {
    /// Walks the packed DFlash2 selector lattice (`h_nextn` rows of width
    /// `embedDim`, where each row holds `topK` token IDs followed by
    /// `topK * topK` pairwise predecessor→successor transition scores).
    static func walkLattice(
        lattice: UnsafePointer<Float>,
        nBlockTokens: Int,
        embedDim: Int,
        topK: Int,
        temperature: Float,
        pMin: Float = 0.0,
        minCumulativeProbability: Float = 0.0,
        topP: Float = 1.0,
        repetitionPenalty: Float = 1.0,
        recentTokenCounts: [Int32: Int] = [:],
        rng: inout DFlash2RNG?
    ) -> DFlash2DraftResult {
        guard nBlockTokens >= 2,
              topK > 0,
              embedDim >= topK * (topK + 1) else {
            return DFlash2DraftResult(tokens: [], distributions: nil)
        }

        let sample = temperature > 0 && rng != nil
        let effectiveTemp: Float = sample ? temperature : 1.0
        guard effectiveTemp.isFinite, effectiveTemp > 0 else {
            return DFlash2DraftResult(tokens: [], distributions: nil)
        }

        let applyRepPenalty = repetitionPenalty.isFinite && repetitionPenalty > 1.0
        let applyTopP = sample && topP.isFinite && topP > 0 && topP < 1.0

        var tokens: [Int32] = []
        tokens.reserveCapacity(nBlockTokens - 1)
        var distributions: [[DFlash2Candidate]]? = sample ? [] : nil
        distributions?.reserveCapacity(nBlockTokens - 1)

        var adjScores = [Float](repeating: 0, count: topK)
        var kept = [Bool](repeating: true, count: topK)
        var preProbs = [Float](repeating: 0, count: topK)
        var probs = [Float](repeating: 0, count: topK)
        var sortedIdx = Array(0..<topK)
        var predecessor = 0
        var cumulativeProb: Float = 1.0
        let needsProbs = pMin > 0 || minCumulativeProbability > 0 || sample

        for pos in 1..<nBlockTokens {
            let row = lattice.advanced(by: pos * embedDim)
            let scores = row.advanced(by: topK + predecessor * topK)

            for k in 0..<topK {
                var s = scores[k]
                if applyRepPenalty {
                    let tok = Int32(row[k])
                    if recentTokenCounts[tok] != nil || tokens.contains(tok) {
                        s = s <= 0 ? s * repetitionPenalty : s / repetitionPenalty
                    }
                }
                adjScores[k] = s
                kept[k] = true
            }

            var bestK = 0
            var bestScore = adjScores[0]
            for k in 1..<topK {
                let s = adjScores[k]
                if s > bestScore || (s == bestScore && row[k] < row[bestK]) {
                    bestScore = s
                    bestK = k
                }
            }

            // Mirror `llama_sampler_chain` order (`penalties -> top_k -> top_p -> temp -> softmax`)
            // on the draft proposal `q`. Keeping `q` aligned with `p` reduces TV(p, q)
            // while Leviathan rejection sampling remains 100% lossless for any `q`.
            if applyTopP {
                for k in 0..<topK { sortedIdx[k] = k }
                sortedIdx.sort { a, b in
                    if adjScores[a] != adjScores[b] { return adjScores[a] > adjScores[b] }
                    return row[a] < row[b]
                }
                var preSum: Float = 0
                for idx in 0..<topK {
                    let k = sortedIdx[idx]
                    let v = exp(adjScores[k] - bestScore)
                    if v.isFinite && v > 0 {
                        preProbs[idx] = v
                        preSum += v
                    } else {
                        preProbs[idx] = 0
                    }
                }
                if preSum > 0 && preSum.isFinite {
                    let invPre = 1.0 / preSum
                    var cumSum: Float = 0
                    var keepPrefix = topK
                    for idx in 0..<topK {
                        cumSum += preProbs[idx] * invPre
                        if cumSum >= topP {
                            keepPrefix = idx + 1
                            break
                        }
                    }
                    if keepPrefix < topK {
                        for idx in keepPrefix..<topK {
                            kept[sortedIdx[idx]] = false
                        }
                    }
                }
            }

            if needsProbs {
                var sum: Float = 0
                for k in 0..<topK {
                    guard kept[k] else {
                        probs[k] = 0
                        continue
                    }
                    let v = exp((adjScores[k] - bestScore) / effectiveTemp)
                    if v.isFinite && v > 0 {
                        probs[k] = v
                        sum += v
                    } else {
                        probs[k] = 0
                    }
                }
                guard sum > 0, sum.isFinite else { break }
                let invSum = 1.0 / sum
                for k in 0..<topK where probs[k] > 0 {
                    probs[k] *= invSum
                }
            }

            var chosenK = bestK
            if sample {
                // `ggml_top_k` leaves candidates unordered; sort by token ID so
                // a fixed seed always walks candidates in the same order.
                for k in 0..<topK { sortedIdx[k] = k }
                sortedIdx.sort { row[$0] < row[$1] }

                var u = rng!.nextUnitDouble()
                for k in sortedIdx where probs[k] > 0 {
                    u -= Double(probs[k])
                    if u < 0 {
                        chosenK = k
                        break
                    }
                }
            }

            let stepProb = needsProbs ? probs[chosenK] : 1.0
            if pMin > 0 && stepProb < pMin {
                break
            }
            if minCumulativeProbability > 0 {
                let nextCum = cumulativeProb * stepProb
                if nextCum < minCumulativeProbability {
                    break
                }
                cumulativeProb = nextCum
            }

            if sample {
                var dist: [DFlash2Candidate] = []
                dist.reserveCapacity(topK)
                for k in 0..<topK where probs[k] > 0 {
                    dist.append(DFlash2Candidate(token: Int32(row[k]), probability: probs[k]))
                }
                distributions?.append(dist)
            }

            predecessor = chosenK
            tokens.append(Int32(row[predecessor]))
        }

        return DFlash2DraftResult(tokens: tokens, distributions: distributions)
    }

    /// Plans either a single linear chain (up to `maxDraftTokens`) or a
    /// 2-branch tree (depth 3, `2 × 4 = 8` rows) by comparing expected
    /// accepted tokens across the DFlash2 selector lattice.
    ///
    /// `.twoBranch` (`2 × 4`) applies only to greedy decoding (`temperature <= 0`),
    /// where covering `{top1, top2}` raises argmax hit rate. Sampled Leviathan
    /// rejection decoding (`temperature > 0`) keeps the full chain (up to
    /// `maxDraftTokens`) because acceptance depends on `1 - TV(p, q_1)` rather
    /// than `q_1` entropy.
    static func planVerification(
        lattice: UnsafePointer<Float>,
        nBlockTokens: Int,
        embedDim: Int,
        topK: Int,
        temperature: Float,
        pMin: Float = 0.0,
        minCumulativeProbability: Float = 0.0,
        maxDraftTokens: Int? = nil,
        allowTwoBranch: Bool = false,
        topP: Float = 1.0,
        repetitionPenalty: Float = 1.0,
        recentTokenCounts: [Int32: Int] = [:],
        rng: inout DFlash2RNG?
    ) -> DFlash2VerifyPlan {
        let effectiveBlock = maxDraftTokens.map { min(nBlockTokens, max(1, $0 + 1)) } ?? nBlockTokens
        guard effectiveBlock >= 2,
              topK > 0,
              embedDim >= topK * (topK + 1) else {
            return .chain(DFlash2DraftResult(tokens: [], distributions: nil))
        }

        let sample = temperature > 0 && rng != nil
        let effectiveTemp: Float = sample ? temperature : 1.0
        guard effectiveTemp.isFinite, effectiveTemp > 0 else {
            return .chain(DFlash2DraftResult(tokens: [], distributions: nil))
        }

        guard allowTwoBranch,
              effectiveBlock >= 4,
              topK >= 2,
              (!sample || temperature <= GGUFLoadPolicy.dflashSampledTwoBranchMaxTemperature) else {
            return .chain(walkLattice(
                lattice: lattice,
                nBlockTokens: effectiveBlock,
                embedDim: embedDim,
                topK: topK,
                temperature: temperature,
                pMin: pMin,
                minCumulativeProbability: minCumulativeProbability,
                topP: topP,
                repetitionPenalty: repetitionPenalty,
                recentTokenCounts: recentTokenCounts,
                rng: &rng
            ))
        }

        let applyRepPenalty = repetitionPenalty.isFinite && repetitionPenalty > 1.0
        let applyTopP = sample && topP.isFinite && topP > 0 && topP < 1.0

        func rowPtr(_ pos: Int) -> UnsafePointer<Float> {
            lattice.advanced(by: pos * embedDim)
        }

        func softmaxRow(pos: Int, pred: Int, extraPenalized: [Int32] = []) -> [Float]? {
            let row = rowPtr(pos)
            let scores = row.advanced(by: topK + pred * topK)
            var adjScores = [Float](repeating: 0, count: topK)
            var kept = [Bool](repeating: true, count: topK)
            for k in 0..<topK {
                var s = scores[k]
                if applyRepPenalty {
                    let tok = Int32(row[k])
                    if recentTokenCounts[tok] != nil || extraPenalized.contains(tok) {
                        s = s <= 0 ? s * repetitionPenalty : s / repetitionPenalty
                    }
                }
                adjScores[k] = s
            }
            var best = adjScores[0]
            for k in 1..<topK where adjScores[k] > best { best = adjScores[k] }
            if applyTopP {
                var sortedIdx = Array(0..<topK)
                sortedIdx.sort { a, b in
                    if adjScores[a] != adjScores[b] { return adjScores[a] > adjScores[b] }
                    return row[a] < row[b]
                }
                var preProbs = [Float](repeating: 0, count: topK)
                var preSum: Float = 0
                for idx in 0..<topK {
                    let k = sortedIdx[idx]
                    let v = exp(adjScores[k] - best)
                    if v.isFinite && v > 0 {
                        preProbs[idx] = v
                        preSum += v
                    }
                }
                if preSum > 0 && preSum.isFinite {
                    let invPre = 1.0 / preSum
                    var cumSum: Float = 0
                    var keepPrefix = topK
                    for idx in 0..<topK {
                        cumSum += preProbs[idx] * invPre
                        if cumSum >= topP {
                            keepPrefix = idx + 1
                            break
                        }
                    }
                    if keepPrefix < topK {
                        for idx in keepPrefix..<topK {
                            kept[sortedIdx[idx]] = false
                        }
                    }
                }
            }
            var probs = [Float](repeating: 0, count: topK)
            var sum: Float = 0
            for k in 0..<topK where kept[k] {
                let v = exp((adjScores[k] - best) / effectiveTemp)
                if v.isFinite && v > 0 {
                    probs[k] = v
                    sum += v
                }
            }
            guard sum > 0, sum.isFinite else { return nil }
            let inv = 1.0 / sum
            for k in 0..<topK where probs[k] > 0 { probs[k] *= inv }
            return probs
        }

        func topTwoDistinct(pos: Int, probs: [Float]) -> (first: Int, second: Int?) {
            let row = rowPtr(pos)
            var best = 0
            for k in 1..<topK where probs[k] > probs[best] { best = k }
            let bestTok = Int32(row[best])
            var second: Int?
            for k in 0..<topK where k != best && Int32(row[k]) != bestTok {
                if let s = second {
                    if probs[k] > probs[s] { second = k }
                } else {
                    second = k
                }
            }
            return (best, second)
        }

        func bestContinuationProb(pos: Int, pred: Int) -> (idx: Int, prob: Float)? {
            guard pos < effectiveBlock, let p = softmaxRow(pos: pos, pred: pred) else { return nil }
            var best = 0
            for k in 1..<topK where p[k] > p[best] { best = k }
            return (best, p[best])
        }

        func evFrom(pos: Int, pred: Int, depthLeft: Int) -> Float {
            guard depthLeft > 0, let step = bestContinuationProb(pos: pos, pred: pred) else { return 0 }
            return step.prob * (1.0 + evFrom(pos: pos + 1, pred: step.idx, depthLeft: depthLeft - 1))
        }

        // 1. Expected accepted drafts for the single argmax chain.
        let chainDepth = effectiveBlock - 1
        let evChain = evFrom(pos: 1, pred: 0, depthLeft: chainDepth)

        // 2. Depth-1 fork (forkDepth = 0): split at pos 1, length 3 each.
        var evFork0: Float = 0
        if let p1 = softmaxRow(pos: 1, pred: 0) {
            let pair = topTwoDistinct(pos: 1, probs: p1)
            if let s = pair.second {
                let b0 = p1[pair.first] * (1.0 + evFrom(pos: 2, pred: pair.first, depthLeft: 2))
                let b1 = p1[s] * (1.0 + evFrom(pos: 2, pred: s, depthLeft: 2))
                evFork0 = b0 + b1
            }
        }

        // 3. Depth-2 fork (forkDepth = 1): shared pos 1 top-1, split at pos 2, length 3 each.
        var evFork1: Float = 0
        if let p1 = softmaxRow(pos: 1, pred: 0) {
            let top1 = topTwoDistinct(pos: 1, probs: p1).first
            if let p2 = softmaxRow(pos: 2, pred: top1) {
                let pair = topTwoDistinct(pos: 2, probs: p2)
                if let s = pair.second {
                    let b0 = p2[pair.first] * (1.0 + evFrom(pos: 3, pred: pair.first, depthLeft: 1))
                    let b1 = p2[s] * (1.0 + evFrom(pos: 3, pred: s, depthLeft: 1))
                    evFork1 = p1[top1] * (1.0 + b0 + b1)
                }
            }
        }

        let bestForkDepth: Int
        let bestForkEV: Float
        if evFork1 >= evFork0 {
            bestForkDepth = 1
            bestForkEV = evFork1
        } else {
            bestForkDepth = 0
            bestForkEV = evFork0
        }

        let forkMargin: Float = sample ? 0.15 : 0.05
        guard bestForkEV > evChain + forkMargin else {
            return .chain(walkLattice(
                lattice: lattice,
                nBlockTokens: effectiveBlock,
                embedDim: embedDim,
                topK: topK,
                temperature: temperature,
                pMin: pMin,
                minCumulativeProbability: minCumulativeProbability,
                topP: topP,
                repetitionPenalty: repetitionPenalty,
                recentTokenCounts: recentTokenCounts,
                rng: &rng
            ))
        }

        func fallbackChain() -> DFlash2VerifyPlan {
            .chain(walkLattice(
                lattice: lattice,
                nBlockTokens: effectiveBlock,
                embedDim: embedDim,
                topK: topK,
                temperature: temperature,
                pMin: pMin,
                topP: topP,
                repetitionPenalty: repetitionPenalty,
                recentTokenCounts: recentTokenCounts,
                rng: &rng
            ))
        }

        func sampleIndex(pos: Int, probs: [Float], excludingToken: Int32? = nil, rng: inout DFlash2RNG) -> (idx: Int, dist: [DFlash2Candidate])? {
            let row = rowPtr(pos)
            var weights = probs
            var sum: Float = 0
            if let excluded = excludingToken {
                for k in 0..<topK {
                    if Int32(row[k]) == excluded {
                        weights[k] = 0
                    } else {
                        sum += weights[k]
                    }
                }
                guard sum > 1e-6, sum.isFinite else { return nil }
                let inv = 1.0 / sum
                for k in 0..<topK where weights[k] > 0 { weights[k] *= inv }
            }
            var sortedIdx = Array(0..<topK)
            sortedIdx.sort { row[$0] < row[$1] }
            guard let fallbackChosen = sortedIdx.first(where: { weights[$0] > 0 }) else { return nil }
            var u = rng.nextUnitDouble()
            var chosen = fallbackChosen
            for k in sortedIdx where weights[k] > 0 {
                u -= Double(weights[k])
                if u < 0 {
                    chosen = k
                    break
                }
            }
            var dist: [DFlash2Candidate] = []
            dist.reserveCapacity(topK)
            for k in 0..<topK where weights[k] > 0 {
                dist.append(DFlash2Candidate(token: Int32(row[k]), probability: weights[k]))
            }
            return (chosen, dist)
        }

        func pickIndex(pos: Int, pred: Int, extraPenalized: [Int32] = [], rng: inout DFlash2RNG?) -> (idx: Int, token: Int32, dist: [DFlash2Candidate]?)? {
            guard let probs = softmaxRow(pos: pos, pred: pred, extraPenalized: extraPenalized) else { return nil }
            let row = rowPtr(pos)
            if sample {
                guard let picked = sampleIndex(pos: pos, probs: probs, rng: &rng!) else { return nil }
                return (picked.idx, Int32(row[picked.idx]), picked.dist)
            }
            var best = 0
            for k in 1..<topK where probs[k] > probs[best] { best = k }
            return (best, Int32(row[best]), nil)
        }

        var b0Tokens: [Int32] = []
        var b1Tokens: [Int32] = []
        var b0Dists: [[DFlash2Candidate]]? = sample ? [] : nil
        var b1Dists: [[DFlash2Candidate]]? = sample ? [] : nil
        var forkSecondaryDist: [DFlash2Candidate]? = nil

        var pred0 = 0
        var pred1 = 0
        for step in 0..<3 {
            let pos = step + 1
            if step < bestForkDepth {
                guard let picked = pickIndex(pos: pos, pred: pred0, extraPenalized: b0Tokens, rng: &rng) else {
                    return fallbackChain()
                }
                pred0 = picked.idx
                pred1 = picked.idx
                b0Tokens.append(picked.token)
                b1Tokens.append(picked.token)
                if let d = picked.dist {
                    b0Dists?.append(d)
                    b1Dists?.append(d)
                }
            } else if step == bestForkDepth {
                guard let probs = softmaxRow(pos: pos, pred: pred0, extraPenalized: b0Tokens) else {
                    return fallbackChain()
                }
                let row = rowPtr(pos)
                if sample {
                    guard let firstPick = sampleIndex(pos: pos, probs: probs, rng: &rng!),
                          let secondPick = sampleIndex(
                              pos: pos,
                              probs: probs,
                              excludingToken: Int32(row[firstPick.idx]),
                              rng: &rng!
                          ) else {
                        return fallbackChain()
                    }
                    pred0 = firstPick.idx
                    pred1 = secondPick.idx
                    b0Tokens.append(Int32(row[pred0]))
                    b1Tokens.append(Int32(row[pred1]))
                    b0Dists?.append(firstPick.dist)
                    b1Dists?.append(secondPick.dist)
                    forkSecondaryDist = secondPick.dist
                } else {
                    let pair = topTwoDistinct(pos: pos, probs: probs)
                    guard let second = pair.second else {
                        return fallbackChain()
                    }
                    pred0 = pair.first
                    pred1 = second
                    b0Tokens.append(Int32(row[pred0]))
                    b1Tokens.append(Int32(row[pred1]))
                }
            } else {
                guard let p0 = pickIndex(pos: pos, pred: pred0, extraPenalized: b0Tokens, rng: &rng),
                      let p1 = pickIndex(pos: pos, pred: pred1, extraPenalized: b1Tokens, rng: &rng) else {
                    return fallbackChain()
                }
                pred0 = p0.idx
                pred1 = p1.idx
                b0Tokens.append(p0.token)
                b1Tokens.append(p1.token)
                if let d0 = p0.dist, let d1 = p1.dist {
                    b0Dists?.append(d0)
                    b1Dists?.append(d1)
                }
            }
        }

        guard b0Tokens.count == 3, b1Tokens.count == 3,
              b0Tokens[bestForkDepth] != b1Tokens[bestForkDepth] else {
            return fallbackChain()
        }

        return .twoBranch(
            forkDepth: bestForkDepth,
            branch0: DFlash2DraftResult(tokens: b0Tokens, distributions: b0Dists),
            branch1: DFlash2DraftResult(tokens: b1Tokens, distributions: b1Dists),
            forkSecondaryDistribution: forkSecondaryDist
        )
    }

    /// Exact lossless 2-branch speculative rejection step matching the target
    /// distribution `p` using primary proposal `q1` and without-replacement
    /// secondary proposal `q2(. | primaryToken)` (SpecInfer-style sequential
    /// residual verification).
    static func verifyTwoBranchRejectionStep(
        primaryToken: Int32,
        primaryDistribution: [DFlash2Candidate],
        secondaryToken: Int32,
        secondaryDistribution: [DFlash2Candidate],
        targetCandidates: [(token: Int32, probability: Float)],
        uniform1: Float,
        uniform2: Float,
        residualDraw: Float
    ) -> (branch: Int, accepted: Bool, chosenToken: Int32) {
        let q1X = probability(of: primaryToken, in: primaryDistribution)
        let p1X = targetCandidates.first(where: { $0.token == primaryToken })?.probability ?? 0
        if q1X > 0, p1X >= q1X || uniform1 < (p1X / q1X) {
            return (0, true, primaryToken)
        }

        var r1: [(token: Int32, weight: Float)] = []
        r1.reserveCapacity(targetCandidates.count)
        var z1: Float = 0
        for candidate in targetCandidates {
            let diff = candidate.probability - probability(of: candidate.token, in: primaryDistribution)
            if diff > 0 {
                r1.append((candidate.token, diff))
                z1 += diff
            }
        }
        guard z1 > 0 else {
            let fallback = targetCandidates.max(by: { $0.probability < $1.probability })?.token ?? primaryToken
            return (0, false, fallback)
        }

        let invZ1 = 1.0 / z1
        let q2B = probability(of: secondaryToken, in: secondaryDistribution)
        let pPrimeB = (r1.first(where: { $0.token == secondaryToken })?.weight ?? 0) * invZ1
        if q2B > 0, pPrimeB >= q2B || uniform2 < (pPrimeB / q2B) {
            return (1, true, secondaryToken)
        }

        var r2: [(token: Int32, weight: Float)] = []
        r2.reserveCapacity(r1.count)
        var z2: Float = 0
        for entry in r1 {
            let pPrime = entry.weight * invZ1
            let diff = pPrime - probability(of: entry.token, in: secondaryDistribution)
            if diff > 0 {
                r2.append((entry.token, diff))
                z2 += diff
            }
        }
        if z2 > 0, let last = r2.last {
            var u = residualDraw * z2
            for entry in r2 {
                u -= entry.weight
                if u <= 0 {
                    return (0, false, entry.token)
                }
            }
            return (0, false, last.token)
        }

        let fallback = r1.max(by: { $0.weight < $1.weight })?.token
            ?? targetCandidates.max(by: { $0.probability < $1.probability })?.token
            ?? primaryToken
        return (0, false, fallback)
    }

    /// Exact Leviathan speculative rejection step over target distribution `p`
    /// and draft proposal distribution `q`.
    static func verifyRejectionStep(
        draftToken: Int32,
        draftDistribution: [DFlash2Candidate],
        targetCandidates: [(token: Int32, probability: Float)],
        uniformDraw: Float,
        residualDraw: Float
    ) -> (accepted: Bool, chosenToken: Int32) {
        let qX = probability(of: draftToken, in: draftDistribution)
        let pX = targetCandidates.first(where: { $0.token == draftToken })?.probability ?? 0

        if qX > 0, pX >= qX || uniformDraw < (pX / qX) {
            return (true, draftToken)
        }

        var residual: [(token: Int32, weight: Float)] = []
        residual.reserveCapacity(targetCandidates.count)
        var residualSum: Float = 0

        for candidate in targetCandidates {
            let qProb = probability(of: candidate.token, in: draftDistribution)
            let diff = candidate.probability - qProb
            if diff > 0 {
                residual.append((candidate.token, diff))
                residualSum += diff
            }
        }

        if residualSum > 0, let last = residual.last {
            var u = residualDraw * residualSum
            for entry in residual {
                u -= entry.weight
                if u <= 0 {
                    return (false, entry.token)
                }
            }
            return (false, last.token)
        }

        // Fallback when numerical rounding zeroes the residual: pick the
        // highest-probability target candidate.
        let fallback = targetCandidates.max(by: { $0.probability < $1.probability })?.token ?? draftToken
        return (false, fallback)
    }

    /// Numerically stable softmax probabilities for post-filter `llama_token_data`
    /// logits (after penalties, top-k, top-p, and temperature scaling).
    static func softmaxProbabilities(
        logits: UnsafeBufferPointer<llama_token_data>
    ) -> [(token: Int32, probability: Float)] {
        guard !logits.isEmpty else { return [] }
        var maxLogit = -Float.infinity
        for item in logits where item.logit > maxLogit {
            maxLogit = item.logit
        }
        guard maxLogit.isFinite else { return [] }
        var expValues = [Float](repeating: 0, count: logits.count)
        var sum: Float = 0
        for idx in 0..<logits.count {
            let v = exp(logits[idx].logit - maxLogit)
            if v.isFinite && v > 0 {
                expValues[idx] = v
                sum += v
            }
        }
        guard sum > 0, sum.isFinite else { return [] }
        let invSum = 1.0 / sum
        var result: [(token: Int32, probability: Float)] = []
        result.reserveCapacity(logits.count)
        for idx in 0..<logits.count where expValues[idx] > 0 {
            result.append((logits[idx].id, expValues[idx] * invSum))
        }
        return result
    }

    /// Exact single-pass top-K + repetition penalty + top-p + temperature
    /// distribution matching `llama_sampler_chain` order
    /// (`penalties -> top_k -> top_p -> temp -> softmax`) without scanning or
    /// allocating over the full vocabulary.
    ///
    /// Valid when `topK > 0` and `repetitionPenalty >= 1.0`: at most
    /// `R = recentTokenCounts.count` tokens have their logits lowered, so every
    /// post-penalty top-`topK` token lies in the pre-penalty top-`min(vocabSize, topK + R)`.
    static func fastTargetDistribution(
        logits: UnsafePointer<Float>,
        vocabSize: Int,
        recentTokenCounts: [Int32: Int],
        repetitionPenalty: Float,
        topK: Int,
        topP: Float,
        temperature: Float
    ) -> [(token: Int32, probability: Float)] {
        guard vocabSize > 0,
              topK > 0,
              temperature.isFinite,
              temperature > 0,
              repetitionPenalty.isFinite,
              repetitionPenalty >= 1.0 else {
            return []
        }

        let m = min(vocabSize, topK + recentTokenCounts.count)
        guard m > 0 else { return [] }

        var heap: [(id: Int32, logit: Float)] = []
        heap.reserveCapacity(m)
        for id in 0..<m {
            let v = logits[id]
            heap.append((Int32(id), v.isNaN ? -Float.infinity : v))
        }

        @inline(__always)
        func isWorse(_ a: (id: Int32, logit: Float), than b: (id: Int32, logit: Float)) -> Bool {
            if a.logit != b.logit { return a.logit < b.logit }
            return a.id > b.id
        }

        @inline(__always)
        func siftDown(_ start: Int, count: Int) {
            var parent = start
            let item = heap[parent]
            while true {
                let left = (parent << 1) &+ 1
                if left >= count { break }
                var smallest = left
                let right = left &+ 1
                if right < count && isWorse(heap[right], than: heap[left]) {
                    smallest = right
                }
                if !isWorse(heap[smallest], than: item) { break }
                heap[parent] = heap[smallest]
                parent = smallest
            }
            heap[parent] = item
        }

        if m < vocabSize {
            var i = (m >> 1) - 1
            while i >= 0 {
                siftDown(i, count: m)
                i -= 1
            }
            var minLogit = heap[0].logit
            for id in m..<vocabSize {
                let v = logits[id]
                // Strictly greater preserves lower token IDs on exact ties since `id` ascends.
                if v > minLogit {
                    heap[0] = (Int32(id), v)
                    siftDown(0, count: m)
                    minLogit = heap[0].logit
                }
            }
        }

        if repetitionPenalty > 1.0 && !recentTokenCounts.isEmpty {
            for idx in 0..<heap.count {
                if recentTokenCounts[heap[idx].id] != nil {
                    let raw = heap[idx].logit
                    heap[idx].logit = raw <= 0 ? raw * repetitionPenalty : raw / repetitionPenalty
                }
            }
        }

        heap.sort { a, b in
            if a.logit != b.logit { return a.logit > b.logit }
            return a.id < b.id
        }

        let kCount = min(topK, heap.count)
        if kCount == 0 { return [] }
        var keptCount = kCount
        let maxLogit = heap[0].logit
        guard maxLogit.isFinite else { return [] }

        // `llama_sampler_top_p` runs BEFORE `temp`, so truncate using temp=1 softmax.
        if topP < 1.0 {
            var expSum: Float = 0
            var preProbs = [Float](repeating: 0, count: kCount)
            for idx in 0..<kCount {
                let v = exp(heap[idx].logit - maxLogit)
                if v.isFinite && v > 0 {
                    preProbs[idx] = v
                    expSum += v
                }
            }
            if expSum > 0 && expSum.isFinite {
                let invSum = 1.0 / expSum
                var cumSum: Float = 0
                for idx in 0..<kCount {
                    cumSum += preProbs[idx] * invSum
                    if cumSum >= topP {
                        keptCount = idx + 1
                        break
                    }
                }
            }
        }

        var expValues = [Float](repeating: 0, count: keptCount)
        var sum: Float = 0
        let invTemp = 1.0 / temperature
        for idx in 0..<keptCount {
            let v = exp((heap[idx].logit - maxLogit) * invTemp)
            if v.isFinite && v > 0 {
                expValues[idx] = v
                sum += v
            }
        }
        guard sum > 0, sum.isFinite else { return [] }
        let invSum = 1.0 / sum
        var result: [(token: Int32, probability: Float)] = []
        result.reserveCapacity(keptCount)
        for idx in 0..<keptCount where expValues[idx] > 0 {
            result.append((heap[idx].id, expValues[idx] * invSum))
        }
        return result
    }

    /// Vectorized greedy argmax over raw logits without copying into `llama_token_data`.
    static func fastGreedyArgmax(logits: UnsafePointer<Float>, vocabSize: Int) -> Int32 {
        guard vocabSize > 0 else { return 0 }
        var maxVal: Float = -.infinity
        var maxIdx: vDSP_Length = 0
        vDSP_maxvi(logits, 1, &maxVal, &maxIdx, vDSP_Length(vocabSize))
        return Int32(maxIdx)
    }

    private static func probability(of token: Int32, in candidates: [DFlash2Candidate]) -> Float {
        var total: Float = 0
        for candidate in candidates where candidate.token == token {
            total += candidate.probability
        }
        return total
    }
}
