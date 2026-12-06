import Foundation

// Schema v3. Separates capture samples, transport (packet-arrival) timing, markers, vendor
// interval values, derived beats and clock evidence. Source-specific SDK types never appear here.
//
// Changes from v2 (M0 review, 25 Oct 2026):
//  - Clocks are identified per source (`ClockID`), so two devices never share a clock domain.
//  - Channels are open specs with units (`ChannelSpec`), not a closed enum.
//  - `TransportRecord` keeps host packet-arrival times beside device sample times (H10, rings).
//  - `Marker` holds tap markers and protocol segments; clock mappings cite marker IDs.
//  - `ClockObservation` records simultaneous readings of two clocks (e.g. camera sync clock vs host).
//  - `ClockMapping` names its source and target clocks.
//  - Quality events and vendor intervals can name a stream; vendor intervals keep notification grouping.
//  - `RunEnvironment` records device model, OS and app build.
//  - `CaptureResult` is multi-source / multi-stream.

public enum ClockDomain: String, Codable, Sendable {
    /// AVFoundation sample-buffer presentation time (capture session synchronisation clock).
    case cameraPresentation
    /// A device's own sensor clock (H10, ring, R&D wearable). Always qualified by sourceID.
    case device
    /// iPhone host monotonic time (mach_absolute_time based), the session's common timeline.
    case hostMonotonic
}

/// A specific clock: the domain plus whose clock it is. `hostMonotonic` uses sourceID "host".
public struct ClockID: Codable, Hashable, Sendable, CustomStringConvertible {
    public var domain: ClockDomain
    public var sourceID: String
    public init(_ domain: ClockDomain, sourceID: String) { self.domain = domain; self.sourceID = sourceID }
    public static let host = ClockID(.hostMonotonic, sourceID: "host")
    public var description: String { "\(domain.rawValue):\(sourceID)" }
}

public enum ChannelKind: String, Codable, Sendable {
    case opticalIntensity, ppg, ecg, acceleration, angularRate, temperature, other
}

/// Open channel description. Adding a device never requires editing this module.
public struct ChannelSpec: Codable, Hashable, Sendable {
    public var name: String          // e.g. "red_mean", "ecg", "acc_x", "ppg_green_led1"
    public var unit: String          // e.g. "counts_8bit", "uV", "mg", "adc"
    public var kind: ChannelKind
    public init(_ name: String, unit: String, kind: ChannelKind) { self.name = name; self.unit = unit; self.kind = kind }
}

public struct SourceDescriptor: Codable, Equatable, Sendable {
    public var id: String
    public var manufacturer: String
    public var model: String
    public var modality: String
    public var serialPseudonym: String?
    public var hardwareVersion: String?
    public var firmwareVersion: String?
    public var algorithmVersion: String?
    public var placement: String?
    public init(id: String, manufacturer: String, model: String, modality: String,
                serialPseudonym: String? = nil, hardwareVersion: String? = nil, firmwareVersion: String? = nil,
                algorithmVersion: String? = nil, placement: String? = nil) {
        self.id = id; self.manufacturer = manufacturer; self.model = model; self.modality = modality
        self.serialPseudonym = serialPseudonym; self.hardwareVersion = hardwareVersion
        self.firmwareVersion = firmwareVersion; self.algorithmVersion = algorithmVersion; self.placement = placement
    }
}

public struct RawSample: Codable, Equatable, Sendable {
    /// Sample time on the stream's clock: NOT arrival time, NOT UTC.
    public var timeSeconds: Double
    /// Source sequence. Must increase; gaps mean samples/frames that were never delivered.
    public var sequence: Int64
    /// Indexed exactly as RawStream.channels.
    public var values: [Double]
    /// Optional per-sample attributes, indexed as RawStream.attributes (e.g. exposure, ISO,
    /// clipped fractions). Null entries mean "not available", never "good".
    public var attributes: [Double?]?
    public init(timeSeconds: Double, sequence: Int64, values: [Double], attributes: [Double?]? = nil) {
        self.timeSeconds = timeSeconds; self.sequence = sequence; self.values = values; self.attributes = attributes
    }
}

public struct RawStream: Codable, Sendable {
    public var id: String
    public var sourceID: String
    public var channels: [ChannelSpec]
    /// Names (and units) of optional per-sample attributes, e.g. "exposure_s", "iso", "clip_frac_r".
    public var attributes: [ChannelSpec]
    public var clock: ClockID
    public var nominalRateHz: Double?
    /// Free-form, machine-readable configuration (camera format, torch level, ROI, locks, SDK settings).
    public var configuration: [String: String]
    public var samples: [RawSample]
    public var notes: String?
    public init(id: String, sourceID: String, channels: [ChannelSpec], attributes: [ChannelSpec] = [],
                clock: ClockID, nominalRateHz: Double?, configuration: [String: String] = [:],
                samples: [RawSample], notes: String? = nil) {
        self.id = id; self.sourceID = sourceID; self.channels = channels; self.attributes = attributes
        self.clock = clock; self.nominalRateHz = nominalRateHz; self.configuration = configuration
        self.samples = samples; self.notes = notes
    }
    public func validate() throws {
        guard !id.isEmpty, !sourceID.isEmpty, !channels.isEmpty,
              Set(channels.map(\.name)).count == channels.count,
              Set(attributes.map(\.name)).count == attributes.count
        else { throw ContractError.invalid("stream metadata in \(id)") }
        guard clock.domain == .hostMonotonic || clock.sourceID == sourceID else {
            throw ContractError.invalid("stream \(id) uses another source's clock")
        }
        if let hz = nominalRateHz { guard hz.isFinite && hz > 0 else { throw ContractError.invalid("nominal rate") } }
        var lastT = -Double.infinity
        var lastSeq: Int64 = -1
        for item in samples {
            guard item.timeSeconds.isFinite, item.timeSeconds > lastT,
                  item.sequence > lastSeq, item.sequence >= 0,
                  item.values.count == channels.count, item.values.allSatisfy(\.isFinite)
            else { throw ContractError.invalid("bad sample timestamps, sequence or channel data in \(id)") }
            if let a = item.attributes {
                guard a.count == attributes.count, a.allSatisfy({ $0?.isFinite ?? true })
                else { throw ContractError.invalid("bad sample attributes in \(id)") }
            }
            lastT = item.timeSeconds; lastSeq = item.sequence
        }
    }
}

/// One delivered packet/notification: when the host received it, and which device times it carried.
/// This is the evidence for fitting device clock -> host clock (lower envelope of arrival - device time).
public struct TransportRecord: Codable, Sendable, Equatable {
    public var streamID: String
    public var hostArrivalSeconds: Double
    public var deviceFirstSampleSeconds: Double?
    public var deviceLastSampleSeconds: Double?
    public var sampleCount: Int
    public var packetSequence: Int64?
    public init(streamID: String, hostArrivalSeconds: Double, deviceFirstSampleSeconds: Double? = nil,
                deviceLastSampleSeconds: Double? = nil, sampleCount: Int, packetSequence: Int64? = nil) {
        self.streamID = streamID; self.hostArrivalSeconds = hostArrivalSeconds
        self.deviceFirstSampleSeconds = deviceFirstSampleSeconds; self.deviceLastSampleSeconds = deviceLastSampleSeconds
        self.sampleCount = sampleCount; self.packetSequence = packetSequence
    }
}

public enum MarkerKind: String, Codable, Sendable {
    case tapSequence, segmentStart, segmentEnd, operatorNote
}

public struct Marker: Codable, Sendable, Equatable {
    public var id: String
    public var kind: MarkerKind
    public var timeSeconds: Double
    public var clock: ClockID
    public var streamID: String?
    public var label: String
    public init(id: String, kind: MarkerKind, timeSeconds: Double, clock: ClockID, streamID: String? = nil, label: String) {
        self.id = id; self.kind = kind; self.timeSeconds = timeSeconds; self.clock = clock
        self.streamID = streamID; self.label = label
    }
}

/// Two clocks read back-to-back. `readSpreadSeconds` bounds how far apart the reads were.
public struct ClockObservation: Codable, Sendable, Equatable {
    public var clockA: ClockID
    public var timeA: Double
    public var clockB: ClockID
    public var timeB: Double
    public var readSpreadSeconds: Double
    public var note: String
    public init(clockA: ClockID, timeA: Double, clockB: ClockID, timeB: Double, readSpreadSeconds: Double, note: String) {
        self.clockA = clockA; self.timeA = timeA; self.clockB = clockB; self.timeB = timeB
        self.readSpreadSeconds = readSpreadSeconds; self.note = note
    }
}

public enum QualityKind: String, Codable, Sendable {
    case droppedFrame, timingGap, captureInterrupted, captureResumed, cameraConfiguration, runtimeError,
         thermalWarning, invalidFrame, disconnected, reconnected, settingChanged, operatorNote
}

public struct QualityEvent: Codable, Sendable {
    public var sourceID: String
    /// When set, `timeSeconds` is on that stream's clock; otherwise time is host monotonic or absent.
    public var streamID: String?
    public var kind: QualityKind
    public var timeSeconds: Double?
    public var message: String
    public init(sourceID: String, streamID: String? = nil, kind: QualityKind, timeSeconds: Double?, message: String) {
        self.sourceID = sourceID; self.streamID = streamID; self.kind = kind
        self.timeSeconds = timeSeconds; self.message = message
    }
}

public struct VendorIntervals: Codable, Sendable {
    public var sourceID: String
    public var streamID: String?
    public var valuesMs: [Double]
    /// Index of the notification/packet each value arrived in (same order as valuesMs). Lets
    /// analysis split sequences where a notification was lost. Arrival times live in transport.
    public var notificationIndex: [Int]?
    /// Only present when genuine beat event times exist. Never populate from BLE arrival time.
    public var beatTimesSeconds: [Double]?
    public var clock: ClockID?
    public var version: String?
    public init(sourceID: String, streamID: String? = nil, valuesMs: [Double], notificationIndex: [Int]? = nil,
                beatTimesSeconds: [Double]? = nil, clock: ClockID? = nil, version: String? = nil) {
        self.sourceID = sourceID; self.streamID = streamID; self.valuesMs = valuesMs
        self.notificationIndex = notificationIndex; self.beatTimesSeconds = beatTimesSeconds
        self.clock = clock; self.version = version
    }
}

public struct DerivedBeats: Codable, Sendable {
    public var sourceStreamID: String
    public var beatTimesSeconds: [Double]
    public var fiducial: String               // e.g. "ecg_r_peak", "ppg_foot_tangent", "ppg_systolic_peak"
    public var confidence: [Double]?          // per beat, 0...1, same order
    public var algorithm: String
    public var methodParameters: [String: String]
    public var flags: [String]
    public init(sourceStreamID: String, beatTimesSeconds: [Double], fiducial: String, confidence: [Double]? = nil,
                algorithm: String, methodParameters: [String: String] = [:], flags: [String] = []) {
        self.sourceStreamID = sourceStreamID; self.beatTimesSeconds = beatTimesSeconds; self.fiducial = fiducial
        self.confidence = confidence; self.algorithm = algorithm; self.methodParameters = methodParameters; self.flags = flags
    }
}

public struct ClockMapping: Codable, Sendable {
    public var source: ClockID
    public var target: ClockID
    /// target = offsetSeconds + scale * source
    public var offsetSeconds: Double
    public var scale: Double
    public var uncertaintySeconds: Double
    public var method: String
    public var supportingMarkerIDs: [String]
    public var residualSDSeconds: Double?
    public init(source: ClockID, target: ClockID, offsetSeconds: Double, scale: Double, uncertaintySeconds: Double,
                method: String, supportingMarkerIDs: [String] = [], residualSDSeconds: Double? = nil) {
        self.source = source; self.target = target; self.offsetSeconds = offsetSeconds; self.scale = scale
        self.uncertaintySeconds = uncertaintySeconds; self.method = method
        self.supportingMarkerIDs = supportingMarkerIDs; self.residualSDSeconds = residualSDSeconds
    }
}

public struct CaptureProtocolRecord: Codable, Sendable {
    public var name: String
    public var posture: String?
    public var breathing: String?
    public var targetDurationSeconds: Double?
    public var operatorNote: String?
    public init(name: String, posture: String? = nil, breathing: String? = nil,
                targetDurationSeconds: Double? = nil, operatorNote: String? = nil) {
        self.name = name; self.posture = posture; self.breathing = breathing
        self.targetDurationSeconds = targetDurationSeconds; self.operatorNote = operatorNote
    }
    /// Use when the operator gave no protocol: never invent posture or breathing.
    public static let unspecified = CaptureProtocolRecord(name: "unspecified")
}

public struct RunEnvironment: Codable, Sendable, Equatable {
    public var deviceModel: String       // hardware identifier, e.g. "iPhone15,3"
    public var osVersion: String
    public var appVersion: String
    public var appBuild: String
    public init(deviceModel: String, osVersion: String, appVersion: String, appBuild: String) {
        self.deviceModel = deviceModel; self.osVersion = osVersion; self.appVersion = appVersion; self.appBuild = appBuild
    }
}

public struct ValidationSession: Codable, Sendable {
    public static let currentSchema = 3
    public var schemaVersion: Int
    public var id: String
    public var recordedUTC: String
    public var sourceApp: String
    public var environment: RunEnvironment?
    public var protocolRecord: CaptureProtocolRecord
    public var sources: [SourceDescriptor]
    public var rawStreams: [RawStream]
    public var transport: [TransportRecord]
    public var markers: [Marker]
    public var clockObservations: [ClockObservation]
    public var qualityEvents: [QualityEvent]
    public var vendorIntervals: [VendorIntervals]
    public var derivedBeats: [DerivedBeats]
    public var clockMappings: [ClockMapping]

    public init(id: String, recordedUTC: String, sourceApp: String, environment: RunEnvironment? = nil,
                protocolRecord: CaptureProtocolRecord, sources: [SourceDescriptor], rawStreams: [RawStream],
                transport: [TransportRecord] = [], markers: [Marker] = [], clockObservations: [ClockObservation] = [],
                qualityEvents: [QualityEvent] = [], vendorIntervals: [VendorIntervals] = [],
                derivedBeats: [DerivedBeats] = [], clockMappings: [ClockMapping] = []) {
        self.schemaVersion = Self.currentSchema; self.id = id; self.recordedUTC = recordedUTC
        self.sourceApp = sourceApp; self.environment = environment; self.protocolRecord = protocolRecord
        self.sources = sources; self.rawStreams = rawStreams; self.transport = transport; self.markers = markers
        self.clockObservations = clockObservations; self.qualityEvents = qualityEvents
        self.vendorIntervals = vendorIntervals; self.derivedBeats = derivedBeats; self.clockMappings = clockMappings
    }

    public func validate() throws {
        guard schemaVersion == Self.currentSchema else { throw ContractError.invalid("unsupported session schema \(schemaVersion)") }
        guard !id.isEmpty, !sourceApp.isEmpty else { throw ContractError.invalid("missing session ID or sourceApp") }
        let sourceIDs = sources.map(\.id)
        guard !sourceIDs.contains(""), !sourceIDs.contains("host"), sourceIDs.count == Set(sourceIDs).count
        else { throw ContractError.invalid("empty, reserved or duplicate source ID") }
        let known = Set(sourceIDs)
        func clockKnown(_ c: ClockID) -> Bool { c.domain == .hostMonotonic ? c == .host : known.contains(c.sourceID) }
        let streamIDs = rawStreams.map(\.id)
        guard streamIDs.count == Set(streamIDs).count else { throw ContractError.invalid("duplicate stream ID") }
        let streamSet = Set(streamIDs)
        for stream in rawStreams {
            guard known.contains(stream.sourceID) else { throw ContractError.invalid("stream \(stream.id) has unknown source") }
            try stream.validate()
        }
        var lastArrival: [String: Double] = [:]
        for r in transport {
            guard streamSet.contains(r.streamID), r.hostArrivalSeconds.isFinite, r.sampleCount >= 0,
                  r.deviceFirstSampleSeconds?.isFinite ?? true, r.deviceLastSampleSeconds?.isFinite ?? true
            else { throw ContractError.invalid("invalid transport record") }
            if let f = r.deviceFirstSampleSeconds, let l = r.deviceLastSampleSeconds, l < f {
                throw ContractError.invalid("transport record device times reversed")
            }
            if let prev = lastArrival[r.streamID], r.hostArrivalSeconds < prev {
                throw ContractError.invalid("transport arrivals out of order for \(r.streamID)")
            }
            lastArrival[r.streamID] = r.hostArrivalSeconds
        }
        let markerIDs = markers.map(\.id)
        guard markerIDs.count == Set(markerIDs).count else { throw ContractError.invalid("duplicate marker ID") }
        for m in markers {
            guard !m.id.isEmpty, m.timeSeconds.isFinite, clockKnown(m.clock),
                  m.streamID.map(streamSet.contains) ?? true
            else { throw ContractError.invalid("invalid marker \(m.id)") }
        }
        for o in clockObservations {
            guard clockKnown(o.clockA), clockKnown(o.clockB), o.timeA.isFinite, o.timeB.isFinite,
                  o.readSpreadSeconds.isFinite, o.readSpreadSeconds >= 0
            else { throw ContractError.invalid("invalid clock observation") }
        }
        for e in qualityEvents {
            guard known.contains(e.sourceID), e.timeSeconds?.isFinite ?? true,
                  e.streamID.map(streamSet.contains) ?? true
            else { throw ContractError.invalid("invalid quality event") }
        }
        for v in vendorIntervals {
            guard known.contains(v.sourceID), v.valuesMs.allSatisfy({ $0.isFinite && $0 > 0 }),
                  v.streamID.map(streamSet.contains) ?? true
            else { throw ContractError.invalid("invalid vendor interval series") }
            if let idx = v.notificationIndex {
                guard idx.count == v.valuesMs.count, zip(idx.dropFirst(), idx).allSatisfy({ $0 >= $1 })
                else { throw ContractError.invalid("vendor notification index must match values and not decrease") }
            }
            if let times = v.beatTimesSeconds {
                guard let c = v.clock, clockKnown(c), times.count == v.valuesMs.count,
                      times.allSatisfy(\.isFinite), zip(times.dropFirst(), times).allSatisfy({ $0 > $1 })
                else { throw ContractError.invalid("invalid vendor beat-event times") }
            }
        }
        for d in derivedBeats {
            guard streamSet.contains(d.sourceStreamID), !d.fiducial.isEmpty, d.beatTimesSeconds.allSatisfy(\.isFinite),
                  zip(d.beatTimesSeconds.dropFirst(), d.beatTimesSeconds).allSatisfy({ $0 > $1 })
            else { throw ContractError.invalid("invalid derived beats") }
            if let c = d.confidence {
                guard c.count == d.beatTimesSeconds.count, c.allSatisfy({ $0.isFinite && (0...1).contains($0) })
                else { throw ContractError.invalid("invalid derived beat confidence") }
            }
        }
        let markerSet = Set(markerIDs)
        for c in clockMappings {
            guard clockKnown(c.source), clockKnown(c.target), c.source != c.target,
                  c.offsetSeconds.isFinite, c.scale.isFinite, c.scale > 0,
                  c.uncertaintySeconds.isFinite, c.uncertaintySeconds >= 0,
                  c.supportingMarkerIDs.allSatisfy(markerSet.contains)
            else { throw ContractError.invalid("invalid clock mapping") }
        }
    }
}

public enum ContractError: Error, LocalizedError {
    case invalid(String)
    public var errorDescription: String? {
        switch self { case let .invalid(message): return "Reflex validation data error: \(message)" }
    }
}

/// Everything one live capture produced. Multi-source and multi-stream (H10: ECG + ACC + RR).
public struct CaptureResult: Sendable {
    public var sources: [SourceDescriptor]
    public var streams: [RawStream]
    public var transport: [TransportRecord]
    public var markers: [Marker]
    public var clockObservations: [ClockObservation]
    public var events: [QualityEvent]
    public var vendorIntervals: [VendorIntervals]
    public var recordedUTC: String
    public init(sources: [SourceDescriptor], streams: [RawStream], transport: [TransportRecord] = [],
                markers: [Marker] = [], clockObservations: [ClockObservation] = [], events: [QualityEvent] = [],
                vendorIntervals: [VendorIntervals] = [], recordedUTC: String) {
        self.sources = sources; self.streams = streams; self.transport = transport; self.markers = markers
        self.clockObservations = clockObservations; self.events = events
        self.vendorIntervals = vendorIntervals; self.recordedUTC = recordedUTC
    }
    /// Merge several sources' results into one (e.g. camera + H10 recorded together).
    public static func merged(_ parts: [CaptureResult], recordedUTC: String) -> CaptureResult {
        CaptureResult(sources: parts.flatMap(\.sources), streams: parts.flatMap(\.streams),
                      transport: parts.flatMap(\.transport), markers: parts.flatMap(\.markers),
                      clockObservations: parts.flatMap(\.clockObservations), events: parts.flatMap(\.events),
                      vendorIntervals: parts.flatMap(\.vendorIntervals), recordedUTC: recordedUTC)
    }
}

/// Live events a source emits while running (for live UI and durable writers).
public enum CaptureEvent: Sendable {
    case samples(streamID: String, [RawSample])
    case transport(TransportRecord)
    case quality(QualityEvent)
    case marker(Marker)
    case vendorIntervals(VendorIntervals)
    case ended
}

/// Live acquisition sources (camera, H10, rings) implement this. Importers build a
/// ValidationSession directly instead. `prepare` covers permission, pairing/connection and
/// feature discovery; `start` begins acquisition; `stop` returns everything captured,
/// including partial data after an interruption.
/// `events` is a fresh, SINGLE-consumer stream per recording (read it after `start`), finished
/// on stop. A live UI and a durable writer must share one consumer that fans out.
public protocol ValidationCaptureSource: AnyObject {
    var descriptor: SourceDescriptor { get }
    var events: AsyncStream<CaptureEvent> { get }
    func prepare() async throws
    func start() async throws
    func stop() async throws -> CaptureResult
}
