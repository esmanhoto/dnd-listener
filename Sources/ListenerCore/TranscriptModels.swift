import Foundation

public struct Transcript: Codable, Sendable {
    public enum Attribution: String, Codable, Sendable {
        case voiceprint
        case dmFallback = "dm-fallback"
        case unmatched
    }

    public struct Speaker: Codable, Sendable {
        public let id: String
        public let totalSeconds: Double
        /// 256-dim L2-normalized cluster embedding; the raw material for voiceprint matching.
        public let embedding: [Float]?
        public var player: String?
        public var attribution: Attribution?
        public var matchedVoiceprint: String?
        public var matchDistance: Double?

        public var displayName: String { player ?? id }

        public init(
            id: String, totalSeconds: Double, embedding: [Float]?,
            player: String? = nil, attribution: Attribution? = nil,
            matchedVoiceprint: String? = nil, matchDistance: Double? = nil
        ) {
            self.id = id
            self.totalSeconds = totalSeconds
            self.embedding = embedding
            self.player = player
            self.attribution = attribution
            self.matchedVoiceprint = matchedVoiceprint
            self.matchDistance = matchDistance
        }
    }

    public struct Segment: Codable, Sendable {
        public let speaker: String
        public let start: Double
        public let end: Double
        public let text: String
        /// Set when the repair pass relabeled this segment; holds the original cluster id.
        public let originalSpeaker: String?

        public init(
            speaker: String, start: Double, end: Double, text: String,
            originalSpeaker: String? = nil
        ) {
            self.speaker = speaker
            self.start = start
            self.end = end
            self.text = text
            self.originalSpeaker = originalSpeaker
        }
    }

    public let version: Int
    public let audioFile: String
    public let createdAt: Date
    public let durationSeconds: Double
    public let asrModel: String
    public let speakers: [Speaker]
    public let segments: [Segment]
    /// Audit trail of attribution-repair relabels applied to `segments`.
    public var repairs: [String]?

    public init(
        version: Int = 1,
        audioFile: String,
        createdAt: Date = Date(),
        durationSeconds: Double,
        asrModel: String,
        speakers: [Speaker],
        segments: [Segment]
    ) {
        self.version = version
        self.audioFile = audioFile
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.asrModel = asrModel
        self.speakers = speakers
        self.segments = segments
    }

    public func formattedText() -> String {
        func stamp(_ seconds: Double) -> String {
            let total = Int(seconds.rounded())
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        let names = Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, $0.displayName) })
        return segments
            .map { "[\(stamp($0.start))] \(names[$0.speaker] ?? $0.speaker): \($0.text)" }
            .joined(separator: "\n")
    }
}
