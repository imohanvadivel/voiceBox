import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Normalizes arbitrary audio files to 16 kHz mono 16-bit PCM WAV, the format the STT backend handles best.
enum TranscribeAudioConverter {
    static let targetSampleRate: Double = 16_000

    /// File extensions accepted by the Transcribe screen (drop zone + Open panel).
    static let supportedExtensions: Set<String> = [
        "wav", "wave", "mp3", "m4a", "mp4", "aac", "flac", "aiff", "aif", "aifc", "caf", "ogg", "oga", "opus",
    ]

    /// Human-readable list for hints.
    static let supportedSummary = "WAV, MP3, M4A, FLAC, AIFF, CAF, OGG"

    /// Content types for `fileImporter`.
    static var contentTypes: [UTType] {
        var types: [UTType] = [.audio, .wav, .mp3, .mpeg4Audio, .aiff]
        for ext in ["flac", "caf", "ogg", "oga", "opus", "aac"] {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }

    static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    struct Output: Sendable {
        /// File to upload (and play back). Either a converted temp WAV or the original file.
        let url: URL
        /// Duration in seconds when known.
        let duration: Double?
        /// True when `url` is a temp file created by the converter (caller owns and should delete it).
        let isTemporary: Bool
    }

    enum ConversionError: LocalizedError {
        case empty
        case unsupported(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .empty: return "The audio file is empty."
            case .unsupported(let name): return "“\(name)” isn't a supported audio format. Try \(TranscribeAudioConverter.supportedSummary)."
            case .failed: return "Couldn't read this audio. Try saving it as WAV or MP3 and adding it again."
            }
        }
    }

    /// Directory for converted temp files.
    static var temporaryDirectory: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceBox-Transcribe", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Converts `input` to 16 kHz mono WAV off the main thread. Formats Core Audio can't decode (e.g. Ogg Vorbis)
    /// are passed through untouched so the backend (soundfile/librosa) can try decoding them.
    static func prepare(_ input: URL) async throws -> Output {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try prepareSync(input)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func prepareSync(_ input: URL) throws -> Output {
        let name = input.lastPathComponent
        let inFile: AVAudioFile
        do {
            inFile = try AVAudioFile(forReading: input)
        } catch {
            // Core Audio can't read it; let the backend try (it decodes ogg/vorbis via soundfile).
            guard isSupported(input) else { throw ConversionError.unsupported(name) }
            return Output(url: input, duration: nil, isTemporary: false)
        }
        guard inFile.length > 0 else { throw ConversionError.empty }

        let output = temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        do {
            let duration = try convert(inFile, to: output)
            return Output(url: output, duration: duration, isTemporary: true)
        } catch {
            try? FileManager.default.removeItem(at: output)
            if error is CancellationError { throw error }
            if let e = error as? ConversionError { throw e }
            throw ConversionError.failed(error.localizedDescription)
        }
    }

    /// Streams `inFile` through an `AVAudioConverter` into a 16-bit PCM WAV. Returns the output duration.
    private static func convert(_ inFile: AVAudioFile, to output: URL) throws -> Double {
        let inFormat = inFile.processingFormat
        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate,
                                            channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw ConversionError.failed("unsupported sample format")
        }
        converter.downmix = true          // mix all channels instead of keeping only the first
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let outFile = try AVAudioFile(forWriting: output, settings: settings,
                                      commonFormat: .pcmFormatFloat32, interleaved: false)

        let inCapacity: AVAudioFrameCount = 32_768
        let outCapacity = AVAudioFrameCount(Double(inCapacity) * targetSampleRate / max(inFormat.sampleRate, 1)) + 1_024
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: inCapacity),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else {
            throw ConversionError.failed("couldn't allocate audio buffers")
        }

        var reachedEnd = false
        var readError: Error?
        var framesWritten: AVAudioFramePosition = 0

        while true {
            try Task.checkCancellation()
            outBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outBuffer, error: &conversionError) { _, inputStatus in
                if reachedEnd || inFile.framePosition >= inFile.length {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try inFile.read(into: inBuffer, frameCount: inCapacity)
                } catch {
                    readError = error
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if inBuffer.frameLength == 0 {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return inBuffer
            }
            if let readError { throw ConversionError.failed(readError.localizedDescription) }
            if let conversionError { throw ConversionError.failed(conversionError.localizedDescription) }
            if outBuffer.frameLength > 0 {
                try outFile.write(from: outBuffer)
                framesWritten += AVAudioFramePosition(outBuffer.frameLength)
            }
            if status == .endOfStream || status == .error { break }
            if status == .inputRanDry && reachedEnd { break }
        }

        guard framesWritten > 0 else { throw ConversionError.empty }
        return Double(framesWritten) / targetSampleRate
    }

    /// Duration of a readable audio file, if Core Audio can open it.
    static func duration(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }
}
