import AVFoundation
import Foundation

/// Records from the default input device into crash-safe WAV chunks:
/// 16 kHz mono 16-bit, a new file every `chunkSeconds`, so an interrupted
/// session loses at most the current chunk's tail.
public final class SessionRecorder: @unchecked Sendable {
    public struct Config: Sendable {
        public var chunkSeconds: Double
        public var sampleRate: Double

        public init(chunkSeconds: Double = 300, sampleRate: Double = 16000) {
            self.chunkSeconds = chunkSeconds
            self.sampleRate = sampleRate
        }
    }

    public enum RecorderError: Error, LocalizedError {
        case microphoneAccessDenied
        case formatSetupFailed

        public var errorDescription: String? {
            switch self {
            case .microphoneAccessDenied:
                return "Microphone access denied. Grant it in System Settings → Privacy & Security → Microphone."
            case .formatSetupFailed:
                return "Could not set up the audio conversion format."
            }
        }
    }

    private let engine = AVAudioEngine()
    private let directory: URL
    private let config: Config
    private let onChunkStarted: (@Sendable (URL) -> Void)?

    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var file: AVAudioFile?
    private var framesInChunk: AVAudioFramePosition = 0
    private var chunkIndex = 0
    private var framesPerChunk: AVAudioFramePosition = 0

    public private(set) var chunkURLs: [URL] = []
    public private(set) var totalFrames: AVAudioFramePosition = 0
    public private(set) var bookmarks: [Double] = []
    /// Smoothed input level in 0...1, updated from the audio tap.
    public private(set) var currentLevel: Float = 0

    public var recordedSeconds: Double {
        Double(totalFrames) / config.sampleRate
    }

    /// Mark the current moment; returns seconds into the recording.
    @discardableResult
    public func addBookmark() -> Double {
        let at = recordedSeconds
        bookmarks.append(at)
        return at
    }

    public init(directory: URL, config: Config = Config(), onChunkStarted: (@Sendable (URL) -> Void)? = nil) {
        self.directory = directory
        self.config = config
        self.onChunkStarted = onChunkStarted
    }

    public static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    public func start() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard
            let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: config.sampleRate,
                channels: 1,
                interleaved: false),
            let converter = AVAudioConverter(from: inputFormat, to: target)
        else {
            throw RecorderError.formatSetupFailed
        }
        self.targetFormat = target
        self.converter = converter
        self.framesPerChunk = AVAudioFramePosition(config.chunkSeconds * config.sampleRate)

        try openNextChunk()

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.handle(buffer: buffer)
        }

        engine.prepare()
        try engine.start()
    }

    public func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil
    }

    private func openNextChunk() throws {
        file = nil
        let url = directory.appendingPathComponent(String(format: "chunk-%03d.wav", chunkIndex))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: config.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        file = try AVAudioFile(
            forWriting: url, settings: settings,
            commonFormat: .pcmFormatFloat32, interleaved: false)
        chunkIndex += 1
        framesInChunk = 0
        chunkURLs.append(url)
        onChunkStarted?(url)
    }

    private func handle(buffer: AVAudioPCMBuffer) {
        guard let converter, let targetFormat, let file else { return }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var consumed = false
        var conversionError: NSError?
        converter.convert(to: converted, error: &conversionError) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, converted.frameLength > 0 else { return }

        if let data = converted.floatChannelData?[0], converted.frameLength > 0 {
            var sum: Float = 0
            for i in 0..<Int(converted.frameLength) { sum += data[i] * data[i] }
            let rms = (sum / Float(converted.frameLength)).squareRoot()
            currentLevel = currentLevel * 0.7 + min(1, rms * 6) * 0.3
        }

        do {
            try file.write(from: converted)
            framesInChunk += AVAudioFramePosition(converted.frameLength)
            totalFrames += AVAudioFramePosition(converted.frameLength)
            if framesInChunk >= framesPerChunk {
                try openNextChunk()
            }
        } catch {
            // Writing happens on the audio tap thread; surfacing is the caller's
            // job via recordedSeconds stalling. Avoid crashing the tap.
        }
    }
}
