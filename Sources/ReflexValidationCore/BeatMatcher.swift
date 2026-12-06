import Foundation

// Reflex beat matching v1.1 — Swift port of the Python reference (beatmatch.py).
//
// Rules:
//  1. Matching uses event TIMES only, never interval errors.
//  2. Tolerance is fixed in config. Because any window truncates large errors, every report
//     must be shown with `toleranceSensitivity` (80/150/250 ms).
//  3. Accuracy is scored per REFERENCE interval: measured, missing, or inside a device gap.
//     Gaps are time without output, not giant interval errors.
//  4. Correspondence is checked in windows over shifts up to ±12 beats; failure = sync failure.
//  5. Interval error is shown beside a no-information baseline (skill score).
// Parity: must reproduce Tests/.../Golden/beatmatch_golden_v1_1.json (pairs exactly,
// metrics to 1e-9 relative).

public enum BeatMatchError: Error, Equatable {
    case invalidConfig(String)
    case invalidEvents(String)
}

public struct BeatMatchConfig: Codable, Sendable, Equatable {
    public var patWindowLoSeconds = 0.08
    public var patWindowHiSeconds = 0.55
    public var toleranceSeconds = 0.15
    public var trackHalfWidth = 15
    public var lagBinSeconds = 0.005
    public var gapFactor = 3.0            // candidate interval > gapFactor × median RR = device gap
    public var indexWindow = 90           // intervals per correspondence window
    public var indexMaxShift = 12         // shifts ±1…±12 beats
    public var indexPassRatio = 1.2       // window passes if ratio ≥ 1.2
    public var indexErrorRatio = 1.5      // window is index_error if ratio < 1/1.5
    public var baselineK = 5              // baseline: mean of previous k RR
    public var version = "reflex-beatmatch-1.1"

    public init() {}

    public func validate() throws {
        let lo = patWindowLoSeconds, hi = patWindowHiSeconds
        guard lo.isFinite, hi.isFinite, lo >= 0, lo < hi else { throw BeatMatchError.invalidConfig("patWindow") }
        guard lagBinSeconds > 0, lagBinSeconds * 5 <= hi - lo else { throw BeatMatchError.invalidConfig("lagBinSeconds") }
        guard toleranceSeconds > 0, toleranceSeconds < 1 else { throw BeatMatchError.invalidConfig("toleranceSeconds") }
        guard trackHalfWidth >= 1, indexWindow >= 30, indexMaxShift >= 1, baselineK >= 1 else {
            throw BeatMatchError.invalidConfig("trackHalfWidth/indexWindow/indexMaxShift/baselineK")
        }
        guard gapFactor > 1, indexPassRatio > 1, indexErrorRatio > 1 else { throw BeatMatchError.invalidConfig("ratios") }
    }
}

public enum CorrespondenceVerdict: String, Codable, Sendable {
    case pass
    case unverifiable
    case indexError = "index_error"
    case insufficientData = "insufficient_data"
}

public struct BeatPair: Codable, Sendable, Equatable {
    public let referenceIndex: Int
    public let candidateIndex: Int
}

public struct IndexWindow: Codable, Sendable {
    public let start: Int
    public let end: Int
    public let ratio: Double
    public let bestOtherShift: Int
    public let verdict: CorrespondenceVerdict
}

public struct ErrorSummary: Codable, Sendable {
    public let n: Int
    public let biasMs: Double?
    public let maeMs: Double?
    public let rmseMs: Double?
    public let p95AbsMs: Double?
    public let maxAbsMs: Double?
}

public struct BeatMatchReport: Codable, Sendable {
    public let config: BeatMatchConfig
    public let pairs: [BeatPair]
    public let lag0Seconds: Double?
    public let lagPeakRatio: Double?          // diagnostic only
    public let ambiguousReferenceBeats: Int
    // Layer 1: detection (inside the recording overlap)
    public let truePositives: Int
    public let missedBeats: Int
    public let extraBeats: Int
    public let referenceBeatsInOverlap: Int
    public let candidateBeatsInOverlap: Int
    public let sensitivity: Double
    public let positivePredictiveValue: Double
    // Layer 2: matched intervals (consecutive in both streams)
    public let matchedIntervals: ErrorSummary
    public let coverage: Double
    public let baselineMAEMs: Double?         // mean of previous k RR, same intervals
    public let skill: Double?                 // 1 − MAE_device / MAE_baseline
    // Layer 3: per reference interval, what the device delivered
    public let deliveredIntervals: ErrorSummary
    public let deliveredMissing: Int
    public let deliveredGaps: Int
    public let deliveredCoverage: Double
    public let referenceRMSSDMs: Double?
    public let deliveredRMSSDMs: Double?
    // Correspondence + decomposition
    public let correspondence: CorrespondenceVerdict
    public let indexWindows: [IndexWindow]
    public let indexMinRatio: Double?
    public let whitePATResidualMs: Double?    // quote only from paced-breathing segments
}

public struct ToleranceRow: Codable, Sendable {
    public let toleranceMs: Double
    public let sensitivity: Double
    public let positivePredictiveValue: Double
    public let n: Int
    public let maeMs: Double?
    public let p95AbsMs: Double?
}

public enum BeatMatcher {

    /// Inputs: event times in seconds on ONE common timeline, finite and strictly increasing.
    public static func match(reference ref: [Double], candidate cand: [Double],
                             config cfg: BeatMatchConfig = BeatMatchConfig()) throws -> BeatMatchReport {
        try cfg.validate()
        try checkEvents(ref, "reference"); try checkEvents(cand, "candidate")
        var lag = [Double](repeating: .nan, count: ref.count)
        var pairs: [BeatPair] = [], ambiguous = 0
        var lag0: Double? = nil, peakRatio: Double? = nil
        if !ref.isEmpty && !cand.isEmpty, let (l0, pr) = coarseLag(ref, cand, cfg) {
            lag0 = l0; peakRatio = pr
            lag = [Double](repeating: l0, count: ref.count)
            (pairs, ambiguous) = align(ref, cand, lag, cfg.toleranceSeconds)
            if pairs.count >= 5 {
                let dl = pairs.map { cand[$0.candidateIndex] - ref[$0.referenceIndex] }
                let h = cfg.trackHalfWidth
                let med = dl.indices.map { k in median(Array(dl[max(0, k - h)..<min(dl.count, k + h + 1)])) }
                lag = interp(ref.indices.map(Double.init), pairs.map { Double($0.referenceIndex) }, med)
                (pairs, ambiguous) = align(ref, cand, lag, cfg.toleranceSeconds)
            }
        }
        let check = lag0 == nil ? (windows: [IndexWindow](), verdict: CorrespondenceVerdict.insufficientData)
                                : indexCheck(ref, cand, pairs, cfg)
        return metrics(ref, cand, pairs: pairs, lag: lag, lag0: lag0, peakRatio: peakRatio,
                       ambiguous: ambiguous, windows: check.windows, verdict: check.verdict, cfg: cfg)
    }

    /// Mandatory companion table. If MAE/p95 grow materially with tolerance, large errors are
    /// being relabelled as missed + extra beats and the primary numbers are optimistic.
    public static func toleranceSensitivity(reference ref: [Double], candidate cand: [Double],
                                            config cfg: BeatMatchConfig = BeatMatchConfig(),
                                            tolerances: [Double] = [0.08, 0.15, 0.25]) throws -> [ToleranceRow] {
        try tolerances.map { t in
            var c = cfg; c.toleranceSeconds = t
            let r = try match(reference: ref, candidate: cand, config: c)
            return ToleranceRow(toleranceMs: 1000 * t, sensitivity: r.sensitivity,
                                positivePredictiveValue: r.positivePredictiveValue,
                                n: r.matchedIntervals.n, maeMs: r.matchedIntervals.maeMs,
                                p95AbsMs: r.matchedIntervals.p95AbsMs)
        }
    }

    static func checkEvents(_ x: [Double], _ name: String) throws {
        guard x.allSatisfy(\.isFinite), zip(x.dropFirst(), x).allSatisfy({ $0 > $1 }) else {
            throw BeatMatchError.invalidEvents("\(name): event times must be finite and strictly increasing")
        }
    }

    // MARK: coarse lag (event times only)

    static func coarseLag(_ ref: [Double], _ cand: [Double], _ cfg: BeatMatchConfig) -> (Double, Double)? {
        let lo = cfg.patWindowLoSeconds, hi = cfg.patWindowHiSeconds, bin = cfg.lagBinSeconds
        var delays: [Double] = []
        var j0 = 0
        for t in ref {
            while j0 < cand.count && cand[j0] < t + lo { j0 += 1 }
            var j = j0
            while j < cand.count && cand[j] <= t + hi { delays.append(cand[j] - t); j += 1 }
        }
        guard !delays.isEmpty else { return nil }
        let nb = Int(((hi - lo) / bin + 0.5).rounded(.down))     // round half up, as Python
        var h = [Double](repeating: 0, count: nb)
        for d in delays { h[min(max(Int(((d - lo) / bin).rounded(.down)), 0), nb - 1)] += 1 }
        let hs: [Double] = (0..<nb).map { i in
            var s = 0.0
            for k in -2...2 where i + k >= 0 && i + k < nb { s += h[i + k] }
            return s
        }
        var best = 0
        for i in 1..<nb where hs[i] > hs[best] { best = i }
        let edge = { (i: Int) in lo + bin * Double(i) }
        let lag0 = 0.5 * (edge(best) + edge(best + 1))
        var background: [Double] = []
        for i in 0..<nb where abs(0.5 * (edge(i) + edge(i + 1)) - lag0) > 0.025 { background.append(hs[i]) }
        let bg = background.isEmpty ? 0 : median(background)
        return (lag0, hs[best] / max(bg, 1.0))
    }

    // MARK: order-preserving one-to-one matching (max-weight monotone assignment)

    static func align(_ ref: [Double], _ cand: [Double], _ lag: [Double], _ tol: Double) -> ([BeatPair], Int) {
        struct Edge { let i: Int; let j: Int; let w: Double }
        var edges: [Edge] = []
        var j0 = 0
        for (i, t) in ref.enumerated() {
            let target = t + lag[i]
            while j0 < cand.count && cand[j0] < target - tol { j0 += 1 }
            var j = j0
            while j < cand.count && cand[j] <= target + tol {
                edges.append(Edge(i: i, j: j, w: 1.0 - 1e-3 * abs(cand[j] - target) / tol)); j += 1
            }
        }
        guard !edges.isEmpty else { return ([], 0) }
        let n = cand.count
        var treeV = [Double](repeating: -.infinity, count: n + 1)
        var treeK = [Int](repeating: -1, count: n + 1)
        func query(_ jj: Int) -> (Double, Int) {
            var v = -Double.infinity, k = -1, j = jj
            while j > 0 { if treeV[j] > v { v = treeV[j]; k = treeK[j] }; j -= j & -j }
            return (v, k)
        }
        func update(_ jj: Int, _ v: Double, _ k: Int) {
            var j = jj + 1
            while j <= n { if v > treeV[j] { treeV[j] = v; treeK[j] = k }; j += j & -j }
        }
        var score = [Double](repeating: 0, count: edges.count)
        var back = [Int](repeating: -1, count: edges.count)
        var ambiguous = 0
        var e = 0
        while e < edges.count {
            let i = edges[e].i
            var group = [e]
            while e + 1 < edges.count && edges[e + 1].i == i { e += 1; group.append(e) }
            if group.count > 1 { ambiguous += 1 }
            for k in group {
                let (v, kb) = query(edges[k].j)
                score[k] = (v == -.infinity ? 0 : v) + edges[k].w
                back[k] = kb
            }
            for k in group { update(edges[k].j, score[k], k) }
            e += 1
        }
        var k = 0
        for x in 1..<score.count where score[x] > score[k] { k = x }
        var pairs: [BeatPair] = []
        while k >= 0 { pairs.append(BeatPair(referenceIndex: edges[k].i, candidateIndex: edges[k].j)); k = back[k] }
        return (pairs.reversed(), ambiguous)
    }

    // MARK: correspondence check (windowed, whole-window verdicts only)

    static func robustSD(_ d: [Double]) -> Double {
        let m = median(d)
        let mad = median(d.map { abs($0 - m) })
        let keep = d.filter { abs($0 - m) <= 5 * max(mad, 1e-9) }
        let mean = keep.reduce(0, +) / Double(keep.count)
        return sqrt(keep.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(keep.count))
    }

    static func indexCheck(_ ref: [Double], _ cand: [Double], _ pairs: [BeatPair], _ cfg: BeatMatchConfig)
        -> (windows: [IndexWindow], verdict: CorrespondenceVerdict) {
        var rr: [Double] = [], pp: [Double] = []
        for (p, q) in zip(pairs.dropLast(), pairs.dropFirst()) {
            let ok = q.referenceIndex == p.referenceIndex + 1 && q.candidateIndex == p.candidateIndex + 1
            rr.append(ok ? 1000 * (ref[q.referenceIndex] - ref[p.referenceIndex]) : .nan)
            pp.append(ok ? 1000 * (cand[q.candidateIndex] - cand[p.candidateIndex]) : .nan)
        }
        let n = rr.count, S = cfg.indexMaxShift, W = cfg.indexWindow
        var windows: [IndexWindow] = []
        var w0 = 0
        while w0 < n {
            let w1 = min(w0 + W, n)
            defer { w0 += W }
            if w1 - w0 < 30 { continue }
            var D: [(Int, Double)] = []
            for s in -S...S {
                var d: [Double] = []
                for i in w0..<w1 where i + s >= 0 && i + s < n {
                    let a = rr[i], b = pp[i + s]
                    if a.isFinite && b.isFinite { d.append(b - a) }
                }
                D.append((s, d.count >= 30 ? robustSD(d) : .nan))
            }
            guard let d0 = D.first(where: { $0.0 == 0 })?.1, d0.isFinite else { continue }
            let others = D.filter { $0.0 != 0 && $0.1.isFinite }
            guard !others.isEmpty else { continue }
            var best = others[0]
            for o in others.dropFirst() where o.1 < best.1 { best = o }
            let r = best.1 / max(d0, 1e-9)
            let v: CorrespondenceVerdict = r >= cfg.indexPassRatio ? .pass
                : (r < 1 / cfg.indexErrorRatio ? .indexError : .unverifiable)
            windows.append(IndexWindow(start: w0, end: w1, ratio: r, bestOtherShift: best.0, verdict: v))
        }
        if windows.isEmpty { return (windows, .insufficientData) }
        if windows.contains(where: { $0.verdict == .indexError }) { return (windows, .indexError) }
        if windows.allSatisfy({ $0.verdict == .pass }) { return (windows, .pass) }
        return (windows, .unverifiable)
    }

    // MARK: metrics

    static func metrics(_ ref: [Double], _ cand: [Double], pairs: [BeatPair], lag: [Double],
                        lag0: Double?, peakRatio: Double?, ambiguous: Int,
                        windows: [IndexWindow], verdict: CorrespondenceVerdict, cfg: BeatMatchConfig) -> BeatMatchReport {
        let tp = pairs.count
        let minRatio = windows.map(\.ratio).min()
        let empty = ErrorSummary(n: 0, biasMs: nil, maeMs: nil, rmseMs: nil, p95AbsMs: nil, maxAbsMs: nil)
        if tp == 0 || ref.count < 2 || cand.count < 2 {
            return BeatMatchReport(config: cfg, pairs: pairs, lag0Seconds: lag0, lagPeakRatio: peakRatio,
                ambiguousReferenceBeats: ambiguous, truePositives: tp, missedBeats: ref.count, extraBeats: cand.count,
                referenceBeatsInOverlap: 0, candidateBeatsInOverlap: 0, sensitivity: 0, positivePredictiveValue: 0,
                matchedIntervals: empty, coverage: 0, baselineMAEMs: nil, skill: nil,
                deliveredIntervals: empty, deliveredMissing: 0, deliveredGaps: 0, deliveredCoverage: 0,
                referenceRMSSDMs: nil, deliveredRMSSDMs: nil, correspondence: verdict, indexWindows: windows,
                indexMinRatio: minRatio, whitePATResidualMs: nil)
        }
        let tol = cfg.toleranceSeconds
        let exp = zip(ref, lag).map { $0 + $1 }
        let refIn = exp.map { $0 >= cand[0] - tol && $0 <= cand[cand.count - 1] + tol }
        let candIn = cand.map { $0 >= exp[0] - tol && $0 <= exp[exp.count - 1] + tol }
        let nRef = refIn.filter { $0 }.count, nCand = candIn.filter { $0 }.count
        var refToCand: [Int: Int] = [:]
        for p in pairs { refToCand[p.referenceIndex] = p.candidateIndex }
        let rr = zip(ref.dropFirst(), ref).map { 1000 * ($0 - $1) }   // rr[i-1] ends at ref beat i
        let medRR = median(rr)
        // Layer 2
        var cond: [Double] = [], condI: [Int] = []
        for (p, q) in zip(pairs.dropLast(), pairs.dropFirst())
        where q.referenceIndex == p.referenceIndex + 1 && q.candidateIndex == p.candidateIndex + 1 {
            cond.append(1000 * (cand[q.candidateIndex] - cand[p.candidateIndex]) - rr[q.referenceIndex - 1])
            condI.append(q.referenceIndex)
        }
        // Layer 3
        var deliv: [Double] = [], delivSeq: [Double] = [], refSeq: [Double] = []
        var nMissing = 0, nGap = 0, nRefInt = 0
        for i in 1..<ref.count where refIn[i] && refIn[i - 1] {
            nRefInt += 1
            refSeq.append(rr[i - 1])
            guard let j = refToCand[i], j >= 1 else { nMissing += 1; delivSeq.append(.nan); continue }
            let ibi = 1000 * (cand[j] - cand[j - 1])
            if ibi > cfg.gapFactor * medRR { nGap += 1; delivSeq.append(.nan); continue }
            deliv.append(ibi - rr[i - 1]); delivSeq.append(ibi)
        }
        // Baseline: predict RR_i by mean of previous k reference RR, on the Layer 2 intervals
        let k = cfg.baselineK
        var base: [Double] = [], dev: [Double] = []
        for (e, i) in zip(cond, condI) where i >= k + 1 {
            let prev = rr[(i - 1 - k)..<(i - 1)]
            base.append(abs(rr[i - 1] - prev.reduce(0, +) / Double(k)))
            dev.append(abs(e))
        }
        var baselineMAE: Double? = nil, skill: Double? = nil
        if base.count >= 10 {
            let b = base.reduce(0, +) / Double(base.count)
            baselineMAE = b
            skill = 1 - (dev.reduce(0, +) / Double(dev.count)) / max(b, 1e-9)
        }
        return BeatMatchReport(config: cfg, pairs: pairs, lag0Seconds: lag0, lagPeakRatio: peakRatio,
            ambiguousReferenceBeats: ambiguous, truePositives: tp, missedBeats: nRef - tp, extraBeats: nCand - tp,
            referenceBeatsInOverlap: nRef, candidateBeatsInOverlap: nCand,
            sensitivity: Double(tp) / Double(max(1, nRef)), positivePredictiveValue: Double(tp) / Double(max(1, nCand)),
            matchedIntervals: summarize(cond), coverage: Double(cond.count) / Double(max(1, nRefInt)),
            baselineMAEMs: baselineMAE, skill: skill,
            deliveredIntervals: summarize(deliv), deliveredMissing: nMissing, deliveredGaps: nGap,
            deliveredCoverage: Double(deliv.count) / Double(max(1, nRefInt)),
            referenceRMSSDMs: rmssdSeq(refSeq), deliveredRMSSDMs: rmssdSeq(delivSeq),
            correspondence: verdict, indexWindows: windows, indexMinRatio: minRatio,
            whitePATResidualMs: whitePATResidual(ref, cand, pairs))
    }

    /// White residual of the PAT series (ms) after a quadratic Savitzky–Golay smoother (window 7,
    /// interior points). Estimates combined WHITE fiducial noise only where PAT is smooth beat to
    /// beat (paced 6/min breathing); overestimates at normal breathing and UNDERestimates
    /// correlated detector noise and frame quantisation.
    static func whitePATResidual(_ ref: [Double], _ cand: [Double], _ pairs: [BeatPair]) -> Double? {
        guard pairs.count >= 40 else { return nil }
        let h: [Double] = [-2, 3, 6, 7, 6, 3, -2].map { $0 / 21.0 }
        let k = 1 - 2 * h[3] + h.reduce(0) { $0 + $1 * $1 }
        var runs: [[BeatPair]] = [[pairs[0]]]
        for (p, q) in zip(pairs.dropLast(), pairs.dropFirst()) {
            if q.referenceIndex == p.referenceIndex + 1 && q.candidateIndex == p.candidateIndex + 1 {
                runs[runs.count - 1].append(q)
            } else { runs.append([q]) }
        }
        var res: [Double] = []
        for r in runs where r.count >= 21 {
            let d = r.map { 1000 * (cand[$0.candidateIndex] - ref[$0.referenceIndex]) }
            for c in 3..<(d.count - 3) {
                var sm = 0.0
                for m in 0..<7 { sm += h[m] * d[c - 3 + m] }
                res.append(d[c] - sm)
            }
        }
        guard !res.isEmpty else { return nil }
        let mean = res.reduce(0, +) / Double(res.count)
        return sqrt(res.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(res.count) / k)
    }

    // MARK: helpers

    static func summarize(_ x: [Double]) -> ErrorSummary {
        guard !x.isEmpty else { return ErrorSummary(n: 0, biasMs: nil, maeMs: nil, rmseMs: nil, p95AbsMs: nil, maxAbsMs: nil) }
        let n = Double(x.count), a = x.map(abs)
        return ErrorSummary(n: x.count, biasMs: x.reduce(0, +) / n, maeMs: a.reduce(0, +) / n,
                            rmseMs: sqrt(x.reduce(0) { $0 + $1 * $1 } / n),
                            p95AbsMs: percentile(a, 95), maxAbsMs: a.max())
    }

    /// RMSSD over successive pairs where both values exist (NaN marks missing).
    static func rmssdSeq(_ x: [Double]) -> Double? {
        let d = zip(x.dropFirst(), x).map { $0 - $1 }.filter(\.isFinite)
        guard d.count >= 2 else { return nil }
        return sqrt(d.reduce(0) { $0 + $1 * $1 } / Double(d.count))
    }

    static func median(_ xs: [Double]) -> Double {
        let s = xs.sorted(), c = s.count
        guard c > 0 else { return .nan }
        return c % 2 == 1 ? s[c / 2] : 0.5 * (s[c / 2 - 1] + s[c / 2])
    }

    /// numpy.percentile default (linear interpolation)
    static func percentile(_ xs: [Double], _ p: Double) -> Double {
        let s = xs.sorted()
        let rank = p / 100 * Double(s.count - 1)
        let lo = Int(rank.rounded(.down)), hi = min(lo + 1, s.count - 1)
        return s[lo] + (rank - Double(lo)) * (s[hi] - s[lo])
    }

    /// numpy.interp: clamp outside [xp.first, xp.last], linear inside. xp increasing.
    static func interp(_ x: [Double], _ xp: [Double], _ fp: [Double]) -> [Double] {
        x.map { v in
            if v <= xp[0] { return fp[0] }
            if v >= xp[xp.count - 1] { return fp[fp.count - 1] }
            var lo = 0, hi = xp.count - 1
            while hi - lo > 1 { let mid = (lo + hi) / 2; if xp[mid] <= v { lo = mid } else { hi = mid } }
            return fp[lo] + (v - xp[lo]) * (fp[hi] - fp[lo]) / (xp[hi] - xp[lo])
        }
    }
}
