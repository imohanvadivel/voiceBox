import AVFoundation
import Combine
import Foundation

/// Microphone recorder producing 16 kHz mono 16-bit PCM WAV files (what the STT backend prefers).
@MainActor
final class AudioRecorder: ObservableObject {
    enum Permission { case undetermined, granted, denied }

    @Published private(set) var isRecording = false
    /// Smoothed input level 0...1 for a live meter.
    @Published private(set) var level: Float = 0
    /// Recent levels (oldest first) for a scrolling live waveform.
    @Published private(set) var levelHistory: [Float] = []
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var permission: Permission = AudioRecorder.currentPermission()
    @Published private(set) var lastError: String?

    static let sampleRate: Double = 16_000
    private let historyLength = 80

    private var engine: AVAudioEngine?
    private var outputFile: AVAudioFile?
    private var converter: AVAudioConverter?
    private var outputURL: URL?
    private var startDate: Date?
    private var timer: Timer?
    private var isStarting = false
    private var recordingGeneration = 0

    deinit {
        timer?.invalidate()
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        if #available(macOS 15.0, *) { outputFile?.close() }
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
    }

    static func currentPermission() -> Permission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        default: return .undetermined
        }
    }

    /// Requests microphone access if needed. Returns true when granted.
    func requestPermission() async -> Bool {
        switch Self.currentPermission() {
        case .granted:
            permission = .granted
            return true
        case .denied:
            permission = .denied
            return false
        case .undetermined:
            let granted = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                AVCaptureDevice.requestAccess(for: .audio) { c.resume(returning: $0) }
            }
            permission = granted ? .granted : .denied
            return granted
        }
    }

    /// Starts recording to a new temp WAV file. Throws if the mic is unavailable or permission denied.
    func start() async throws {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        recordingGeneration += 1
        let generation = recordingGeneration
        defer { if generation == recordingGeneration { isStarting = false } }
        lastError = nil
        guard await requestPermission() else {
            let message = "Microphone access is off. Enable it in System Settings › Privacy & Security › Microphone."
            lastError = message
            throw RecorderError.permissionDenied(message)
        }
        guard generation == recordingGeneration, !Task.isCancelled else { throw CancellationError() }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw RecorderError.failed("No microphone input is available.")
        }
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                                               channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw RecorderError.failed("Couldn't configure audio conversion.")
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicebox-recording-\(UUID().uuidString).wav")
        let fileSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: url, settings: fileSettings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw RecorderError.failed("Couldn't create recording file: \(error.localizedDescription)")
        }

        let ratio = Self.sampleRate / inputFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            // Audio thread: convert + write, then publish level on main.
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
            guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
            var consumed = false
            var err: NSError?
            converter.convert(to: out, error: &err) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard err == nil, out.frameLength > 0 else { return }
            try? file.write(from: out)

            var rms: Float = 0
            if let data = out.floatChannelData?[0] {
                let n = Int(out.frameLength)
                var sum: Float = 0
                for i in 0..<n { sum += data[i] * data[i] }
                rms = sqrt(sum / Float(max(n, 1)))
            }
            // Map RMS to a perceptual 0...1 level (≈ -50 dB ... 0 dB).
            let db = 20 * log10(max(rms, 1e-6))
            let normalized = max(0, min(1, (db + 50) / 50))
            Task { @MainActor [weak self] in self?.pushLevel(normalized) }
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            if #available(macOS 15.0, *) { file.close() }
            try? FileManager.default.removeItem(at: url)
            throw RecorderError.failed("Couldn't start the microphone: \(error.localizedDescription)")
        }

        self.engine = engine
        self.outputFile = file
        self.converter = converter
        self.outputURL = url
        self.startDate = Date()
        self.elapsed = 0
        self.levelHistory = []
        self.isRecording = true

        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let start = self.startDate else { return }
                self.elapsed = Date().timeIntervalSince(start)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Stops recording and returns the finished WAV file URL (nil if nothing was recording).
    @discardableResult
    func stop() -> URL? {
        recordingGeneration += 1
        isStarting = false
        guard isRecording else { return nil }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        // The WAV header (data length) is only written when the file is closed. The tap closure also
        // retains the file, so dropping our reference alone may leave it open while the caller uploads
        // it (the backend would then see zero frames). Close explicitly where the API exists.
        if #available(macOS 15.0, *) { outputFile?.close() }
        outputFile = nil
        converter = nil
        timer?.invalidate()
        timer = nil
        isRecording = false
        level = 0
        if let start = startDate { elapsed = Date().timeIntervalSince(start) }
        startDate = nil
        let url = outputURL
        outputURL = nil
        return url
    }

    /// Stops and discards the current recording.
    func cancel() {
        if let url = stop() { try? FileManager.default.removeItem(at: url) }
        elapsed = 0
        levelHistory = []
    }

    private func pushLevel(_ value: Float) {
        guard isRecording else { return }
        level = level * 0.6 + value * 0.4
        levelHistory.append(value)
        if levelHistory.count > historyLength { levelHistory.removeFirst(levelHistory.count - historyLength) }
    }
}

enum RecorderError: LocalizedError {
    case permissionDenied(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let m), .failed(let m): return m
        }
    }
}
