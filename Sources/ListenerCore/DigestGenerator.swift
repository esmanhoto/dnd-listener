import Foundation

public enum DigestGenerator {

    static let extractionSystemPrompt = """
        You extract structured data from tabletop RPG session transcripts. The speakers are \
        real people at a table: a DM narrating and voicing NPCs, and players speaking both \
        as themselves and as their characters. Extract only what the transcript actually \
        supports — empty arrays are correct when nothing fits. Never invent names, items, \
        or events. "events" are notable in-game actions or scene beats. "loot" means items \
        the party actually acquires, loses, or is concretely offered during play — never \
        generic descriptions of treasure or riches in narration. "npcs" are in-game \
        characters voiced or described by the DM, never the real people at the table. \
        "quotes" are short, memorable lines worth remembering, attributed to the table \
        speaker who said them. A line reading "[the DM bookmarked this moment]" marks a \
        moment the DM flagged as important while playing — prioritize what happens around \
        it in "events".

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
        maxChunkCharacters: Int = 16_000,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SessionDigest {
        try await client.checkServer()

        let chunks = chunk(transcript: transcript, bookmarks: bookmarks, maxCharacters: maxChunkCharacters)
        log("Transcript split into \(chunks.count) chunk(s); extracting with \(client.model)…")

        let decoder = JSONDecoder()
        var extractions: [ChunkExtraction] = []
        var discardedDuringExtraction: [String] = []
        var rosterPreamble = ""
        if let roster = context?.rosterDescription, !roster.isEmpty {
            rosterPreamble = """
                Campaign roster — when the transcript refers to one of these (even misspelled \
                or indirectly, like "the scavenger"), use its canonical name:
                \(roster)

                """
        }
        for (index, text) in chunks.enumerated() {
            let started = Date()
            let content = try await client.chat(
                system: extractionSystemPrompt,
                user: rosterPreamble + "Transcript chunk \(index + 1) of \(chunks.count):\n\n\(text)",
                schema: DigestSchemas.chunkExtraction
            )
            let raw = try decoder.decode(ChunkExtraction.self, from: Data(content.utf8))
            let chunkIndex = Grounding.TranscriptIndex(text: text)
            let extraction = Grounding.verify(raw, against: chunkIndex, discarded: &discardedDuringExtraction)
            extractions.append(extraction)
            log(String(format: "Chunk %d/%d extracted in %.0fs (%d events, %d NPCs, %d threads)",
                       index + 1, chunks.count, Date().timeIntervalSince(started),
                       extraction.events.count, extraction.npcs.count, extraction.plotThreads.count))
        }

        var digest = try await merge(extractions: extractions, client: client, log: log)

        let fullIndex = Grounding.TranscriptIndex(
            text: transcript.segments.map(\.text).joined(separator: "\n"))
        digest.discarded = discardedDuringExtraction.isEmpty ? nil : discardedDuringExtraction
        digest = Grounding.verify(digest, against: fullIndex)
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
        }
        if let discarded = digest.discarded, !discarded.isEmpty {
            log("Grounding check discarded \(discarded.count) item(s):")
            discarded.forEach { log("  ✗ \($0)") }
        } else {
            log("Grounding check passed: every item is backed by transcript evidence.")
        }

        log("Writing recap…")
        digest.recap = try await recap(for: digest, client: client)
        digest.sourceTranscript = transcript.audioFile
        digest.createdAt = Date()
        digest.model = client.model
        return digest
    }

    // MARK: - Steps

    static func chunk(transcript: Transcript, bookmarks: [Double] = [], maxCharacters: Int) -> [String] {
        let names = Dictionary(uniqueKeysWithValues: transcript.speakers.map { ($0.id, $0.displayName) })
        var chunks: [String] = []
        var current = ""
        var remainingBookmarks = bookmarks.sorted()
        for segment in transcript.segments {
            var line = ""
            while let bookmark = remainingBookmarks.first, bookmark <= segment.end {
                line += "[the DM bookmarked this moment]\n"
                remainingBookmarks.removeFirst()
            }
            line += "\(names[segment.speaker] ?? segment.speaker): \(segment.text)\n"
            if !current.isEmpty, current.count + line.count > maxCharacters {
                chunks.append(current)
                current = ""
            }
            current += line
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    static func merge(
        extractions: [ChunkExtraction],
        client: OllamaClient,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> SessionDigest {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()

        let payload = try extractions.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            .enumerated()
            .map { "Chunk \($0.offset + 1):\n\($0.element)" }
            .joined(separator: "\n\n")

        log("Merging \(extractions.count) extraction(s) into the session digest…")
        let content = try await client.chat(
            system: """
                You merge per-chunk extractions from one tabletop RPG session into a single \
                session digest. Deduplicate entities that appear under different names when \
                the text makes clear they are the same (e.g. "the hooded stranger" later \
                named). Combine plot thread updates: a thread that is "new" in one chunk and \
                "advanced" later is one thread with the later status. Keep at most the 5 best \
                quotes. Write a factual 3-6 sentence summary of the session. Do not invent \
                anything that is not in the extractions, and carry each item's "evidence" \
                field through unchanged — the merged output is re-checked against the \
                transcript and items with altered evidence are discarded.
                """,
            user: payload,
            schema: DigestSchemas.digest
        )
        return try decoder.decode(SessionDigest.self, from: Data(content.utf8))
    }

    static func recap(for digest: SessionDigest, client: OllamaClient) async throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digestJSON = String(decoding: try encoder.encode(digest), as: UTF8.self)
        return try await client.chat(
            system: """
                Write a "Previously on…" recap for the DM to read aloud at the start of the \
                next session. Address the party as "you". Dramatic delivery, but every fact \
                must come from the digest: never add any event, creature, object, place, or \
                danger that the digest does not mention. Rephrasing is fine; adding is not. \
                At most 120 words. Output only the recap text, no title or preamble.
                """,
            user: digestJSON,
            temperature: 0.4
        )
    }

    // MARK: - Rendering

    public static func markdown(for digest: SessionDigest) -> String {
        var out = "# Session digest\n\n\(digest.summary)\n"
        if !digest.events.isEmpty {
            out += "\n## Events\n" + digest.events.map { "- \($0.who.map { "**\($0)**: " } ?? "")\($0.what)" }.joined(separator: "\n") + "\n"
        }
        if !digest.loot.isEmpty {
            out += "\n## Loot\n" + digest.loot.map { "- \($0.item)\($0.recipient.map { " → \($0)" } ?? "")\($0.notes.map { " (\($0))" } ?? "")" }.joined(separator: "\n") + "\n"
        }
        if !digest.npcs.isEmpty {
            out += "\n## NPCs\n" + digest.npcs.map { "- **\($0.name)**\($0.description.map { " — \($0)" } ?? "")" }.joined(separator: "\n") + "\n"
        }
        if !digest.locations.isEmpty {
            out += "\n## Locations\n" + digest.locations.map { "- **\($0.name)**\($0.description.map { " — \($0)" } ?? "")" }.joined(separator: "\n") + "\n"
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
            out += "\n## Discarded by grounding check\n" + discarded.map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        return out
    }
}
