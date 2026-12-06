import Foundation

public enum SessionIO {
    public static let fileExtension = "reflexvalidation.json"

    public static func encode(_ session: ValidationSession) throws -> Data {
        try session.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]          // compact: less than half the size of pretty-printed
        return try encoder.encode(session)
    }

    public static func decode(_ bytes: Data) throws -> ValidationSession {
        let session = try JSONDecoder().decode(ValidationSession.self, from: bytes)
        try session.validate()
        return session
    }

    public static func write(_ session: ValidationSession, to url: URL) throws {
        #if os(iOS)
        try encode(session).write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try encode(session).write(to: url, options: .atomic)
        #endif
    }

    public static func read(from url: URL) throws -> ValidationSession {
        try decode(Data(contentsOf: url))
    }

    public static func nowUTC() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    /// Build a session from one or more sources' capture results. The protocol comes from the
    /// operator; when none was given, pass `.unspecified` rather than inventing one.
    public static func session(from result: CaptureResult, protocolRecord: CaptureProtocolRecord,
                               environment: RunEnvironment?, sourceApp: String) throws -> ValidationSession {
        let session = ValidationSession(
            id: UUID().uuidString, recordedUTC: result.recordedUTC, sourceApp: sourceApp,
            environment: environment, protocolRecord: protocolRecord,
            sources: result.sources, rawStreams: result.streams, transport: result.transport,
            markers: result.markers, clockObservations: result.clockObservations,
            qualityEvents: result.events, vendorIntervals: result.vendorIntervals)
        try session.validate()
        return session
    }
}

/// Achieved frame/sample cadence, from the timestamps actually recorded (never from nominal rate).
public struct CadenceSummary: Codable, Sendable, Equatable {
    public var sampleCount: Int
    public var durationSeconds: Double
    public var medianIntervalSeconds: Double
    public var achievedRateHz: Double
    /// Coefficient of variation of intervals, excluding gaps (> 1.75 x median).
    public var intervalCV: Double
    public var p99IntervalSeconds: Double
    public var gapCount: Int
    public var sequenceGapCount: Int      // frames/samples the source numbered but never delivered
}

public enum CameraDiagnostics {
    /// Records suspicious timestamp gaps relative to the ACHIEVED median interval; never edits timestamps.
    public static func gaps(in stream: RawStream, factor: Double = 1.75) -> [QualityEvent] {
        guard let summary = cadence(of: stream), factor > 1 else { return [] }
        let expected = summary.medianIntervalSeconds
        var result: [QualityEvent] = []
        for (previous, current) in zip(stream.samples, stream.samples.dropFirst()) {
            let elapsed = current.timeSeconds - previous.timeSeconds
            if elapsed > expected * factor {
                result.append(QualityEvent(sourceID: stream.sourceID, streamID: stream.id, kind: .timingGap,
                                           timeSeconds: current.timeSeconds,
                                           message: String(format: "Sample gap %.1f ms; median %.1f ms", elapsed * 1000, expected * 1000)))
            }
        }
        return result
    }

    public static func cadence(of stream: RawStream, gapFactor: Double = 1.75) -> CadenceSummary? {
        let s = stream.samples
        guard s.count >= 3 else { return nil }
        let intervals = zip(s.dropFirst(), s).map { $0.timeSeconds - $1.timeSeconds }
        let sorted = intervals.sorted()
        let med = sorted[sorted.count / 2]
        guard med > 0 else { return nil }
        let regular = intervals.filter { $0 <= gapFactor * med }
        let mean = regular.reduce(0, +) / Double(regular.count)
        let sd = sqrt(regular.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(regular.count))
        let p99 = sorted[min(sorted.count - 1, Int((0.99 * Double(sorted.count - 1)).rounded()))]
        let seqGaps = zip(s.dropFirst(), s).reduce(0) { $0 + Int(max(0, $1.0.sequence - $1.1.sequence - 1)) }
        return CadenceSummary(sampleCount: s.count, durationSeconds: s[s.count - 1].timeSeconds - s[0].timeSeconds,
                              medianIntervalSeconds: med, achievedRateHz: 1 / med, intervalCV: sd / mean,
                              p99IntervalSeconds: p99, gapCount: intervals.count - regular.count,
                              sequenceGapCount: seqGaps)
    }
}

/// Reference-free screening estimate of contact-PPG signal quality.
/// SNR = pulse peak-to-peak amplitude / per-sample white-noise SD (the definition used in the
/// M0/M1 review's timing simulation, so the review's chart reads directly off this number).
/// Validated on simulated frames: within about +/-20% for SNR 5-40 at 30-120 fps. A screening
/// number for acquisition QA (torch level, frame rate, ROI), not a pulse-detection quality index.
public enum OpticalQuality {
    public struct SNREstimate: Codable, Sendable, Equatable {
        public var snr: Double
        public var amplitude: Double
        public var noiseSD: Double
    }

    public static func estimateSNR(times: [Double], values: [Double]) -> SNREstimate? {
        guard times.count == values.count, times.count >= 60 else { return nil }
        let dt = median(zip(times.dropFirst(), times).map { $0 - $1 })
        guard dt > 0 else { return nil }
        let fs = 1 / dt
        let x = values
        var d2: [Double] = []
        d2.reserveCapacity(x.count - 2)
        for i in 1..<(x.count - 1) { d2.append(x[i + 1] - 2 * x[i] + x[i - 1]) }
        let m = median(d2)
        let noise = 1.4826 * median(d2.map { abs($0 - m) }) / 6.0.squareRoot()
        let detr = zip(x, movingMean(x, window: Int((1.5 * fs).rounded()))).map { $0 - $1 }
        let win = Int((10 * fs).rounded())
        var amps: [Double] = []
        if win > 0 && detr.count >= win {
            var a = 0
            while a + win <= detr.count {
                let seg = Array(detr[a..<(a + win)])
                amps.append(percentile(seg, 95) - percentile(seg, 5))
                a += win
            }
        } else {
            amps.append(percentile(detr, 95) - percentile(detr, 5))
        }
        let raw = median(amps)
        let amp = max(raw * raw - (3.29 * noise) * (3.29 * noise), 0).squareRoot()
        return SNREstimate(snr: amp / max(noise, 1e-12), amplitude: amp, noiseSD: noise)
    }

    static func movingMean(_ x: [Double], window: Int) -> [Double] {
        let w = max(1, window)
        var prefix = [Double](repeating: 0, count: x.count + 1)
        for i in x.indices { prefix[i + 1] = prefix[i] + x[i] }
        return x.indices.map { i in
            let lo = max(0, i - w / 2), hi = min(x.count, i + (w + 1) / 2)
            return (prefix[hi] - prefix[lo]) / Double(hi - lo)
        }
    }

    static func median(_ xs: [Double]) -> Double {
        let s = xs.sorted(), c = s.count
        guard c > 0 else { return .nan }
        return c % 2 == 1 ? s[c / 2] : 0.5 * (s[c / 2 - 1] + s[c / 2])
    }

    /// numpy.percentile default (linear)
    static func percentile(_ xs: [Double], _ p: Double) -> Double {
        let s = xs.sorted()
        let rank = p / 100 * Double(s.count - 1)
        let lo = Int(rank.rounded(.down)), hi = min(lo + 1, s.count - 1)
        return s[lo] + (rank - Double(lo)) * (s[hi] - s[lo])
    }
}
