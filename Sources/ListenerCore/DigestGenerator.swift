import CryptoKit
import Foundation

public enum DigestGenerator {

    static let extractionSystemPrompt = """
        You extract structured data from tabletop RPG session transcripts. Each line is \
        "Speaker: text", where the speaker is a real person at the table. The DM narrates \
        the world, voices every NPC, and describes what player characters do once their \
        players declare it. Players speak both as themselves and as their characters. \
        Extract only what the transcript actually supports — empty arrays are correct when \
        nothing fits. Never invent names, items, or events.

        "events" are the notable in-game actions and scene beats: arrivals, departures, \
        meetings, deals, discoveries, fights, decisions; write each "what" as a full sentence \
        that names who acts. Rules talk and the DM calling for \
        rolls are not events, but the action a roll resolves is: say whether it worked when \
        the transcript shows the outcome ("Flicker plays music to calm the group, but fails"), \
        and never guess one it does not show. In "who", name the in-game character who acts: \
        a player character by its character name, never the player's real name, or an NPC. \
        When a player declares an action and the DM narrates it, the actor is that player's \
        character, not the DM. Never put the DM in "who"; leave it out when no character acts \
        or the event describes a situation ("the bandits are armed"). NPCs, locations and \
        plotThreads from the campaign roster belong in the output only when this part of the \
        transcript names them; a roster thread is "resolved" only when the transcript shows \
        it ending. "loot" means items the party actually acquires, loses, \
        or is concretely offered during play — never generic descriptions of treasure or \
        riches in narration. "npcs" are in-game characters voiced or described by the DM, \
        never the people at the table and never the player characters. "quotes" are short \
        (one or two sentences), memorable in-character lines; in "speaker", name the character speaking: the \
        player's character, or the NPC the DM is voicing. Narration, rules talk and \
        out-of-character chatter are not quotes. A line reading "[the DM bookmarked this \
        moment]" marks a moment the DM flagged as important while playing — prioritize what \
        happens around it in "events".

        Every item must include "evidence": a short VERBATIM quote copied exactly from the \
        transcript that supports it. Your output is automatically checked against the \
        transcript, and any item whose evidence does not appear in it is discarded — so \
        paraphrased or invented evidence makes the item worthless.
        """

    public static func generate(
        transcript: Transcript,
        client: OllamaClient,
        context: CampaignContext? = CampaignContext.load(),
        bookmarks: [Double] = [],
        playedOn: String? = nil,
        maxChunkCharacters: Int = 8_000,
        extractionCache: URL? = nil,
        reuseStaleExtraction: Bool = false,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SessionDigest {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Writing a session digest")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        try await client.checkServer()

        let chunks = chunk(transcript: transcript, bookmarks: bookmarks, maxCharacters: maxChunkCharacters)
        let preamble = preamble(transcript: transcript, context: context)
        let fingerprint = extractionFingerprint(chunks: chunks, preamble: preamble, model: client.model)
        let extractions: [ChunkExtraction]
        let discarded: [String]
        if let extractionCache, let cached = ExtractionCache.load(from: extractionCache),
            cached.fingerprint == fingerprint || reuseStaleExtraction
        {
            log(cached.fingerprint == fingerprint
                ? "Reusing the saved extraction: the transcript, roster and model are unchanged."
                : "Reusing the saved extraction, though the transcript, roster, prompt or model changed since.")
            (extractions, discarded) = (cached.extractions, cached.discarded)
        } else {
            log("Transcript split into \(chunks.count) chunk(s); extracting with \(client.model)…")
            (extractions, discarded) = try await extract(chunks: chunks, preamble: preamble, client: client, log: log)
            if let extractionCache {
                do {
                    try ExtractionCache(fingerprint: fingerprint, extractions: extractions, discarded: discarded)
                        .write(to: extractionCache)
                } catch {
                    log("Could not save the extraction for reuse: \(error.localizedDescription)")
                }
            }
        }

        var digest = try await assemble(
            extractions: extractions, discarded: discarded, source: chunks.joined(separator: "\n"),
            client: client, context: context, log: log)
        digest.sourceTranscript = transcript.audioFile
        digest.createdAt = Date()
        digest.model = client.model
        digest.session = context?.session?.name
        digest.playedOn = playedOn
        return digest
    }

    struct ExtractionCache: Codable {
        var fingerprint: String
        var extractions: [ChunkExtraction]
        var discarded: [String]

        static func load(from url: URL) -> ExtractionCache? {
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ExtractionCache.self, from: $0) }
        }

        func write(to url: URL) throws {
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
        }
    }

    /// Changes whenever anything the extraction calls see changes, so a stale extraction is never reused.
    static func extractionFingerprint(chunks: [String], preamble: String, model: String) -> String {
        let schema = (try? JSONSerialization.data(withJSONObject: DigestSchemas.chunkExtraction, options: .sortedKeys)) ?? Data()
        var hasher = SHA256()
        for part in [model, extractionSystemPrompt, preamble] + chunks {
            hasher.update(data: Data(part.utf8))
            hasher.update(data: Data([0]))
        }
        hasher.update(data: schema)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Steps

    static func chunk(transcript: Transcript, bookmarks: [Double] = [], maxCharacters: Int) -> [String] {
        let names = Dictionary(uniqueKeysWithValues: transcript.speakers.map { ($0.id, speakerLabel($0)) })
        var chunks: [String] = []
        var current = ""
        var remainingBookmarks = bookmarks.sorted()
        for segment in transcript.segments {
            var line = ""
            while let bookmark = remainingBookmarks.first, bookmark <= segment.end {
                line += "[the DM bookmarked this moment]\n"
                remainingBookmarks.removeFirst()
            }
            line += "\(names[segment.speaker] ?? "\(segment.speaker)?"): \(segment.text)\n"
            if !current.isEmpty, current.count + line.count > maxCharacters {
                chunks.append(current)
                current = ""
            }
            current += line
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// A fallback voice was not recognised, so it is labelled by cluster rather than as the DM it defaults to.
    static func speakerLabel(_ speaker: Transcript.Speaker) -> String {
        switch speaker.attribution {
        case .dmFallback, .unmatched: return "\(speaker.id)?"
        default: return speaker.displayName
        }
    }

    static func preamble(transcript: Transcript, context: CampaignContext?) -> String {
        var parts: [String] = []
        if let table = context?.characterMapDescription, !table.isEmpty {
            parts.append("At the table: \(table).")
        }
        if transcript.speakers.contains(where: { speakerLabel($0) != $0.displayName }) {
            parts.append("""
                Speakers labelled like "S3?" are voices that were not recognised: the DM doing \
                a voice, or a player.
                """)
        }
        if let cast = context?.castDescription, !cast.isEmpty {
            parts.append("""
                The DM prepared this session with — expect them, but list one only where the \
                transcript shows it — \(cast)
                """)
        }
        if let roster = context?.rosterDescription, !roster.isEmpty {
            parts.append("""
                Campaign roster — when the transcript refers to one of these (even misspelled \
                or indirectly, like "the scavenger"), use its canonical name:
                \(roster)
                """)
        }
        return parts.map { $0 + "\n\n" }.joined()
    }

    static func extract(
        chunks: [String],
        preamble: String,
        client: OllamaClient,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> (extractions: [ChunkExtraction], discarded: [String]) {
        var extractions: [ChunkExtraction] = []
        var discarded: [String] = []
        for (index, text) in chunks.enumerated() {
            let started = Date()
            let label = "Chunk \(index + 1)/\(chunks.count)"
            let extraction = try await extractChunk(
                text, label: label, client: client, discarded: &discarded, log: log
            ) { preamble + "Transcript chunk \(index + 1) of \(chunks.count):\n\n\($0)" }
            extractions.append(extraction)
            log(String(format: "%@ extracted in %.0fs (%d events, %d NPCs, %d threads)",
                       label, Date().timeIntervalSince(started),
                       extraction.events.count, extraction.npcs.count, extraction.plotThreads.count))
        }
        return (extractions, discarded)
    }

    /// A reply that hits the output cap, from a long answer or a repetition loop, is retried as two halves.
    static func extractChunk(
        _ text: String,
        label: String,
        client: OllamaClient,
        discarded: inout [String],
        log: @escaping @Sendable (String) -> Void,
        prompt: (String) -> String
    ) async throws -> ChunkExtraction {
        let content: String
        do {
            content = try await client.chat(
                system: extractionSystemPrompt,
                user: prompt(text),
                schema: DigestSchemas.chunkExtraction,
                maxOutputTokens: 4096
            )
        } catch let error as OllamaClient.ClientError {
            guard case .outputLimitReached(_, let ending) = error, let parts = halves(of: text) else { throw error }
            let flattened = ending.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            log("\(label) hit the output cap; retrying it as two halves. The reply ended: …\(flattened)")
            let first = try await extractChunk(
                parts.first, label: "\(label) part 1", client: client, discarded: &discarded, log: log, prompt: prompt)
            let second = try await extractChunk(
                parts.second, label: "\(label) part 2", client: client, discarded: &discarded, log: log, prompt: prompt)
            return first.appending(second)
        }
        let raw = try JSONDecoder().decode(ChunkExtraction.self, from: Data(content.utf8))
        return Grounding.verify(raw, against: Grounding.TranscriptIndex(text: text), discarded: &discarded)
    }

    static func halves(of text: String, minimumCharacters: Int = 4_000) -> (first: String, second: String)? {
        let lines = text.split(separator: "\n").map { $0 + "\n" }
        guard text.count >= minimumCharacters, lines.count > 1 else { return nil }
        var splitAt = 1
        var length = lines[0].count
        while splitAt < lines.count - 1, length + lines[splitAt].count <= text.count / 2 {
            length += lines[splitAt].count
            splitAt += 1
        }
        return (lines[..<splitAt].joined(), lines[splitAt...].joined())
    }

    /// Merge in code, never by asking the model to re-emit items: its output would grow with session length.
    static func assemble(
        extractions: [ChunkExtraction],
        discarded: [String],
        source: String,
        client: OllamaClient,
        context: CampaignContext?,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> SessionDigest {
        var discarded = discarded
        let preferred = sessionRosterNames(in: extractions, context: context)
        let properNouns = properNouns(in: source)
        let extractions = extractions.map {
            attributingToCharacters(
                $0, context: context, preferring: preferred, properNouns: properNouns, discarded: &discarded)
        }
        var digest = merge(extractions, context: context, preferring: preferred)
        discarded = collapsingRepeats(discarded)
        digest.discarded = discarded.isEmpty ? nil : discarded
        log("Merged \(extractions.count) chunk(s): \(digest.events.count) events, \(digest.npcs.count) NPCs, "
            + "\(digest.locations.count) locations, \(digest.plotThreads.count) plot threads, \(digest.quotes.count) quotes.")

        if let context {
            digest.npcs = digest.npcs.map { npc in
                var npc = npc
                npc.known = context.isKnownNPC(npc.name)
                return npc
            }
            digest.locations = digest.locations.map { location in
                var location = location
                location.known = context.isKnownLocation(location.name)
                return location
            }
            digest = respellingNames(in: digest, context: context)
        }
        if !discarded.isEmpty {
            log("Discarded \(discarded.count) item(s):")
            discarded.forEach { log("  ✗ \($0)") }
        } else {
            log("Grounding check passed: every item is backed by transcript evidence.")
        }

        if digest.quotes.count > maxQuotes {
            log("Picking the best \(maxQuotes) of \(digest.quotes.count) quotes…")
            digest.quotes = await pickQuotes(from: digest.quotes, client: client, log: log)
        }

        log("Writing summary…")
        digest.summary = try await summary(for: digest, context: context, client: client)
        log("Writing recap…")
        digest.recap = try await recap(for: digest, client: client)
        return digest
    }

    static let maxQuotes = 5

    struct QuotePicks: Codable {
        var picks: [Int]
    }

    static func pickQuotes(
        from quotes: [SessionDigest.Quote],
        client: OllamaClient,
        log: @escaping @Sendable (String) -> Void
    ) async -> [SessionDigest.Quote] {
        let list = quotes.enumerated().map { "[\($0.offset)] \($0.element.speaker): \($0.element.quote)" }
        do {
            let content = try await client.chat(
                system: """
                    From these numbered lines spoken at a tabletop RPG session, pick the most \
                    memorable: funny, dramatic, or in-character moments the table will want to \
                    remember. Return the numbers of at most \(maxQuotes) lines, best first.
                    """,
                user: list.joined(separator: "\n"),
                schema: DigestSchemas.quotePicks,
                temperature: 0,
                maxOutputTokens: 256
            )
            var chosen: [Int] = []
            for index in try JSONDecoder().decode(QuotePicks.self, from: Data(content.utf8)).picks
            where quotes.indices.contains(index) && !chosen.contains(index) {
                chosen.append(index)
            }
            if !chosen.isEmpty {
                return chosen.prefix(maxQuotes).sorted().map { quotes[$0] }
            }
            log("Quote selection returned no valid picks; keeping the first \(maxQuotes).")
        } catch {
            log("Quote selection skipped (\(error.localizedDescription)); keeping the first \(maxQuotes).")
        }
        return Array(quotes.prefix(maxQuotes))
    }

    static func summary(for digest: SessionDigest, context: CampaignContext?, client: OllamaClient) async throws -> String {
        var lines: [String] = []
        if let table = context?.characterMapDescription, !table.isEmpty {
            lines.append("At the table: \(table).\n")
        }
        lines.append("Events, in order:")
        lines += digest.events.map { "- \($0.who.map { "\($0): " } ?? "")\($0.what)" }
        if !digest.plotThreads.isEmpty {
            lines.append("\nPlot threads:")
            lines += digest.plotThreads.map { "- [\($0.status)] \($0.title)\($0.notes.map { ": \($0)" } ?? "")" }
        }
        return try await client.chat(
            system: """
                Write a factual 3-6 sentence summary of one tabletop RPG session from its list \
                of events and plot threads, following the order of events. Refer to player \
                characters by their character names, never to the players or the DM. Use only \
                what the list states: never add any event, name, or detail it does not contain. \
                Output only the summary text, no title or preamble.
                """,
            user: lines.joined(separator: "\n"),
            maxOutputTokens: 1024
        )
    }

    static func recap(for digest: SessionDigest, client: OllamaClient) async throws -> String {
        var verified = digest
        // `discarded` quotes the text of items that failed grounding; it must not feed the recap.
        verified.discarded = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digestJSON = String(decoding: try encoder.encode(verified), as: UTF8.self)
        return try await client.chat(
            system: """
                Write a "Previously on…" recap for the DM to read aloud at the start of the \
                next session. Address the party as "you". Dramatic delivery, but every fact \
                must come from the digest: never add any event, creature, object, place, or \
                danger that the digest does not mention. Rephrasing is fine; adding is not. \
                At most 120 words. Output only the recap text, no title or preamble.
                """,
            user: digestJSON,
            temperature: 0.4,
            maxOutputTokens: 512
        )
    }

    // MARK: - Rendering

    public static func markdown(for digest: SessionDigest) -> String {
        var out = "# \(digest.session ?? "Session digest")\n\n"
        if let playedOn = digest.playedOn { out += "*Played on \(playedOn)*\n\n" }
        out += "\(digest.summary)\n"
        if !digest.events.isEmpty {
            out += "\n## Events\n" + digest.events.map { "- **\($0.who ?? sceneLabel):** \($0.what)" }.joined(separator: "\n") + "\n"
        }
        if !digest.loot.isEmpty {
            out += "\n## Loot\n" + digest.loot.map { "- \($0.item)\($0.recipient.map { " → \($0)" } ?? "")\($0.notes.map { " (\($0))" } ?? "")" }.joined(separator: "\n") + "\n"
        }
        if !digest.npcs.isEmpty {
            out += "\n## NPCs\n" + digest.npcs.map { "- **\($0.name)**\($0.description.map { " — \($0)" } ?? "")\(heardAs($0.heardAs))" }.joined(separator: "\n") + "\n"
        }
        if !digest.locations.isEmpty {
            out += "\n## Locations\n" + digest.locations.map { "- **\($0.name)**\($0.description.map { " — \($0)" } ?? "")\(heardAs($0.heardAs))" }.joined(separator: "\n") + "\n"
        }
        if !digest.plotThreads.isEmpty {
            out += "\n## Plot threads\n" + digest.plotThreads.map { "- [\($0.status)] **\($0.title)**\($0.notes.map { " — \($0)" } ?? "")" }.joined(separator: "\n") + "\n"
        }
        if !digest.quotes.isEmpty {
            out += "\n## Quotes\n" + digest.quotes.map { "- “\($0.quote)” — \($0.speaker)" }.joined(separator: "\n") + "\n"
        }
        if let recap = digest.recap {
            out += "\n## Previously on…\n\(recap)\n"
        }
        if let discarded = digest.discarded, !discarded.isEmpty {
            out += "\n## Discarded\n" + discarded.map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        return out
    }

    public static let sceneLabel = "Scene"

    public static func heardAs(_ names: [String]?) -> String {
        guard let names, !names.isEmpty else { return "" }
        return " (heard as \(names.joined(separator: ", ")))"
    }
}
