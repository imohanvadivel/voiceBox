import AVFoundation
import Combine
import Foundation

/// Playback position, published apart from `AudioPlayer` (30×/s while playing) so only the views
/// that show it redraw — not every view that observes the player. Read it in a view body through
/// `PlaybackPositionReader`.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published fileprivate(set) var currentTime: TimeInterval = 0
}

/// App-wide audio playback for generated speech and history items.
@MainActor
final class AudioPlayer: NSObject, ObservableObject {
    @Published private(set) var currentURL: URL?
    @Published private(set) var isPlaying = false
    let clock = PlaybackClock()
    /// Not published (see `PlaybackClock`).
    var currentTime: TimeInterval { clock.currentTime }
    @Published private(set) var duration: TimeInterval = 0
    /// Downsampled amplitudes (0...1) of the currently loaded file.
    @Published private(set) var samples: [Float] = []
    @Published var rate: Float = 1.0 {
        didSet { player?.rate = rate }
    }

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var sampleTask: Task<Void, Never>?

    deinit {
        sampleTask?.cancel()
        timer?.invalidate()
        player?.delegate = nil
        player?.stop()
    }

    /// Fraction 0...1 of playback progress.
    var progress: Double { duration > 0 ? min(max(currentTime / duration, 0), 1) : 0 }

    var hasAudio: Bool { player != nil }

    func isCurrent(_ url: URL?) -> Bool {
        guard let url, let currentURL else { return false }
        return url.standardizedFileURL == currentURL.standardizedFileURL
    }

    /// Loads a file without starting playback. Returns false if the file can't be opened.
    @discardableResult
    func load(_ url: URL) -> Bool {
        if isCurrent(url), player != nil { return true }
        stop()
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.enableRate = true
            p.rate = rate
            p.prepareToPlay()
            player = p
            currentURL = url
            duration = p.duration
            clock.currentTime = 0
            samples = []
            sampleTask = Task { [weak self] in
                let s = await Self.loadSamples(url: url, count: 160)
                guard !Task.isCancelled, let self, self.isCurrent(url) else { return }
                self.samples = s
                self.sampleTask = nil
            }
            return true
        } catch {
            player = nil
            currentURL = nil
            duration = 0
            return false
        }
    }

    /// Loads (if needed) and plays the file from the current position.
    func play(_ url: URL) {
        guard load(url) else { return }
        play()
    }

    func play() {
        guard let player else { return }
        if player.currentTime >= player.duration - 0.01 { player.currentTime = 0 }
        player.play()
        isPlaying = true
        startTimer()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        stopTimer()
        syncTime()
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    /// Toggles playback for a given file: plays it if not current, else play/pause.
    func toggle(_ url: URL) {
        if isCurrent(url) { togglePlayPause() } else { play(url) }
    }

    func stop() {
        sampleTask?.cancel()
        sampleTask = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        isPlaying = false
        clock.currentTime = 0
        duration = 0
        currentURL = nil
        samples = []
        stopTimer()
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(time, 0), player.duration)
        syncTime()
    }

    /// Seeks to a 0...1 fraction of the duration.
    func seek(toProgress fraction: Double) {
        seek(to: fraction * duration)
    }

    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncTime() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func syncTime() {
        clock.currentTime = player?.currentTime ?? 0
    }

    // MARK: - Waveform

    /// Computes `count` peak amplitudes (normalized 0...1) for an audio file. Runs off the main thread.
    nonisolated static func loadSamples(url: URL, count: Int = 120) async -> [Float] {
        let worker = Task.detached(priority: .utility) {
            computeSamples(url: url, count: count)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    nonisolated static func computeSamples(url: URL, count: Int) -> [Float] {
        guard count > 0, let file = try? AVAudioFile(forReading: url) else { return [] }
        let format = file.processingFormat
        let totalFrames = file.length
        guard totalFrames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(min(totalFrames, 32_768))) else { return [] }
        let buckets = min(count, Int(totalFrames))
        var peaks = [Float](repeating: 0, count: buckets)
        var squares = [Double](repeating: 0, count: buckets)
        var sizes = [Int](repeating: 0, count: buckets)
        var offset: Int64 = 0
        while offset < totalFrames {
            guard !Task.isCancelled else { return [] }
            do { try file.read(into: buffer) } catch { return [] }
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            for index in 0..<Int(buffer.frameLength) {
                let bucket = min(Int((offset + Int64(index)) * Int64(buckets) / totalFrames), buckets - 1)
                let value = abs(channel[index])
                peaks[bucket] = max(peaks[bucket], value)
                squares[bucket] += Double(value) * Double(value)
                sizes[bucket] += 1
            }
            offset += Int64(buffer.frameLength)
        }
        let result = peaks.indices.map { 0.5 * peaks[$0] + 0.5 * Float(sqrt(squares[$0] / Double(max(sizes[$0], 1)))) }
        let maxValue = result.max() ?? 0
        guard maxValue > 0 else { return result }
        return result.map { min($0 / maxValue, 1) }
    }
}

extension AudioPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.isPlaying = false
            self.stopTimer()
            self.clock.currentTime = self.duration
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.stop()
        }
    }
}
