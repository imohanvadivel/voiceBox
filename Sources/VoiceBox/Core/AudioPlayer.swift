import AVFoundation
import Combine
import Foundation

/// App-wide audio playback for generated speech and history items.
@MainActor
final class AudioPlayer: NSObject, ObservableObject {
    @Published private(set) var currentURL: URL?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    /// Downsampled amplitudes (0...1) of the currently loaded file.
    @Published private(set) var samples: [Float] = []
    @Published var rate: Float = 1.0 {
        didSet { player?.rate = rate }
    }

    private var player: AVAudioPlayer?
    private var timer: Timer?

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
            currentTime = 0
            samples = []
            Task { [weak self] in
                let s = await Self.loadSamples(url: url, count: 160)
                guard let self, self.isCurrent(url) else { return }
                self.samples = s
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
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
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
        currentTime = player?.currentTime ?? 0
    }

    // MARK: - Waveform

    /// Computes `count` peak amplitudes (normalized 0...1) for an audio file. Runs off the main thread.
    nonisolated static func loadSamples(url: URL, count: Int = 120) async -> [Float] {
        await Task.detached(priority: .utility) {
            computeSamples(url: url, count: count)
        }.value
    }

    nonisolated static func computeSamples(url: URL, count: Int) -> [Float] {
        guard count > 0, let file = try? AVAudioFile(forReading: url) else { return [] }
        let format = file.processingFormat
        let totalFrames = AVAudioFrameCount(file.length)
        guard totalFrames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else { return [] }
        do { try file.read(into: buffer) } catch { return [] }
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        let frames = Int(buffer.frameLength)
        let bucket = max(frames / count, 1)
        var result: [Float] = []
        result.reserveCapacity(count)
        var i = 0
        while i < frames && result.count < count {
            let end = min(i + bucket, frames)
            var peak: Float = 0
            var sumSq: Float = 0
            for j in i..<end {
                let v = abs(channel[j])
                if v > peak { peak = v }
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Float(end - i))
            result.append(0.5 * peak + 0.5 * rms)
            i = end
        }
        let maxValue = result.max() ?? 0
        guard maxValue > 0 else { return result }
        return result.map { min($0 / maxValue, 1) }
    }
}

extension AudioPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.stopTimer()
            self.currentTime = self.duration
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.stop() }
    }
}
