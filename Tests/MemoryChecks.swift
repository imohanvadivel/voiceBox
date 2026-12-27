import AppKit
import AVFoundation
import Darwin
import Foundation
import SwiftUI

extension Notification.Name {
    static let voiceBoxPrimaryAction = Notification.Name("VoiceBox.primaryAction")
    static let voiceBoxToggleRecording = Notification.Name("VoiceBox.toggleRecording")
    static let voiceBoxOpenAudioFile = Notification.Name("VoiceBox.openAudioFile")
}

private final class Payload {}
private final class WeakBox<Value: AnyObject> {
    weak var value: Value?
    init(_ value: Value?) { self.value = value }
}

@main
struct MemoryChecks {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ServiceError(message) }
    }

    static func peakRSS() -> Int64 {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int64(usage.ru_maxrss)  // macOS reports bytes
    }

    static func makeAudio(_ url: URL, frames: Int64) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
                                      AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                      AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768)!
        var remaining = frames
        while remaining > 0 {
            buffer.frameLength = AVAudioFrameCount(min(remaining, 32_768))
            for channel in 0..<2 {
                buffer.floatChannelData![channel].initialize(repeating: 0.01, count: Int(buffer.frameLength))
                if remaining <= 32_768 { buffer.floatChannelData![channel][Int(buffer.frameLength) - 1] = 0.9 }
            }
            try file.write(from: buffer)
            remaining -= Int64(buffer.frameLength)
        }
        if #available(macOS 15.0, *) { file.close() }
    }

    @MainActor
    static func run() async throws {
        if ProcessInfo.processInfo.environment["VOICEBOX_MEMORY_BASELINE"] == "1" {
            // Exercise only Apple framework entry points, without VoiceBox sessions,
            // to distinguish framework allocations from application-owned leaks.
            NSApplication.shared.setActivationPolicy(.prohibited)
            let configuration = URLSessionConfiguration.ephemeral
            let networking = URLSession(configuration: configuration)
            networking.invalidateAndCancel()
            _ = AVCaptureDevice.authorizationStatus(for: .audio)
            autoreleasepool {
                let host = NSHostingView(rootView: AnyView(Text("Framework baseline")))
                host.frame = NSRect(x: 0, y: 0, width: 500, height: 260)
                host.layoutSubtreeIfNeeded()
            }
            try await Task.sleep(nanoseconds: 500_000_000)
            print("PASS: minimal Apple-framework baseline; no VoiceBox sessions created")
            return
        }
        AppSettings.registerDefaults()
        let directory = AppPaths.appSupport
        let shortAudio = directory.appendingPathComponent("short.wav")
        let longAudio = directory.appendingPathComponent("long.wav")
        try makeAudio(shortAudio, frames: 4_800)

        // Eviction must release the payload, rather than only hiding the key.
        var cache = BoundedCache<Int, Payload>(capacity: 16)
        weak var first: Payload?
        for index in 0..<10_000 {
            let payload = Payload()
            if index == 0 { first = payload }
            cache[index] = payload
        }
        try expect(cache.count == 16 && first == nil, "Evicted cache values were retained")
        let latest = WeakBox(cache[9_999])
        cache.removeAll()
        try expect(latest.value == nil && cache.count == 0, "Clearing a cache retained its contents")

        // Drop sessions before their asynchronous preparation or sample work starts.
        // A self -> task -> self cycle makes these weak-reference assertions fail.
        var releasedPlayers: [WeakBox<AudioPlayer>] = []
        for _ in 0..<100 {
            try autoreleasepool {
                var player: AudioPlayer? = AudioPlayer()
                releasedPlayers.append(WeakBox(player))
                try expect(player!.load(shortAudio), "Test audio couldn't be loaded")
                var session: TranscribeSession? = TranscribeSession()
                let weakSession = WeakBox(session)
                session!.loadFile(shortAudio, player: player!)
                session = nil
                try expect(weakSession.value == nil, "Pending conversion retained its transcription session")
                player = nil

                var speech: SpeakSession? = SpeakSession()
                let weakSpeech = WeakBox(speech)
                speech = nil
                try expect(weakSpeech.value == nil, "Speech session did not deallocate")
                var browser: ModelCatalogBrowser? = ModelCatalogBrowser()
                let weakBrowser = WeakBox(browser)
                browser = nil
                try expect(weakBrowser.value == nil, "Catalog session did not deallocate")
                var recorder: AudioRecorder? = AudioRecorder() // never requests microphone permission
                let weakRecorder = WeakBox(recorder)
                recorder = nil
                try expect(weakRecorder.value == nil, "Recorder did not deallocate")
                var app: AppState? = AppState(backend: BackendManager())
                let weakApp = WeakBox(app)
                let weakBackend = WeakBox(app?.backend)
                app = nil
                try expect(weakApp.value == nil && weakBackend.value == nil, "App state or service manager did not deallocate")
            }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        try expect(releasedPlayers.allSatisfy { $0.value == nil }, "Cancelled preparation retained audio players after completion")
        print("PASS: 100 repeated session releases, including pending conversion and waveform work")

        // A five-minute stereo file would require >100 MiB for one whole-file PCM buffer.
        try makeAudio(longAudio, frames: 14_400_001)
        let before = peakRSS()
        let waveform = await AudioPlayer.loadSamples(url: longAudio, count: 160)
        let growth = max(0, peakRSS() - before)
        try expect(waveform.count == 160 && waveform.last! > 0.99, "Waveform omitted the final audio samples")
        try expect(growth < 48 * 1024 * 1024, "Waveform memory grew with the entire audio file: \(growth) bytes")
        let cancelledWaveform = Task { await AudioPlayer.loadSamples(url: longAudio) }
        cancelledWaveform.cancel()
        let cancelledSamples = await cancelledWaveform.value
        try expect(cancelledSamples.isEmpty, "Cancelled waveform extraction kept running")
        let cancelledConversion = Task { try await TranscribeAudioConverter.prepare(longAudio) }
        cancelledConversion.cancel()
        do {
            _ = try await cancelledConversion.value
            throw ServiceError("Cancelled conversion returned an output")
        } catch is CancellationError {}
        print("PASS: five-minute waveform peak RSS growth \(growth / 1024 / 1024) MiB; cancellation propagated to workers")

        // Force editor teardown repeatedly; AppKit callbacks must not keep old views alive.
        NSApplication.shared.setActivationPolicy(.prohibited)
        var releasedHosts: [WeakBox<NSHostingView<AnyView>>] = []
        for _ in 0..<20 {
            autoreleasepool {
                var host: NSHostingView<AnyView>? = NSHostingView(rootView: AnyView(
                    SpeechTextEditor(text: .constant("A short example."), isFocused: .constant(false),
                                     isDropTargeted: .constant(false))))
                host!.frame = NSRect(x: 0, y: 0, width: 500, height: 260)
                host!.layoutSubtreeIfNeeded()
                releasedHosts.append(WeakBox(host))
                host!.rootView = AnyView(EmptyView())
                host!.layoutSubtreeIfNeeded()
                host = nil
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        try expect(releasedHosts.allSatisfy { $0.value == nil }, "Editor host retained after teardown")
        print("PASS: repeated editor teardown")
    }

    static func main() async {
        do { try await run() }
        catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
    }
}
