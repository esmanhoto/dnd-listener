import Foundation

public struct Voiceprint: Codable, Sendable {
    public var label: String
    public var embedding: [Float]
    public var addedAt: Date
    public var source: String?

    public init(label: String, embedding: [Float], addedAt: Date = Date(), source: String? = nil) {
        self.label = label
        self.embedding = embedding
        self.addedAt = addedAt
        self.source = source
    }
}

public struct Player: Codable, Sendable {
    public var name: String
    public var isDM: Bool
    public var voiceprints: [Voiceprint]

    public init(name: String, isDM: Bool = false, voiceprints: [Voiceprint] = []) {
        self.name = name
        self.isDM = isDM
        self.voiceprints = voiceprints
    }
}

public struct VoiceprintStore: Codable, Sendable {
    public var version: Int
    public var players: [Player]

    public init(version: Int = 1, players: [Player] = []) {
        self.version = version
        self.players = players
    }

    public static func defaultURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("DnD Listener/voiceprints.json")
    }

    public static func load(from url: URL = defaultURL()) throws -> VoiceprintStore {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return VoiceprintStore()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(VoiceprintStore.self, from: Data(contentsOf: url))
    }

    public func save(to url: URL = defaultURL()) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: url)
    }

    public var dmName: String? {
        players.first(where: \.isDM)?.name
    }

    public func player(named name: String) -> Player? {
        players.first { $0.name.lowercased() == name.lowercased() }
    }

    public mutating func addVoiceprint(_ voiceprint: Voiceprint, toPlayer name: String) throws {
        guard let index = players.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw StoreError.unknownPlayer(name)
        }
        players[index].voiceprints.append(voiceprint)
    }

    public enum StoreError: Error, LocalizedError {
        case unknownPlayer(String)

        public var errorDescription: String? {
            switch self {
            case .unknownPlayer(let name):
                return "No player named '\(name)'. Add them first: dndl players add \"\(name)\""
            }
        }
    }

    // MARK: - Matching

    public struct Match: Sendable {
        public let playerName: String
        public let voiceprintLabel: String
        /// Cosine distance in [0, 2]; smaller is closer. Same-speaker typically < 0.3,
        /// different speakers typically > 0.7.
        public let distance: Double
    }

    public func bestMatch(for embedding: [Float]) -> Match? {
        var best: Match?
        for player in players {
            for voiceprint in player.voiceprints {
                let distance = Self.cosineDistance(embedding, voiceprint.embedding)
                if best == nil || distance < best!.distance {
                    best = Match(playerName: player.name, voiceprintLabel: voiceprint.label, distance: distance)
                }
            }
        }
        return best
    }

    public static func cosineDistance(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 2 }
        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        for i in a.indices {
            dot += Double(a[i]) * Double(b[i])
            normA += Double(a[i]) * Double(a[i])
            normB += Double(b[i]) * Double(b[i])
        }
        guard normA > 0, normB > 0 else { return 2 }
        return 1 - dot / (normA.squareRoot() * normB.squareRoot())
    }
}
