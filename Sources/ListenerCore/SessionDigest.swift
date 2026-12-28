import Foundation

/// The structured output of a session — what DM Grimoire imports.
public struct SessionDigest: Codable, Sendable {
    public struct Event: Codable, Sendable {
        public var who: String?
        public var what: String
        public var evidence: String?
    }

    public struct Loot: Codable, Sendable {
        public var item: String
        public var recipient: String?
        public var notes: String?
        public var evidence: String?
    }

    public struct NPC: Codable, Sendable {
        public var name: String
        public var description: String?
        public var evidence: String?
        /// Set when a campaign context was supplied: whether the name matched the roster.
        public var known: Bool?
        /// Other spellings the transcript used for this name, e.g. speech-to-text mishearings.
        public var heardAs: [String]?
    }

    public struct Location: Codable, Sendable {
        public var name: String
        public var description: String?
        public var evidence: String?
        public var known: Bool?
        public var heardAs: [String]?
    }

    public struct PlotThread: Codable, Sendable {
        public var title: String
        public var status: String  // new | advanced | resolved
        public var notes: String?
        public var evidence: String?
    }

    public struct Quote: Codable, Sendable {
        public var speaker: String
        public var quote: String
    }

    public var version: Int = 1
    public var sourceTranscript: String?
    public var createdAt: Date?
    public var model: String?
    /// The campaign tool's name for the session, from the campaign context's armed session.
    public var session: String?
    /// The local date the session was recorded, yyyy-MM-dd.
    public var playedOn: String?
    public var summary: String
    public var events: [Event]
    public var loot: [Loot]
    public var npcs: [NPC]
    public var locations: [Location]
    public var plotThreads: [PlotThread]
    public var quotes: [Quote]
    /// The quote candidates the model did not pick, for the DM to choose from.
    public var otherQuotes: [Quote]?
    public var recap: String?
    /// Items the grounding check removed, with the reason — kept for auditability.
    public var discarded: [String]?

    public init(extraction: ChunkExtraction) {
        summary = ""
        events = extraction.events
        loot = extraction.loot
        npcs = extraction.npcs
        locations = extraction.locations
        plotThreads = extraction.plotThreads
        quotes = extraction.quotes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        sourceTranscript = try container.decodeIfPresent(String.self, forKey: .sourceTranscript)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        session = try container.decodeIfPresent(String.self, forKey: .session)
        playedOn = try container.decodeIfPresent(String.self, forKey: .playedOn)
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        events = try container.decodeIfPresent([Event].self, forKey: .events) ?? []
        loot = try container.decodeIfPresent([Loot].self, forKey: .loot) ?? []
        npcs = try container.decodeIfPresent([NPC].self, forKey: .npcs) ?? []
        locations = try container.decodeIfPresent([Location].self, forKey: .locations) ?? []
        plotThreads = try container.decodeIfPresent([PlotThread].self, forKey: .plotThreads) ?? []
        quotes = try container.decodeIfPresent([Quote].self, forKey: .quotes) ?? []
        otherQuotes = try container.decodeIfPresent([Quote].self, forKey: .otherQuotes)
        recap = try container.decodeIfPresent(String.self, forKey: .recap)
        discarded = try container.decodeIfPresent([String].self, forKey: .discarded)
    }
}

/// The per-chunk extraction result: digest items plus a narration of the chunk.
public struct ChunkExtraction: Codable, Sendable {
    public var summary: String?
    public var events: [SessionDigest.Event]
    public var loot: [SessionDigest.Loot]
    public var npcs: [SessionDigest.NPC]
    public var locations: [SessionDigest.Location]
    public var plotThreads: [SessionDigest.PlotThread]
    public var quotes: [SessionDigest.Quote]
}

public enum DigestSchemas {
    static var evidenceProperty: [String: Any] {
        [
            "type": "string",
            "description": "Short verbatim quote from the transcript that supports this item.",
        ]
    }

    static var eventItems: [String: Any] { [
        "type": "object",
        "properties": [
            "who": ["type": "string"], "what": ["type": "string"], "evidence": evidenceProperty,
        ],
        "required": ["what", "evidence"],
    ] }

    static var extractionProperties: [String: Any] { [
        "summary": ["type": "string"],
        "events": ["type": "array", "items": eventItems],
        "loot": [
            "type": "array",
            "items": [
                "type": "object",
                "properties": [
                    "item": ["type": "string"], "recipient": ["type": "string"],
                    "notes": ["type": "string"], "evidence": evidenceProperty,
                ],
                "required": ["item", "evidence"],
            ],
        ],
        "npcs": [
            "type": "array",
            "items": [
                "type": "object",
                "properties": [
                    "name": ["type": "string"], "description": ["type": "string"],
                    "evidence": evidenceProperty,
                ],
                "required": ["name", "evidence"],
            ],
        ],
        "locations": [
            "type": "array",
            "items": [
                "type": "object",
                "properties": [
                    "name": ["type": "string"], "description": ["type": "string"],
                    "evidence": evidenceProperty,
                ],
                "required": ["name", "evidence"],
            ],
        ],
        "plotThreads": [
            "type": "array",
            "items": [
                "type": "object",
                "properties": [
                    "title": ["type": "string"],
                    "status": ["type": "string", "enum": ["new", "advanced", "resolved"]],
                    "notes": ["type": "string"], "evidence": evidenceProperty,
                ],
                "required": ["title", "status", "evidence"],
            ],
        ],
        "quotes": [
            "type": "array",
            "items": [
                "type": "object",
                "properties": ["speaker": ["type": "string"], "quote": ["type": "string"]],
                "required": ["speaker", "quote"],
            ],
        ],
    ] }

    public static var chunkExtraction: [String: Any] {
        [
            "type": "object",
            "properties": extractionProperties,
            "required": ["summary", "events", "loot", "npcs", "locations", "plotThreads", "quotes"],
        ]
    }

    static var quotePicks: [String: Any] {
        [
            "type": "object",
            "properties": ["picks": ["type": "array", "items": ["type": "integer"]]],
            "required": ["picks"],
        ]
    }
}
