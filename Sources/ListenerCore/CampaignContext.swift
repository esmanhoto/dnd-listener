import Foundation

/// Campaign knowledge exported by a campaign tool (e.g. DM Grimoire).
/// See docs/integration-contract.md. Everything is optional except players;
/// the pipeline works without a context and gets sharper with one.
public struct CampaignContext: Codable, Sendable {
    public struct PlayerRef: Codable, Sendable {
        public var name: String
        public var characters: [String]
        /// Common mishearings/misspellings of the name ("Christian" for Chrystian);
        /// the boosting pass maps them to the canonical spelling.
        public var aliases: [String]?
    }

    public struct NamedTerm: Codable, Sendable {
        public var name: String
        public var aliases: [String]?
        public var description: String?
    }

    public struct Thread: Codable, Sendable {
        public var title: String
        public var notes: String?
    }

    /// The NPCs and locations the DM prepared for the session being recorded.
    public struct SessionCast: Codable, Sendable {
        public var name: String?
        public var npcs: [String]?
        public var locations: [String]?
    }

    public var version: Int
    public var campaign: String?
    public var exportedAt: String?
    public var dm: String?
    public var players: [PlayerRef]
    /// The player characters, with a short description such as "Gnome Druid".
    public var characters: [NamedTerm]?
    public var npcs: [NamedTerm]?
    public var locations: [NamedTerm]?
    public var items: [NamedTerm]?
    public var openThreads: [Thread]?
    public var vocabulary: [String]?
    public var session: SessionCast?

    public var castNames: Set<String> { Set((session?.npcs ?? []) + (session?.locations ?? [])) }

    public static func defaultURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("DnD Listener/campaign-context.json")
    }

    public static func load(from url: URL = defaultURL()) -> CampaignContext? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CampaignContext.self, from: data)
    }

    /// Terms for ASR vocabulary boosting, highest priority first, capped to
    /// stay in the spotter's accurate range.
    public func vocabularyTerms(cap: Int = 80) -> [(text: String, aliases: [String])] {
        var terms: [(String, [String])] = []
        var seen = Set<String>()

        func add(_ text: String, _ aliases: [String] = []) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 3, seen.insert(trimmed.lowercased()).inserted else { return }
            terms.append((trimmed, aliases.filter { !$0.isEmpty }))
        }

        for player in players {
            player.characters.forEach { add($0) }
        }
        for player in players { add(player.name, player.aliases ?? []) }
        (vocabulary ?? []).forEach { add($0) }
        let npcs = npcs ?? [], locations = locations ?? []
        for i in 0..<max(npcs.count, locations.count) {
            if i < npcs.count { add(npcs[i].name, npcs[i].aliases ?? []) }
            if i < locations.count { add(locations[i].name, locations[i].aliases ?? []) }
        }
        for term in items ?? [] { add(term.name, term.aliases ?? []) }
        return Array(terms.prefix(cap))
    }

    /// "Chrystian plays Kaelen; Henna plays Mirelle" — ground truth for the repair pass.
    public var characterMapDescription: String {
        let details = Dictionary(
            (characters ?? []).compactMap { term in term.description.map { (term.name, $0) } },
            uniquingKeysWith: { first, _ in first })
        var parts = players
            .filter { !$0.characters.isEmpty }
            .map { player in
                let played = player.characters.map { name in details[name].map { "\(name) (\($0))" } ?? name }
                return "\(player.name) plays \(played.joined(separator: " and "))"
            }
        if let dm { parts.append("\(dm) is the DM") }
        return parts.joined(separator: "; ")
    }

    /// "NPCs: Bogdan, Eren Marlowe. Locations: Emberwood Village." — empty without a prepared session.
    public var castDescription: String {
        var lines: [String] = []
        if let npcs = session?.npcs, !npcs.isEmpty { lines.append("NPCs: " + npcs.joined(separator: ", ") + ".") }
        if let locations = session?.locations, !locations.isEmpty {
            lines.append("Locations: " + locations.joined(separator: ", ") + ".")
        }
        return lines.joined(separator: " ")
    }

    /// Roster summary for the extraction prompt.
    public var rosterDescription: String {
        var lines: [String] = []
        if let npcs, !npcs.isEmpty {
            lines.append("Known NPCs: " + npcs.map(\.name).joined(separator: ", "))
        }
        if let locations, !locations.isEmpty {
            lines.append("Known locations: " + locations.map(\.name).joined(separator: ", "))
        }
        if let openThreads, !openThreads.isEmpty {
            lines.append("Open plot threads: " + openThreads.map(\.title).joined(separator: "; "))
        }
        return lines.joined(separator: "\n")
    }

    /// Canonical name → declared aliases, across players, NPCs, locations and items.
    public func aliasMap() -> [(canonical: String, aliases: [String])] {
        var map: [(String, [String])] = []
        for player in players where !(player.aliases ?? []).isEmpty {
            map.append((player.name, player.aliases!))
        }
        for group in [npcs, locations, items] {
            for term in group ?? [] where !(term.aliases ?? []).isEmpty {
                map.append((term.name, term.aliases!))
            }
        }
        return map
    }

    public func isKnownNPC(_ name: String) -> Bool {
        matches(name, in: npcs)
    }

    public func isKnownLocation(_ name: String) -> Bool {
        matches(name, in: locations)
    }

    private func matches(_ name: String, in terms: [NamedTerm]?) -> Bool {
        let needle = name.lowercased().trimmingCharacters(in: .whitespaces)
        return (terms ?? []).contains { term in
            term.name.lowercased() == needle
                || (term.aliases ?? []).contains { $0.lowercased() == needle }
        }
    }
}
