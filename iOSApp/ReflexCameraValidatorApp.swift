import SwiftUI
import Charts
import UniformTypeIdentifiers
import ReflexValidationCore

// Revised after M0/M1 review (25 Oct 2026). NOT YET COMPILED: verify in Xcode.
// Changes: v3 async capture API; operator-chosen protocol (never hard-coded); RunEnvironment;
// achieved fps, live SNR and exposure-lock status on screen; detrended live trace.

@main
struct ReflexCameraValidatorApp: App {
    var body: some Scene { WindowGroup { CameraValidationView() } }
}

enum ProtocolChoice: String, CaseIterable, Identifiable {
    case unspecified = "Unspecified", seatedRest = "Seated rest", paced6 = "Paced 6/min", standing = "Standing", qa = "Acquisition QA"
    var id: String { rawValue }
    var record: CaptureProtocolRecord {
        switch self {
        case .unspecified: return .unspecified
        case .seatedRest: return CaptureProtocolRecord(name: "seated rest", posture: "seated", breathing: "spontaneous")
        case .paced6: return CaptureProtocolRecord(name: "paced breathing", posture: "seated", breathing: "paced 6/min (5 s in, 5 s out)")
        case .standing: return CaptureProtocolRecord(name: "standing", posture: "standing", breathing: "spontaneous")
        case .qa: return CaptureProtocolRecord(name: "acquisition QA (torch/fps/ROI test)")
        }
    }
}

struct CameraValidationView: View {
    @StateObject private var camera = CameraPPGSource()
    @State private var desiredFPS = 60
    @State private var torch: Double = 0.15
    @State private var protocolChoice = ProtocolChoice.unspecified
    @State private var operatorNote = ""
    @State private var showImporter = false
    @State private var fileURLs: [URL] = []
    @State private var selected: ValidationSession?
    @State private var summary: SummaryInfo?
    @State private var statusMessage: String?
    @State private var sharedFile: URL?
    @State private var library: SessionLibrary?
    @State private var showDeleteConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Camera recording") {
                    Text("Rest a finger lightly over the rear camera and light. Keep still for the first 3 s while exposure locks. Stop if the phone feels hot. No IBI accuracy is computed here.")
                        .font(.footnote)
                    Picker("Protocol", selection: $protocolChoice) {
                        ForEach(ProtocolChoice.allCases) { Text($0.rawValue).tag($0) }
                    }.disabled(camera.isRecording)
                    TextField("Operator note (optional, no names)", text: $operatorNote).disabled(camera.isRecording)
                    Picker("Requested frames/sec", selection: $desiredFPS) {
                        Text("30").tag(30); Text("60").tag(60); Text("120").tag(120)
                    }.pickerStyle(.segmented).disabled(camera.isRecording)
                    HStack {
                        Text("Torch")
                        Slider(value: $torch, in: 0.05...0.3, step: 0.05).disabled(camera.isRecording)
                        Text(String(format: "%.2f", torch)).monospacedDigit()
                    }
                    HStack {
                        Text(camera.status)
                        Spacer()
                        Text("\(camera.frameCount) frames").monospacedDigit()
                    }.font(.subheadline)
                    if camera.isRecording {
                        Button("Stop and save", role: .destructive) { stopAndSave() }
                    } else {
                        Button("Start camera recording") { startRecording() }
                    }
                    if camera.isRecording {
                        LabeledContent("Configured / achieved fps",
                                       value: String(format: "%.0f / %.1f", camera.configuredFPS, camera.achievedFPS))
                        LabeledContent("Exposure, WB, focus", value: camera.exposureLocked ? "locked" : "settling")
                        LabeledContent("Pulse SNR (screening)", value: camera.liveSNR.map { String(format: "%.1f", $0) } ?? "measuring…")
                    }
                    if camera.preview.count > 30 {
                        Text("Live red channel, 1.5 s moving mean removed (uncalibrated)").font(.caption)
                        Chart(detrended(camera.preview), id: \.0) { point in
                            LineMark(x: .value("Camera PTS", point.0), y: .value("Red", point.1))
                        }.frame(height: 160)
                        if let last = camera.preview.last, let attrs = last.attributes, attrs.count >= 3 {
                            LabeledContent("Red clipping", value: "\(Int(((attrs[2] ?? 0) * 100).rounded()))%")
                        }
                        Text("Aim for SNR ≥ 20 with no clipping. A flat, stepped or clipped trace is not usable.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Saved recordings") {
                    Button("Refresh local library") { refreshFiles() }
                    Button("Import validation session from Files") { showImporter = true }
                    if fileURLs.isEmpty { Text("No stored recordings yet").foregroundStyle(.secondary) }
                    ForEach(fileURLs, id: \.path) { url in
                        Button(url.lastPathComponent) { load(url) }.lineLimit(2).font(.caption)
                    }
                    if let summary { SessionSummary(info: summary) }
                    if selected != nil, let sharedFile {
                        ShareLink("Share selected recording", item: sharedFile)
                        Button("Delete selected recording", role: .destructive) { showDeleteConfirmation = true }
                        Text("Sharing exports timestamped physiological data. Use approved research destinations only.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Reflex Camera Lab")
            .onAppear {
                if library == nil {
                    do { library = try SessionLibrary(); refreshFiles() } catch { statusMessage = error.localizedDescription }
                }
                camera.onAutomaticStop = { result in handleStopped(result) }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let session = try SessionIO.read(from: url)
                    guard let library else { throw AppProblem.libraryNotReady }
                    sharedFile = try library.save(session)
                    select(session); refreshFiles()
                } catch { statusMessage = error.localizedDescription }
            }
            .confirmationDialog("Delete selected recording from this iPhone?", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
                Button("Delete recording", role: .destructive) { deleteSelected() }
                Button("Cancel", role: .cancel) { }
            }
            .alert("Reflex Camera Lab", isPresented: Binding(get: { statusMessage != nil }, set: { if !$0 { statusMessage = nil } })) {
                Button("OK", role: .cancel) { statusMessage = nil }
            } message: { Text(statusMessage ?? "Unknown issue") }
        }
    }

    private func detrended(_ s: [RawSample]) -> [(Double, Double)] {
        let red = s.map { $0.values[0] }
        let w = max(3, Int(1.5 * max(camera.configuredFPS, 30)))
        return s.indices.map { i in
            let lo = max(0, i - w / 2), hi = min(red.count, i + (w + 1) / 2)
            let mean = red[lo..<hi].reduce(0, +) / Double(hi - lo)
            return (s[i].timeSeconds, red[i] - mean)
        }
    }

    private func startRecording() {
        camera.requestedFPS = desiredFPS
        camera.torchLevel = Float(torch)
        Task {
            do { try await camera.prepare(); try await camera.start() }
            catch { statusMessage = error.localizedDescription }
        }
    }

    private func stopAndSave() {
        Task {
            do { handleStopped(.success(try await camera.stop())) }
            catch CameraError.notRunning { /* an automatic stop already saved this recording */ }
            catch { handleStopped(.failure(error)) }
        }
    }

    /// Every capture is saved, including short or interrupted ones: failures are results.
    /// Encoding and writing run off the main thread inside a background task, so a save that
    /// starts as the app is backgrounded can finish.
    private func handleStopped(_ result: Result<CaptureResult, Error>) {
        guard case var .success(capture) = result else {
            if case let .failure(error) = result { statusMessage = error.localizedDescription }
            return
        }
        guard let library else { statusMessage = AppProblem.libraryNotReady.localizedDescription; return }
        let frames = capture.streams.first?.samples.count ?? 0
        if frames <= 30 {
            capture.events.append(QualityEvent(sourceID: CameraPPGSource.sourceID, kind: .operatorNote, timeSeconds: nil,
                                               message: "Only \(frames) frames captured; recording kept for the log, not for analysis"))
        }
        var record = protocolChoice.record
        if !operatorNote.isEmpty { record.operatorNote = operatorNote }
        let environment = RunInfo.environment
        let task = UIApplication.shared.beginBackgroundTask(withName: "save-recording")
        Task.detached(priority: .userInitiated) {
            let outcome: Result<(ValidationSession, URL), Error>
            do {
                let session = try SessionIO.session(from: capture, protocolRecord: record, environment: environment,
                                                    sourceApp: "Reflex Camera Validator M1.1")
                outcome = .success((session, try library.save(session)))
            } catch {
                // Last resort: keep the raw streams and events even if the session failed validation.
                let raw = QuarantinedCapture(streams: capture.streams, events: capture.events, error: error.localizedDescription)
                _ = try? library.quarantine(JSONEncoder().encode(raw), name: "invalid-capture")
                outcome = .failure(error)
            }
            await MainActor.run {
                switch outcome {
                case let .success((session, url)):
                    select(session); sharedFile = url; refreshFiles()
                    statusMessage = "Saved \(frames) timestamped frames. No IBI validation has been performed."
                case let .failure(error):
                    statusMessage = "Recording failed validation and was quarantined: \(error.localizedDescription)"
                }
                UIApplication.shared.endBackgroundTask(task)
            }
        }
    }

    private func select(_ session: ValidationSession?) {
        selected = session
        summary = session.map(SummaryInfo.init)
    }

    private func load(_ url: URL) {
        do {
            guard let library else { throw AppProblem.libraryNotReady }
            select(try library.load(url)); sharedFile = url
        } catch { statusMessage = error.localizedDescription }
    }

    private func deleteSelected() {
        do {
            guard let library, let sharedFile else { throw AppProblem.libraryNotReady }
            try library.remove(sharedFile)
            self.sharedFile = nil; select(nil); refreshFiles()
        } catch { statusMessage = error.localizedDescription }
    }

    private func refreshFiles() {
        do { if let library { fileURLs = try library.list() } } catch { statusMessage = error.localizedDescription }
    }
}

/// Computed once per selected session (sorting ~100k samples is too slow to redo on every render).
struct SummaryInfo {
    let id, protocolName, device, locked: String
    let frames, qualityEvents: Int
    let cadence: CadenceSummary?
    let snr: Double?
    init(_ session: ValidationSession) {
        let stream = session.rawStreams.first
        id = String(session.id.prefix(8)); protocolName = session.protocolRecord.name
        device = session.environment?.deviceModel ?? "unknown"; locked = stream?.configuration["locked"] ?? "no"
        frames = stream?.samples.count ?? 0; qualityEvents = session.qualityEvents.count
        cadence = stream.flatMap { CameraDiagnostics.cadence(of: $0) }
        snr = stream.flatMap { s in OpticalQuality.estimateSNR(times: s.samples.map(\.timeSeconds), values: s.samples.map { $0.values[0] })?.snr }
    }
}

struct SessionSummary: View {
    let info: SummaryInfo
    var body: some View {
        LabeledContent("Session", value: info.id)
        LabeledContent("Protocol", value: info.protocolName)
        LabeledContent("Device", value: info.device)
        LabeledContent("Frames", value: "\(info.frames)")
        if let c = info.cadence {
            LabeledContent("Achieved fps", value: String(format: "%.2f (CV %.3f)", c.achievedRateHz, c.intervalCV))
            LabeledContent("Gaps / undelivered frames", value: "\(c.gapCount) / \(c.sequenceGapCount)")
            LabeledContent("Duration", value: String(format: "%.1f s", c.durationSeconds))
        }
        if let snr = info.snr { LabeledContent("Pulse SNR (screening)", value: String(format: "%.1f", snr)) }
        LabeledContent("Quality events", value: "\(info.qualityEvents)")
        LabeledContent("Locked", value: info.locked)
    }
}

struct QuarantinedCapture: Encodable {
    let streams: [RawStream]
    let events: [QualityEvent]
    let error: String
}

enum AppProblem: Error, LocalizedError {
    case libraryNotReady
    var errorDescription: String? {
        switch self {
        case .libraryNotReady: return "Recording library is not ready."
        }
    }
}
