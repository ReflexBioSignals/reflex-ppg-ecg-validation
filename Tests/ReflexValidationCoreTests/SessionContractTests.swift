import Foundation
import XCTest
@testable import ReflexValidationCore

final class SessionContractTests: XCTestCase {
    static let camClock = ClockID(.cameraPresentation, sourceID: "iphone-camera")
    static let rgb = [ChannelSpec("red_mean", unit: "counts_8bit", kind: .opticalIntensity),
                      ChannelSpec("green_mean", unit: "counts_8bit", kind: .opticalIntensity),
                      ChannelSpec("blue_mean", unit: "counts_8bit", kind: .opticalIntensity)]
    static let attrs = [ChannelSpec("exposure_s", unit: "s", kind: .other), ChannelSpec("iso", unit: "iso", kind: .other),
                        ChannelSpec("clip_frac_r", unit: "fraction", kind: .other)]
    let env = RunEnvironment(deviceModel: "iPhone15,3", osVersion: "18.1", appVersion: "0.2", appBuild: "abc123")

    func cameraResult(count: Int = 120) -> CaptureResult {
        let source = SourceDescriptor(id: "iphone-camera", manufacturer: "Apple", model: "iPhone15,3 back wide",
                                      modality: "fingertip contact PPG")
        let samples = (0..<count).map { i in
            RawSample(timeSeconds: 431234.0 + Double(i) / 30, sequence: Int64(i),
                      values: [200 + sin(Double(i) * 0.2), 80, 60], attributes: [1.0 / 60, 50, 0.02])
        }
        let stream = RawStream(id: "rgb", sourceID: source.id, channels: Self.rgb, attributes: Self.attrs,
                               clock: Self.camClock, nominalRateHz: 30,
                               configuration: ["format": "640x480", "torch": "0.15", "exposureLock": "locked"],
                               samples: samples)
        let anchor = ClockObservation(clockA: Self.camClock, timeA: 431234.0, clockB: .host, timeB: 431234.0004,
                                      readSpreadSeconds: 0.00002, note: "start")
        return CaptureResult(sources: [source], streams: [stream], clockObservations: [anchor],
                             events: [.init(sourceID: source.id, streamID: "rgb", kind: .cameraConfiguration,
                                            timeSeconds: nil, message: "30 fps requested")],
                             recordedUTC: "2026-10-25T00:00:00Z")
    }

    func session(_ r: CaptureResult, _ p: CaptureProtocolRecord = .unspecified) throws -> ValidationSession {
        try SessionIO.session(from: r, protocolRecord: p, environment: env, sourceApp: "test")
    }

    func testRoundTripPreservesEverything() throws {
        let original = try session(cameraResult())
        let back = try SessionIO.decode(SessionIO.encode(original))
        XCTAssertEqual(back.schemaVersion, 3)
        XCTAssertEqual(back.rawStreams[0].samples, original.rawStreams[0].samples)
        XCTAssertEqual(back.rawStreams[0].clock, Self.camClock)
        XCTAssertEqual(back.rawStreams[0].configuration["torch"], "0.15")
        XCTAssertEqual(back.clockObservations, original.clockObservations)
        XCTAssertEqual(back.environment, env)
        XCTAssertEqual(back.protocolRecord.name, "unspecified")
        XCTAssertNil(back.protocolRecord.posture)              // never invented
    }

    func testOldSchemaRejected() throws {
        var s = try session(cameraResult())
        s.schemaVersion = 2
        XCTAssertThrowsError(try SessionIO.encode(s))
    }

    func testVariableFrameTimingRetainedWithoutInterpolation() throws {
        var cap = cameraResult()
        cap.streams[0].samples[17].timeSeconds += 0.008
        let back = try SessionIO.decode(SessionIO.encode(session(cap)))
        let d = back.rawStreams[0].samples[17].timeSeconds - back.rawStreams[0].samples[16].timeSeconds
        XCTAssertEqual(d, 1.0 / 30 + 0.008, accuracy: 1e-6)
    }

    func testOutOfOrderFramesAndBadAttributesRejected() throws {
        var cap = cameraResult()
        cap.streams[0].samples[25].timeSeconds = cap.streams[0].samples[24].timeSeconds
        XCTAssertThrowsError(try session(cap))
        cap = cameraResult()
        cap.streams[0].samples[3].attributes = [0.01, 50]           // wrong attribute count
        XCTAssertThrowsError(try session(cap))
        cap = cameraResult()
        cap.streams[0].samples[3].attributes = [nil, nil, nil]      // unknown is allowed
        XCTAssertNoThrow(try session(cap))
    }

    func testStreamCannotUseAnotherSourcesClock() throws {
        var cap = cameraResult()
        cap.streams[0].clock = ClockID(.device, sourceID: "polar-h10")
        XCTAssertThrowsError(try session(cap))
    }

    func testDroppedFramesVisibleInSequenceAndCadence() throws {
        var cap = cameraResult()
        // a dropped frame: delivered sequence skips 30, and its slot in time is empty
        cap.streams[0].samples.remove(at: 30)
        for i in 30..<cap.streams[0].samples.count { cap.streams[0].samples[i].sequence = Int64(i + 1) }
        let c = try XCTUnwrap(CameraDiagnostics.cadence(of: cap.streams[0]))
        XCTAssertEqual(c.sequenceGapCount, 1)
        XCTAssertEqual(c.gapCount, 1)
        XCTAssertEqual(c.achievedRateHz, 30, accuracy: 1e-6)
        XCTAssertEqual(CameraDiagnostics.gaps(in: cap.streams[0]).count, 1)
    }

    func testCadenceUsesAchievedNotNominalRate() throws {
        var cap = cameraResult()
        cap.streams[0].nominalRateHz = 60                            // asked for 60, got 30
        let c = try XCTUnwrap(CameraDiagnostics.cadence(of: cap.streams[0]))
        XCTAssertEqual(c.achievedRateHz, 30, accuracy: 1e-6)
        XCTAssertEqual(CameraDiagnostics.gaps(in: cap.streams[0]).count, 0)   // v2 would have flagged every frame
    }

    /// The contract must hold an M2 session today: H10 ECG + ACC on the H10 clock, native RR with
    /// notification grouping and no beat times, packet arrivals, tap markers on both clocks and a
    /// mapping that cites them, alongside the camera.
    func testHoldsAnH10PlusCameraSession() throws {
        let h10 = SourceDescriptor(id: "polar-h10", manufacturer: "Polar", model: "H10", modality: "ECG chest strap",
                                   serialPseudonym: "H10-A", firmwareVersion: "3.x")
        let h10Clock = ClockID(.device, sourceID: "polar-h10")
        var ecgSamples: [RawSample] = [], accSamples: [RawSample] = []
        for i in 0..<260 { ecgSamples.append(RawSample(timeSeconds: 845e6 + Double(i) / 130.0, sequence: Int64(i), values: [10])) }
        for i in 0..<400 { accSamples.append(RawSample(timeSeconds: 845e6 + Double(i) / 200.0, sequence: Int64(i), values: [0, 0, 1000])) }
        let accChannels: [ChannelSpec] = [ChannelSpec("acc_x", unit: "mg", kind: .acceleration),
                                          ChannelSpec("acc_y", unit: "mg", kind: .acceleration),
                                          ChannelSpec("acc_z", unit: "mg", kind: .acceleration)]
        let ecg = RawStream(id: "h10-ecg", sourceID: "polar-h10", channels: [ChannelSpec("ecg", unit: "uV", kind: .ecg)],
                            clock: h10Clock, nominalRateHz: 130, samples: ecgSamples)
        let acc = RawStream(id: "h10-acc", sourceID: "polar-h10", channels: accChannels,
                            clock: h10Clock, nominalRateHz: 200, samples: accSamples)
        var transport: [TransportRecord] = []
        for k in 0..<4 {
            let arrival: Double = 431234.6 + Double(k) * 0.56
            let first: Double = 845e6 + Double(k * 73) / 130.0
            let last: Double = 845e6 + Double(k * 73 + 72) / 130.0
            transport.append(TransportRecord(streamID: "h10-ecg", hostArrivalSeconds: arrival,
                                             deviceFirstSampleSeconds: first, deviceLastSampleSeconds: last,
                                             sampleCount: 73, packetSequence: Int64(k)))
        }
        let rr = VendorIntervals(sourceID: "polar-h10", valuesMs: [812, 820, 806, 799], notificationIndex: [0, 0, 1, 2],
                                 version: "Polar HR service")
        let markers = [Marker(id: "tap-start-h10", kind: .tapSequence, timeSeconds: 845e6 + 0.5, clock: h10Clock, streamID: "h10-acc", label: "3 taps"),
                       Marker(id: "tap-start-phone", kind: .tapSequence, timeSeconds: 431234.9, clock: .host, label: "3 taps (CoreMotion)"),
                       Marker(id: "seg-rest", kind: .segmentStart, timeSeconds: 431240, clock: .host, label: "seated rest")]
        let mapping = ClockMapping(source: h10Clock, target: .host, offsetSeconds: 431234.4 - 845e6, scale: 1.000035,
                                   uncertaintySeconds: 0.015, method: "BLE lower envelope; tap check",
                                   supportingMarkerIDs: ["tap-start-h10", "tap-start-phone"], residualSDSeconds: 0.0003)
        let h10Part = CaptureResult(sources: [h10], streams: [ecg, acc], transport: transport, markers: markers,
                                    vendorIntervals: [rr], recordedUTC: "2026-10-25T00:00:00Z")
        var s = try session(.merged([cameraResult(), h10Part], recordedUTC: "2026-10-25T00:00:00Z"),
                            CaptureProtocolRecord(name: "rest+paced", posture: "seated", breathing: "spontaneous then 6/min"))
        s.clockMappings = [mapping]
        let back = try SessionIO.decode(SessionIO.encode(s))
        XCTAssertEqual(back.rawStreams.count, 3)
        XCTAssertEqual(back.transport, transport)
        XCTAssertNil(back.vendorIntervals[0].beatTimesSeconds)
        XCTAssertEqual(back.vendorIntervals[0].notificationIndex ?? [], [0, 0, 1, 2])
        XCTAssertEqual(back.clockMappings[0].source, h10Clock)

        var bad = s; bad.clockMappings[0].supportingMarkerIDs = ["missing"]
        XCTAssertThrowsError(try SessionIO.encode(bad))
        bad = s; bad.transport[2].hostArrivalSeconds = 0                       // arrivals must not go backwards
        XCTAssertThrowsError(try SessionIO.encode(bad))
        bad = s; bad.vendorIntervals[0].notificationIndex = [0, 1, 0, 2]
        XCTAssertThrowsError(try SessionIO.encode(bad))
        bad = s; bad.vendorIntervals[0].beatTimesSeconds = [1, 2, 3, 4]       // times without a clock
        XCTAssertThrowsError(try SessionIO.encode(bad))
        bad = s; bad.markers[0].clock = ClockID(.device, sourceID: "vive-ring")  // unknown device clock
        XCTAssertThrowsError(try SessionIO.encode(bad))
    }

    func testTwoDeviceClocksNeverCollide() throws {
        let ring = SourceDescriptor(id: "vive-ring", manufacturer: "Reflex", model: "Vive", modality: "finger PPG ring")
        let rd = SourceDescriptor(id: "rd-wearable", manufacturer: "Reflex", model: "R&D", modality: "PPG")
        let ppg = [ChannelSpec("ppg_green", unit: "adc", kind: .ppg), ChannelSpec("ppg_ir", unit: "adc", kind: .ppg)]
        func stream(_ id: String, _ src: String) -> RawStream {
            RawStream(id: id, sourceID: src, channels: ppg, clock: ClockID(.device, sourceID: src), nominalRateHz: 25,
                      samples: (0..<10).map { RawSample(timeSeconds: Double($0) / 25, sequence: Int64($0), values: [1, 2]) })
        }
        let r = CaptureResult(sources: [ring, rd], streams: [stream("ring-ppg", "vive-ring"), stream("rd-ppg", "rd-wearable")],
                              recordedUTC: "2026-10-25T00:00:00Z")
        let s = try session(r)
        XCTAssertNotEqual(s.rawStreams[0].clock, s.rawStreams[1].clock)
    }

    func testReservedHostSourceIDRejected() throws {
        var cap = cameraResult()
        cap.sources.append(SourceDescriptor(id: "host", manufacturer: "x", model: "x", modality: "x"))
        XCTAssertThrowsError(try session(cap))
    }
}

final class OpticalQualityTests: XCTestCase {
    struct Case: Decodable { let fps: Int; let trueSNR: Double; let times, values: [Double]; let snr, amplitude, noise: Double }

    /// Swift must reproduce the Python estimator (snr_estimator.py) on its validation frames.
    func testSNRMatchesPythonReference() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "optical_snr_golden", withExtension: "json", subdirectory: "Golden"))
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: url))
        XCTAssertEqual(cases.count, 4)
        for c in cases {
            let e = try XCTUnwrap(OpticalQuality.estimateSNR(times: c.times, values: c.values))
            XCTAssertEqual(e.snr, c.snr, accuracy: 1e-6 * max(1, c.snr), "fps \(c.fps) SNR \(c.trueSNR)")
            XCTAssertEqual(e.noiseSD, c.noise, accuracy: 1e-9 * max(1, c.noise))
            XCTAssertEqual(e.snr / c.trueSNR, 1, accuracy: 0.25, "estimate within 25% of true SNR")
        }
    }

    func testTooShortReturnsNil() {
        XCTAssertNil(OpticalQuality.estimateSNR(times: Array(0..<10).map(Double.init), values: Array(repeating: 1, count: 10)))
    }
}
