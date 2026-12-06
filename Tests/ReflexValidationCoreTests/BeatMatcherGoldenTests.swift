import Foundation
import XCTest
@testable import ReflexValidationCore

/// Replays golden vectors exported from the Python reference (export_golden.py).
/// Pairs and verdicts must match exactly; metrics to 1e-9 relative.
final class BeatMatcherGoldenTests: XCTestCase {
    struct Case: Decodable {
        struct Config: Decodable { let patWindowLo, patWindowHi, tol: Double }
        struct Summary: Decodable { let n: Int; let bias, mae, rmse, p95, max: Double? }
        struct Expected: Decodable {
            let pairs: [[Int]]; let lag0, lagPeakRatio: Double?
            let se, ppv, coverage, deliveredCoverage: Double
            let tp, fn, fp, refInOverlap, candInOverlap, deliveredMissing, deliveredGap, ambiguousRef: Int
            let conditional, delivered: Summary
            let baselineMae, skill, rmssdRef, rmssdDelivered, indexMinRatio, whitePatResidual: Double?
            let indexVerdict: String; let windowVerdicts: [String]
        }
        let ref, cand: [Double]; let config: Config; let expected: Expected
    }

    func close(_ a: Double?, _ b: Double?, _ what: String, _ name: String, abs absTol: Double = 0) {
        switch (a, b) {
        case (nil, nil): return
        case let (x?, y?):
            let tol = max(absTol, 1e-9 * max(1, abs(y)))
            XCTAssertLessThanOrEqual(abs(x - y), tol, "\(name).\(what): swift \(x) vs python \(y)")
        default: XCTFail("\(name).\(what): swift \(String(describing: a)) vs python \(String(describing: b))")
        }
    }

    func testGoldenVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "beatmatch_golden_v1_1", withExtension: "json", subdirectory: "Golden"))
        let cases = try JSONDecoder().decode([String: Case].self, from: Data(contentsOf: url))
        XCTAssertEqual(cases.count, 20)
        for (name, c) in cases.sorted(by: { $0.key < $1.key }) {
            var cfg = BeatMatchConfig()
            cfg.patWindowLoSeconds = c.config.patWindowLo; cfg.patWindowHiSeconds = c.config.patWindowHi
            cfg.toleranceSeconds = c.config.tol
            let r = try BeatMatcher.match(reference: c.ref, candidate: c.cand, config: cfg)
            let e = c.expected
            XCTAssertEqual(r.pairs.map { [$0.referenceIndex, $0.candidateIndex] }, e.pairs, "\(name): pairs")
            XCTAssertEqual(r.correspondence.rawValue, e.indexVerdict, "\(name): verdict")
            XCTAssertEqual(r.indexWindows.map(\.verdict.rawValue), e.windowVerdicts, "\(name): window verdicts")
            XCTAssertEqual(r.truePositives, e.tp, name); XCTAssertEqual(r.missedBeats, e.fn, name); XCTAssertEqual(r.extraBeats, e.fp, name)
            XCTAssertEqual(r.ambiguousReferenceBeats, e.ambiguousRef, name)
            XCTAssertEqual(r.deliveredMissing, e.deliveredMissing, name); XCTAssertEqual(r.deliveredGaps, e.deliveredGap, name)
            XCTAssertEqual(r.matchedIntervals.n, e.conditional.n, name); XCTAssertEqual(r.deliveredIntervals.n, e.delivered.n, name)
            if e.tp > 0 && c.ref.count >= 2 && c.cand.count >= 2 {
                XCTAssertEqual(r.referenceBeatsInOverlap, e.refInOverlap, name); XCTAssertEqual(r.candidateBeatsInOverlap, e.candInOverlap, name)
            }
            close(r.lag0Seconds, e.lag0, "lag0", name); close(r.lagPeakRatio, e.lagPeakRatio, "lagPeakRatio", name)
            close(r.sensitivity, e.se, "se", name); close(r.positivePredictiveValue, e.ppv, "ppv", name)
            close(r.coverage, e.coverage, "coverage", name); close(r.deliveredCoverage, e.deliveredCoverage, "deliveredCoverage", name)
            for (sw, py, w) in [(r.matchedIntervals, e.conditional, "cond"), (r.deliveredIntervals, e.delivered, "deliv")] {
                close(sw.biasMs, py.bias, "\(w).bias", name, abs: 1e-9); close(sw.maeMs, py.mae, "\(w).mae", name)
                close(sw.rmseMs, py.rmse, "\(w).rmse", name); close(sw.p95AbsMs, py.p95, "\(w).p95", name)
                close(sw.maxAbsMs, py.max, "\(w).max", name)
            }
            close(r.baselineMAEMs, e.baselineMae, "baseline", name); close(r.skill, e.skill, "skill", name, abs: 1e-9)
            close(r.referenceRMSSDMs, e.rmssdRef, "rmssdRef", name); close(r.deliveredRMSSDMs, e.rmssdDelivered, "rmssdDeliv", name)
            close(r.indexMinRatio, e.indexMinRatio, "indexMinRatio", name)
            close(r.whitePATResidualMs, e.whitePatResidual, "whitePAT", name, abs: 1e-7)
        }
    }

    func testInvalidInputThrows() {
        XCTAssertThrowsError(try BeatMatcher.match(reference: [3, 2, 1], candidate: [1.2, 2.2]))
        XCTAssertThrowsError(try BeatMatcher.match(reference: [1, .nan], candidate: [1.2]))
        var c = BeatMatchConfig(); c.lagBinSeconds = 0
        XCTAssertThrowsError(try BeatMatcher.match(reference: [1, 2], candidate: [1.2, 2.2], config: c))
        c = BeatMatchConfig(); c.lagBinSeconds = 0.2
        XCTAssertThrowsError(try BeatMatcher.match(reference: [1, 2], candidate: [1.2, 2.2], config: c))
    }

    func testToleranceSensitivityTable() throws {
        var ref: [Double] = [], cand: [Double] = []
        for k in 0..<300 {
            let x = Double(k)
            let t: Double = 0.5 + x * 0.9 + 0.02 * sin(x)
            ref.append(t)
            cand.append(t + 0.25 + 0.004 * cos(x * 1.7))
        }
        let rows: [ToleranceRow] = try BeatMatcher.toleranceSensitivity(reference: ref, candidate: cand)
        XCTAssertEqual(rows.map { $0.toleranceMs }, [80.0, 150.0, 250.0])
        XCTAssertTrue(rows.allSatisfy { $0.sensitivity == 1 })
    }

    func testReportIsCodable() throws {
        var ref: [Double] = []
        for k in 0..<120 { let x = Double(k); ref.append(0.5 + x * 0.9 + 0.03 * sin(x * 0.7)) }
        let r = try BeatMatcher.match(reference: ref, candidate: ref.map { $0 + 0.25 })
        let back = try JSONDecoder().decode(BeatMatchReport.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back.pairs, r.pairs)
    }
}
