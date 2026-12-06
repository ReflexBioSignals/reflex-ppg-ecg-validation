import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UIKit
import ReflexValidationCore

// iPhone fingertip contact-PPG acquisition — M1.1 (revised after M0/M1 review, 25 Oct 2026).
// NOT YET COMPILED against the iOS SDK: verify in Xcode on a physical iPhone.
//
// Changes from M1:
//  - Explicit activeFormat for the target fps; the device's actual frame duration is read back.
//  - Torch on after startRunning, re-applied after interruptions.
//  - Exposure, white balance and focus locked after a settle period, using the device's own
//    completion timestamp to mark the first locked frame (same clock as frame PTS).
//  - Per-frame exposure time and ISO from the EXIF attachment.
//  - Central 80% ROI at stride 2 (16x more pixels than M1); per-channel clipping; 3x3 red grid.
//  - Dropped frames advance the sequence and record AVFoundation's reason.
//  - Clock observations (capture sync clock vs host clock) at start and stop, for M2 alignment.
//  - Idle timer disabled while recording (Auto-Lock would otherwise end every rest recording).
//  - Lock generation guard, runtime-error and thermal handling, single-flight stop.
//  - Fresh single-consumer event stream per recording, finished on stop.

final class CameraPPGSource: NSObject, ObservableObject, ValidationCaptureSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    // MARK: published UI state (main thread)
    @Published private(set) var isRecording = false
    @Published private(set) var status = "Ready"
    @Published private(set) var frameCount = 0
    @Published private(set) var preview: [RawSample] = []
    @Published private(set) var configuredFPS: Double = 0
    @Published private(set) var achievedFPS: Double = 0
    @Published private(set) var liveSNR: Double?
    @Published private(set) var exposureLocked = false

    // MARK: settings (set before start)
    var requestedFPS: Int = 60
    var torchLevel: Float = 0.15
    var settleSeconds: Double = 3.0
    var recordGrid = true
    var onAutomaticStop: ((Result<CaptureResult, Error>) -> Void)?

    static let sourceID = "iphone-camera"
    static let rgbStreamID = "iphone-camera-rgb"
    static let gridStreamID = "iphone-camera-red-grid3x3"
    static let clock = ClockID(.cameraPresentation, sourceID: sourceID)

    var descriptor: SourceDescriptor {
        SourceDescriptor(id: Self.sourceID, manufacturer: "Apple", model: "\(RunInfo.deviceModel) back wide-angle camera",
                         modality: "fingertip contact PPG", placement: "finger over rear lens and torch")
    }

    // MARK: event stream (v3 protocol): a fresh single-consumer stream per recording
    private let streamLock = NSLock()
    private var currentEvents: AsyncStream<CaptureEvent> = AsyncStream { $0.finish() }
    private var eventContinuation: AsyncStream<CaptureEvent>.Continuation?   // sampleQueue after creation
    var events: AsyncStream<CaptureEvent> { streamLock.lock(); defer { streamLock.unlock() }; return currentEvents }

    // MARK: queues and state
    private let sessionQueue = DispatchQueue(label: "reflex.validation.camera.session")
    private let sampleQueue = DispatchQueue(label: "reflex.validation.camera.samples", qos: .userInitiated)
    private let analysisQueue = DispatchQueue(label: "reflex.validation.camera.analysis", qos: .utility)

    // sessionQueue only
    private var session: AVCaptureSession?
    private var cameraDevice: AVCaptureDevice?
    private var configuration: [String: String] = [:]
    private var startedUTC = ""
    private var stopping = false
    private var generation = 0
    private var observers: [NSObjectProtocol] = []
    private var sessionObservers: [NSObjectProtocol] = []

    // sampleQueue only (frame data, quality log, clock observations)
    private var samples: [RawSample] = []
    private var gridSamples: [RawSample] = []
    private var qualityLog: [QualityEvent] = []
    private var observations: [ClockObservation] = []
    private var recordingActive = false
    private var frameSequence: Int64 = 0
    private var streamFPS: Double = 30

    static let channels = [ChannelSpec("red_mean", unit: "counts_8bit", kind: .opticalIntensity),
                           ChannelSpec("green_mean", unit: "counts_8bit", kind: .opticalIntensity),
                           ChannelSpec("blue_mean", unit: "counts_8bit", kind: .opticalIntensity)]
    static let attributes = [ChannelSpec("exposure_s", unit: "s", kind: .other),
                             ChannelSpec("iso", unit: "iso", kind: .other),
                             ChannelSpec("clip_frac_r", unit: "fraction", kind: .other),
                             ChannelSpec("clip_frac_g", unit: "fraction", kind: .other),
                             ChannelSpec("clip_frac_b", unit: "fraction", kind: .other),
                             ChannelSpec("dark_frac_r", unit: "fraction", kind: .other)]
    static let gridChannels = (0..<9).map { ChannelSpec("red_cell\($0 / 3)\($0 % 3)", unit: "counts_8bit", kind: .opticalIntensity) }

    override init() {
        super.init()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.respondToThermalState()
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.automaticStop(.captureInterrupted, "App entered background; saving partial recording")
        })
    }

    deinit { (observers + sessionObservers).forEach { NotificationCenter.default.removeObserver($0) } }

    // MARK: ValidationCaptureSource

    func prepare() async throws {
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        guard allowed else { throw CameraError.permissionDenied }
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious && thermal != .critical else { throw CameraError.tooHot }
    }

    func start() async throws {
        let target = requestedFPS, torch = torchLevel, settle = settleSeconds
        // New event stream for this recording.
        var made: AsyncStream<CaptureEvent>.Continuation!
        let stream = AsyncStream<CaptureEvent>(bufferingPolicy: .bufferingNewest(512)) { made = $0 }
        let continuation: AsyncStream<CaptureEvent>.Continuation = made
        streamLock.lock(); currentEvents = stream; streamLock.unlock()

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                guard self.session == nil else { cont.resume(throwing: CameraError.alreadyRunning); return }
                // Clear logs BEFORE configure, so configuration events are kept.
                self.sampleQueue.sync {
                    self.samples = []; self.gridSamples = []; self.qualityLog = []; self.observations = []
                    self.frameSequence = 0; self.recordingActive = false
                    self.eventContinuation = continuation
                }
                do {
                    try self.configure(targetFPS: target)
                    self.generation += 1
                    let gen = self.generation
                    self.startedUTC = SessionIO.nowUTC()
                    self.stopping = false
                    let fps = Double(self.configuration["configuredFPS"] ?? "") ?? Double(target)
                    self.sampleQueue.sync { self.streamFPS = fps; self.recordingActive = true }
                    self.session?.startRunning()
                    guard self.session?.isRunning == true else { throw CameraError.startFailed }
                    self.readBackFrameDuration()
                    self.applyTorch(level: torch)
                    self.recordClockObservation(note: "start")
                    self.log(.cameraConfiguration, "Requested \(target) fps; device frame duration \(self.configuration["deviceFrameDuration_s"] ?? "?") s; format \(self.configuration["format"] ?? "?"); torch \(self.configuration["torchLevel"] ?? "off"). Exposure/WB/focus lock after \(settle) s.")
                    self.sessionQueue.asyncAfter(deadline: .now() + settle) { self.lockExposure(generation: gen) }
                    DispatchQueue.main.async {
                        UIApplication.shared.isIdleTimerDisabled = true        // Auto-Lock would end the recording
                        self.frameCount = 0; self.configuredFPS = fps; self.achievedFPS = 0
                        self.liveSNR = nil; self.exposureLocked = false
                        self.isRecording = true; self.status = "Settling exposure…"
                    }
                    cont.resume()
                } catch {
                    self.shutdownSession()
                    self.sampleQueue.sync { self.eventContinuation?.finish(); self.eventContinuation = nil }
                    DispatchQueue.main.async { self.status = error.localizedDescription }
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func stop() async throws -> CaptureResult {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CaptureResult, Error>) in
            stopInternal { cont.resume(with: $0) }
        }
    }

    // MARK: configuration (sessionQueue)

    /// Smallest format whose frame-rate ranges include `fps`.
    private func chooseFormat(_ device: AVCaptureDevice, fps: Double) -> AVCaptureDevice.Format? {
        let candidates = device.formats.filter { f in
            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && $0.maxFrameRate >= fps }
        }
        return candidates.min { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return Int(da.width) * Int(da.height) < Int(db.width) * Int(db.height)
        }
    }

    private func configure(targetFPS: Int) throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        else { throw CameraError.cameraUnavailable }
        let input = try AVCaptureDeviceInput(device: device)
        let captureSession = AVCaptureSession()
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }
        guard captureSession.canAddInput(input) else { throw CameraError.configurationFailed }
        captureSession.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        guard captureSession.canAddOutput(output) else { throw CameraError.configurationFailed }
        captureSession.addOutput(output)

        var chosen: (Double, AVCaptureDevice.Format)?
        for fps in [Double(targetFPS), 30] {
            if let f = chooseFormat(device, fps: fps) { chosen = (fps, f); break }
        }
        guard let (fps, format) = chosen else { throw CameraError.frameRateUnsupported }
        try device.lockForConfiguration()
        device.activeFormat = format                       // session switches to input-priority
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        device.unlockForConfiguration()

        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        configuration = ["format": "\(dims.width)x\(dims.height)", "targetFPS": "\(targetFPS)", "configuredFPS": "\(fps)",
                         "roi": "central 80% x 80%, stride 2", "pixelFormat": "32BGRA", "deviceModel": RunInfo.deviceModel]
        if Double(targetFPS) != fps {
            log(.cameraConfiguration, "Target \(targetFPS) fps not supported by any format; fell back to \(fps) fps")
        }
        session = captureSession
        cameraDevice = device
        installSessionObservers(captureSession)
    }

    /// Record what the device actually runs at, not what was requested.
    private func readBackFrameDuration() {
        guard let d = cameraDevice else { return }
        let minD = CMTimeGetSeconds(d.activeVideoMinFrameDuration), maxD = CMTimeGetSeconds(d.activeVideoMaxFrameDuration)
        configuration["deviceFrameDuration_s"] = String(format: "%.6f-%.6f", minD, maxD)
        let dims = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
        configuration["activeFormat"] = "\(dims.width)x\(dims.height)"
        if minD > 0, abs(1 / minD - (Double(configuration["configuredFPS"] ?? "") ?? 0)) > 0.5 {
            log(.cameraConfiguration, String(format: "Device reset frame duration: running at %.2f fps", 1 / minD))
        }
    }

    private func applyTorch(level: Float) {
        guard let device = cameraDevice, device.hasTorch, device.isTorchModeSupported(.on) else {
            configuration["torchLevel"] = "unavailable"; return
        }
        do {
            try device.lockForConfiguration()
            try device.setTorchModeOn(level: min(level, AVCaptureDevice.maxAvailableTorchLevel))
            device.unlockForConfiguration()
            configuration["torchLevel"] = String(format: "%.2f", device.torchLevel)
        } catch {
            configuration["torchLevel"] = "failed"
            log(.cameraConfiguration, "Torch could not be enabled: \(error.localizedDescription)")
        }
    }

    /// After the settle period, freeze exposure, white balance and focus at their current values,
    /// so the camera stops adapting to the pulse it measures. The exposure completion handler
    /// gives the PTS of the first frame captured with the lock applied.
    private func lockExposure(generation gen: Int) {
        guard gen == generation, let device = cameraDevice else { return }      // stale timer from an earlier recording
        guard session?.isRunning == true else {
            log(.cameraConfiguration, "Exposure NOT locked: session not running at lock time (interrupted?)")
            return
        }
        do {
            try device.lockForConfiguration()
            var locked: [String] = []
            if device.isExposureModeSupported(.custom) {
                device.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration,
                                             iso: AVCaptureDevice.currentISO) { [weak self] syncTime in
                    let pts = CMTimeGetSeconds(syncTime)
                    self?.log(.settingChanged, "Exposure locked; first locked frame at this PTS. Earlier frames are pre-lock.",
                              time: pts.isFinite ? pts : nil)
                    DispatchQueue.main.async { self?.exposureLocked = true; self?.status = "Recording (exposure locked)" }
                }
                locked.append("exposure(custom)")
            } else if device.isExposureModeSupported(.locked) {
                device.exposureMode = .locked; locked.append("exposure")
                DispatchQueue.main.async { self.exposureLocked = true; self.status = "Recording (exposure locked)" }
            }
            if device.isWhiteBalanceModeSupported(.locked) {
                device.setWhiteBalanceModeLocked(with: AVCaptureDevice.currentWhiteBalanceGains, completionHandler: nil)
                locked.append("whiteBalance")
            }
            if device.isFocusModeSupported(.locked) {
                device.setFocusModeLocked(lensPosition: AVCaptureDevice.currentLensPosition, completionHandler: nil)
                locked.append("focus")
            }
            device.unlockForConfiguration()
            let g = device.deviceWhiteBalanceGains
            configuration["locked"] = locked.joined(separator: ",")
            configuration["lockedExposure_s"] = String(format: "%.6f", CMTimeGetSeconds(device.exposureDuration))
            configuration["lockedISO"] = String(format: "%.1f", device.iso)
            configuration["lockedWBGains"] = String(format: "%.3f,%.3f,%.3f", g.redGain, g.greenGain, g.blueGain)
            configuration["lockedLensPosition"] = String(format: "%.3f", device.lensPosition)
            log(.cameraConfiguration, "Locked \(locked.joined(separator: ", ")): exposure \(configuration["lockedExposure_s"] ?? "?") s, ISO \(configuration["lockedISO"] ?? "?"), WB gains \(configuration["lockedWBGains"] ?? "?")")
        } catch {
            log(.cameraConfiguration, "Exposure lock failed: \(error.localizedDescription)")
        }
    }

    private func installSessionObservers(_ s: AVCaptureSession) {
        let nc = NotificationCenter.default
        sessionObservers.append(nc.addObserver(forName: .AVCaptureSessionWasInterrupted, object: s, queue: nil) { [weak self] n in
            let reason = (n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            self?.log(.captureInterrupted, "AVCaptureSession interrupted (reason \(reason.map(String.init) ?? "unknown"))")
        })
        sessionObservers.append(nc.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: s, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.log(.captureResumed, "AVCaptureSession interruption ended; re-applying torch")
            self.sessionQueue.async {                       // the torch usually goes off during an interruption
                let level = Float(self.configuration["torchLevel"] ?? "") ?? self.torchLevel
                self.applyTorch(level: level)
                self.log(.settingChanged, "Torch after resume: \(self.configuration["torchLevel"] ?? "?")")
            }
        })
        sessionObservers.append(nc.addObserver(forName: .AVCaptureSessionRuntimeError, object: s, queue: nil) { [weak self] n in
            let err = n.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.automaticStop(.runtimeError, "AVCaptureSession runtime error: \(err?.localizedDescription ?? "unknown"); saving partial recording")
        })
    }

    // MARK: clocks

    /// Read the capture sync clock between two host-clock reads.
    private func recordClockObservation(note: String) {
        guard let sync = session?.synchronizationClock else {
            log(.cameraConfiguration, "No synchronizationClock; camera PTS cannot be anchored to host time (\(note))")
            return
        }
        let host = CMClockGetHostTimeClock()
        let h1 = CMTimeGetSeconds(CMClockGetTime(host))
        let s = CMTimeGetSeconds(CMClockGetTime(sync))
        let h2 = CMTimeGetSeconds(CMClockGetTime(host))
        let obs = ClockObservation(clockA: Self.clock, timeA: s, clockB: .host, timeB: 0.5 * (h1 + h2),
                                   readSpreadSeconds: h2 - h1, note: "camera sync clock vs CMClockGetHostTimeClock, \(note)")
        sampleQueue.async { self.observations.append(obs) }
    }

    // MARK: stopping

    private func stopInternal(_ completion: @escaping (Result<CaptureResult, Error>) -> Void) {
        sessionQueue.async {
            guard self.session != nil, !self.stopping else {
                DispatchQueue.main.async { completion(.failure(CameraError.notRunning)) }
                return
            }
            self.stopping = true
            self.generation += 1                           // cancels any pending exposure lock
            self.recordClockObservation(note: "stop")
            self.shutdownSession()
            let utc = self.startedUTC, config = self.configuration
            self.sampleQueue.async {
                self.recordingActive = false
                let fps = self.streamFPS
                let stream = RawStream(id: Self.rgbStreamID, sourceID: Self.sourceID, channels: Self.channels,
                                       attributes: Self.attributes, clock: Self.clock, nominalRateHz: fps,
                                       configuration: config, samples: self.samples,
                                       notes: "Mean RGB over central ROI per frame; CMSampleBuffer PTS on the capture sync clock; no images stored.")
                var streams = [stream]
                if self.recordGrid && !self.gridSamples.isEmpty {
                    streams.append(RawStream(id: Self.gridStreamID, sourceID: Self.sourceID, channels: Self.gridChannels,
                                             clock: Self.clock, nominalRateHz: fps, configuration: ["grid": "3x3 over ROI, red mean"],
                                             samples: self.gridSamples))
                }
                var allEvents = self.qualityLog + CameraDiagnostics.gaps(in: stream)
                if let c = CameraDiagnostics.cadence(of: stream) {
                    allEvents.append(QualityEvent(sourceID: Self.sourceID, streamID: stream.id, kind: .cameraConfiguration, timeSeconds: nil,
                        message: String(format: "Achieved %.2f fps (median interval %.2f ms, CV %.3f, p99 %.2f ms); %d timing gaps; %d undelivered frames",
                                        c.achievedRateHz, c.medianIntervalSeconds * 1000, c.intervalCV, c.p99IntervalSeconds * 1000,
                                        c.gapCount, c.sequenceGapCount)))
                }
                if let snr = OpticalQuality.estimateSNR(times: stream.samples.map(\.timeSeconds), values: stream.samples.map { $0.values[0] }) {
                    allEvents.append(QualityEvent(sourceID: Self.sourceID, streamID: stream.id, kind: .cameraConfiguration, timeSeconds: nil,
                        message: String(format: "Red-channel pulse SNR estimate %.1f (screening, +/-20%%)", snr.snr)))
                }
                let result = CaptureResult(sources: [self.descriptor], streams: streams, clockObservations: self.observations,
                                           events: allEvents, recordedUTC: utc)
                self.eventContinuation?.yield(.ended)
                self.eventContinuation?.finish()
                self.eventContinuation = nil
                DispatchQueue.main.async {
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.isRecording = false
                    self.status = "Recorded \(stream.samples.count) frames"
                    completion(.success(result))
                }
            }
        }
    }

    private func shutdownSession() {
        session?.stopRunning()
        if let device = cameraDevice, device.hasTorch, (try? device.lockForConfiguration()) != nil {
            device.torchMode = .off
            device.unlockForConfiguration()
        }
        session = nil; cameraDevice = nil
        sessionObservers.forEach { NotificationCenter.default.removeObserver($0) }
        sessionObservers = []
    }

    private func automaticStop(_ kind: QualityKind, _ message: String) {
        log(kind, message)
        sessionQueue.async {
            guard self.session != nil, !self.stopping else { return }
            self.stopInternal { [weak self] result in self?.onAutomaticStop?(result) }
        }
    }

    private func respondToThermalState() {
        let state = ProcessInfo.processInfo.thermalState
        guard state == .serious || state == .critical else { return }
        automaticStop(.thermalWarning, "iPhone thermal state \(state == .critical ? "critical" : "serious"); stopping capture and torch")
    }

    private func log(_ kind: QualityKind, _ message: String, time: Double? = nil) {
        let e = QualityEvent(sourceID: Self.sourceID, streamID: time == nil ? nil : Self.rgbStreamID,
                             kind: kind, timeSeconds: time, message: message)
        sampleQueue.async {
            self.qualityLog.append(e)
            self.eventContinuation?.yield(.quality(e))
        }
    }

    // MARK: frame delegate (sampleQueue)

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard recordingActive else { return }
        frameSequence += 1                                 // undelivered frame leaves a hole in the sequence
        let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String
        let e = QualityEvent(sourceID: Self.sourceID, streamID: t.isFinite ? Self.rgbStreamID : nil, kind: .droppedFrame,
                             timeSeconds: t.isFinite ? t : nil, message: "Dropped frame: \(reason ?? "reason unknown")")
        qualityLog.append(e)
        eventContinuation?.yield(.quality(e))
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard recordingActive else { return }
        let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard time.isFinite, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            qualityLog.append(QualityEvent(sourceID: Self.sourceID, kind: .invalidFrame, timeSeconds: nil, message: "Missing image buffer or invalid PTS"))
            frameSequence += 1
            return
        }
        if let last = samples.last, time <= last.timeSeconds {
            qualityLog.append(QualityEvent(sourceID: Self.sourceID, streamID: Self.rgbStreamID, kind: .invalidFrame,
                                           timeSeconds: time, message: "Out-of-order/duplicate presentation timestamp; frame not stored"))
            frameSequence += 1
            return
        }
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { frameSequence += 1; return }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixel),
              CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA else { frameSequence += 1; return }
        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixel)
        let px = base.assumingMemoryBound(to: UInt8.self)

        // Central 80% x 80%, every 2nd pixel each way. Finger-diffused light carries the same pulse
        // in every pixel, so averaging more of them lowers noise (the limiting factor for timing).
        let x0 = width / 10, x1 = width - width / 10, y0 = height / 10, y1 = height - height / 10
        let cw = max(1, (x1 - x0 + 2) / 3), ch = max(1, (y1 - y0 + 2) / 3)
        var rs = 0, gs = 0, bs = 0, clipR = 0, clipG = 0, clipB = 0, darkR = 0, n = 0
        var cellSum = (0, 0, 0, 0, 0, 0, 0, 0, 0)            // fixed-size accumulators: no array bounds checks
        var cellN = (0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &cellSum) { sumRaw in
            withUnsafeMutableBytes(of: &cellN) { nRaw in
                let sum = sumRaw.bindMemory(to: Int.self), cnt = nRaw.bindMemory(to: Int.self)
                var y = y0
                while y < y1 {
                    let row = px + y * rowBytes
                    let cy = min(2, (y - y0) / ch) * 3
                    var x = x0
                    while x < x1 {
                        let p = row + x * 4
                        let b = Int(p[0]), g = Int(p[1]), r = Int(p[2])
                        rs &+= r; gs &+= g; bs &+= b
                        if r >= 250 { clipR &+= 1 }
                        if g >= 250 { clipG &+= 1 }
                        if b >= 250 { clipB &+= 1 }
                        if r <= 10 { darkR &+= 1 }
                        let k = cy + min(2, (x - x0) / cw)
                        sum[k] &+= r; cnt[k] &+= 1
                        n &+= 1
                        x += 2
                    }
                    y += 2
                }
            }
        }
        guard n > 0 else { frameSequence += 1; return }
        let dn = Double(n)
        let (exposure, iso) = Self.exifExposure(sampleBuffer)
        samples.append(RawSample(timeSeconds: time, sequence: frameSequence,
                                 values: [Double(rs) / dn, Double(gs) / dn, Double(bs) / dn],
                                 attributes: [exposure, iso, Double(clipR) / dn, Double(clipG) / dn, Double(clipB) / dn, Double(darkR) / dn]))
        if recordGrid {
            let sums = [cellSum.0, cellSum.1, cellSum.2, cellSum.3, cellSum.4, cellSum.5, cellSum.6, cellSum.7, cellSum.8]
            let ns = [cellN.0, cellN.1, cellN.2, cellN.3, cellN.4, cellN.5, cellN.6, cellN.7, cellN.8]
            gridSamples.append(RawSample(timeSeconds: time, sequence: frameSequence,
                                         values: (0..<9).map { ns[$0] > 0 ? Double(sums[$0]) / Double(ns[$0]) : 0 }))
        }
        frameSequence += 1

        if samples.count % 10 == 0 {
            let count = samples.count
            let tail = Array(samples.suffix(240))
            eventContinuation?.yield(.samples(streamID: Self.rgbStreamID, Array(samples.suffix(10))))
            var achieved = 0.0
            if tail.count > 20, let f = tail.first, let l = tail.last, l.timeSeconds > f.timeSeconds {
                achieved = Double(tail.count - 1) / (l.timeSeconds - f.timeSeconds)
            }
            DispatchQueue.main.async { self.frameCount = count; self.preview = tail; self.achievedFPS = achieved }
        }
        if samples.count % 120 == 0 {                       // live SNR over the last ~20 s, off the frame queue
            let window = Array(samples.suffix(Int(20 * streamFPS)))
            analysisQueue.async {
                let snr = OpticalQuality.estimateSNR(times: window.map(\.timeSeconds), values: window.map { $0.values[0] })?.snr
                DispatchQueue.main.async { self.liveSNR = snr }
            }
        }
    }

    /// Per-frame exposure time (s) and ISO from the sample buffer's EXIF attachment, if present.
    private static func exifExposure(_ sb: CMSampleBuffer) -> (Double?, Double?) {
        guard let exif = CMGetAttachment(sb, key: kCGImagePropertyExifDictionary, attachmentModeOut: nil) as? NSDictionary
        else { return (nil, nil) }
        let exposure = (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue
        return (exposure, iso)
    }
}

/// Device and build facts for RunEnvironment.
enum RunInfo {
    static var deviceModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
    static var environment: RunEnvironment {
        RunEnvironment(deviceModel: deviceModel, osVersion: UIDevice.current.systemVersion,
                       appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
                       appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?")
    }
}

enum CameraError: Error, LocalizedError {
    case permissionDenied, cameraUnavailable, configurationFailed, frameRateUnsupported, startFailed, alreadyRunning, notRunning, tooHot
    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Camera permission denied. Enable it in iPhone Settings."
        case .cameraUnavailable: return "Rear camera unavailable"
        case .configurationFailed: return "Unable to configure camera session"
        case .frameRateUnsupported: return "No camera format provides the requested frame rate or 30 fps"
        case .startFailed: return "Camera capture did not start"
        case .alreadyRunning: return "Capture is already running"
        case .notRunning: return "Capture is not running"
        case .tooHot: return "iPhone is too warm to start the torch. Let it cool and try again."
        }
    }
}
