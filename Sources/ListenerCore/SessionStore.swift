import AVFoundation
import Foundation

public struct SessionInfo: Identifiable, Sendable, Equatable {
    public let id: String
    public let directory: URL
    public let audioChunks: [URL]
    public let transcriptURL: URL?
    public let digestURL: URL?

    public var hasTranscript: Bool { transcriptURL != nil }
    public var hasDigest: Bool { digestURL != nil }
}

public enum SessionStore {

    public static func root() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("DnD Listener/sessions")
    }

    public static func newSessionDirectory(date: Date = Date()) -> URL {
        root().appendingPathComponent(folderNameFormatter().string(from: date))
    }

    /// The local date a session was recorded, read from its folder name; nil for a folder the recorder did not name.
    public static func playedOn(sessionDirectory: URL) -> String? {
        let name = sessionDirectory.lastPathComponent
        return folderNameFormatter().date(from: name) == nil ? nil : String(name.prefix(10))
    }

    static func folderNameFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter
    }

    public static func listSessions() -> [SessionInfo] {
        let fileManager = FileManager.default
        guard
            let folders = try? fileManager.contentsOfDirectory(
                at: root(), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }

        return folders
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { folder in
                let audioDir = folder.appendingPathComponent("audio")
                let chunks =
                    ((try? fileManager.contentsOfDirectory(
                        at: audioDir, includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension == "wav" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                let transcript = folder.appendingPathComponent("session.transcript.json")
                let digest = folder.appendingPathComponent("session.session-digest.json")
                return SessionInfo(
                    id: folder.lastPathComponent,
                    directory: folder,
                    audioChunks: chunks,
                    transcriptURL: fileManager.fileExists(atPath: transcript.path) ? transcript : nil,
                    digestURL: fileManager.fileExists(atPath: digest.path) ? digest : nil
                )
            }
            .filter { !$0.audioChunks.isEmpty || $0.hasTranscript }
            .sorted { $0.id > $1.id }
    }

    /// The single audio file for a session: the lone chunk, or a joined
    /// `session.wav` built once from all chunks.
    public static func joinedAudioURL(for session: SessionInfo) throws -> URL {
        if session.audioChunks.count == 1 { return session.audioChunks[0] }
        let joined = session.directory.appendingPathComponent("session.wav")
        if FileManager.default.fileExists(atPath: joined.path) { return joined }
        try joinWavFiles(session.audioChunks, into: joined)
        return joined
    }

    static func joinWavFiles(_ sources: [URL], into destination: URL) throws {
        guard let first = sources.first else {
            throw NSError(
                domain: "SessionStore", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No audio chunks to join."])
        }
        let firstFile = try AVAudioFile(forReading: first)
        let settings = firstFile.fileFormat.settings
        let output = try AVAudioFile(
            forWriting: destination, settings: settings,
            commonFormat: .pcmFormatFloat32, interleaved: false)

        let blockFrames: AVAudioFrameCount = 1 << 16
        for source in sources {
            let input = try AVAudioFile(forReading: source)
            guard
                let buffer = AVAudioPCMBuffer(
                    pcmFormat: input.processingFormat, frameCapacity: blockFrames)
            else { continue }
            while input.framePosition < input.length {
                try input.read(into: buffer, frameCount: blockFrames)
                if buffer.frameLength == 0 { break }
                try output.write(from: buffer)
            }
        }
    }
}

extension Transcript {
    public static func load(from url: URL) throws -> Transcript {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Transcript.self, from: Data(contentsOf: url))
    }

    @discardableResult
    public func write(to directory: URL, baseName: String) throws -> (json: URL, text: URL) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let jsonURL = directory.appendingPathComponent("\(baseName).transcript.json")
        let textURL = directory.appendingPathComponent("\(baseName).transcript.txt")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: jsonURL)
        try formattedText().write(to: textURL, atomically: true, encoding: .utf8)
        return (jsonURL, textURL)
    }

    /// Resolve the audio file this transcript was made from, given the
    /// transcript's own location.
    public func resolveAudioURL(transcriptURL: URL) -> URL? {
        let directory = transcriptURL.deletingLastPathComponent()
        let candidates = [
            directory.appendingPathComponent(audioFile),
            directory.appendingPathComponent("audio").appendingPathComponent(audioFile),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

extension SessionDigest {
    public static func load(from url: URL) throws -> SessionDigest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionDigest.self, from: Data(contentsOf: url))
    }

    @discardableResult
    public func write(to directory: URL, baseName: String) throws -> (json: URL, markdown: URL) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let jsonURL = directory.appendingPathComponent("\(baseName).session-digest.json")
        let mdURL = directory.appendingPathComponent("\(baseName).session-digest.md")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: jsonURL)
        try DigestGenerator.markdown(for: self).write(to: mdURL, atomically: true, encoding: .utf8)
        return (jsonURL, mdURL)
    }
}
