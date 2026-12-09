import Foundation

/// LLM-assisted repair of speaker attribution: the model proposes corrections
/// from dialogue context, and deterministic checks decide what gets applied.
public enum AttributionRepair {

    struct Correction: Codable {
        let segment: Int
        let currentSpeaker: String
        let proposedSpeaker: String
        let reason: String
        let evidence: String
    }

    struct CorrectionList: Codable {
        let corrections: [Correction]
    }

    static var schema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "corrections": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "segment": ["type": "integer"],
                            "currentSpeaker": ["type": "string"],
                            "proposedSpeaker": ["type": "string"],
                            "reason": ["type": "string"],
                            "evidence": [
                                "type": "string",
                                "description": "Short verbatim quote from the transcript proving the correction.",
                            ],
                        ],
                        "required": ["segment", "currentSpeaker", "proposedSpeaker", "reason", "evidence"],
                    ],
                ]
            ],
            "required": ["corrections"],
        ]
    }

    static let systemPrompt = """
        You review speaker attribution in a tabletop RPG session transcript. Voice \
        diarization sometimes assigns a line to the wrong person at the table. You see \
        numbered segments as "[index] Name: text".

        Work in two steps. STEP 1: from segments where attribution is unambiguous, build \
        the mapping of player to character — each player consistently narrates their OWN \
        character's actions ("Kaelen pulls his hood up" spoken by Kaelen's player, "I ready \
        my shield" spoken as their character). STEP 2: find segments that CONTRADICT that \
        mapping: a segment narrating character X's actions or speaking in X's first person, \
        but labeled with a player who is not X's player. Also use explicit cues such as \
        "that was me" immediately after a line, or an answer to a question addressed to a \
        named character. The DM narrates everyone and voices NPCs, so segments labeled with \
        the DM's name are almost never wrong.

        A correction means: this exact segment's words were spoken by a DIFFERENT person at \
        the table, and you name that person. Propose one ONLY when the mapping makes the \
        current label clearly wrong. The vast majority of labels are correct; when in doubt, \
        propose nothing — an empty list is a good answer. In "evidence", quote the segment's \
        own words verbatim. In "reason", state the rule concisely, e.g. "narrates Brom in \
        first person; Brom is Staffan's character".
        """

    public static func repair(
        transcript: Transcript,
        client: OllamaClient,
        context: CampaignContext? = CampaignContext.load(),
        maxChunkCharacters: Int = 16_000,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> Transcript {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Repairing speaker attribution")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        try await client.checkServer()

        let names = Dictionary(uniqueKeysWithValues: transcript.speakers.map { ($0.id, $0.displayName) })
        let numberedLines = transcript.segments.enumerated().map { index, segment in
            "[\(index)] \(names[segment.speaker] ?? segment.speaker): \(segment.text)"
        }

        var roster = transcript.speakers
            .map { "\($0.displayName)\($0.attribution == .dmFallback ? " (DM, doing a voice)" : "")" }
            .joined(separator: ", ")
        if let map = context?.characterMapDescription, !map.isEmpty {
            roster += ".\nGround-truth player-character mapping (use this instead of inferring): \(map)"
        }

        var chunks: [[String]] = [[]]
        var currentCount = 0
        for line in numberedLines {
            if currentCount > 0, currentCount + line.count > maxChunkCharacters {
                chunks.append([])
                currentCount = 0
            }
            chunks[chunks.count - 1].append(line)
            currentCount += line.count
        }

        log("Repair pass: reviewing \(transcript.segments.count) segments in \(chunks.count) chunk(s)…")
        let decoder = JSONDecoder()
        var proposed: [Correction] = []
        for (index, chunk) in chunks.enumerated() {
            let content = try await client.chat(
                system: systemPrompt,
                user: "Speakers at the table: \(roster).\n\nTranscript part \(index + 1) of \(chunks.count):\n\n"
                    + chunk.joined(separator: "\n"),
                schema: schema,
                temperature: 0.1,
                think: true
            )
            let list = try decoder.decode(CorrectionList.self, from: Data(content.utf8))
            proposed.append(contentsOf: list.corrections)
        }

        return apply(proposed, to: transcript, log: log)
    }

    static func apply(
        _ proposed: [Correction],
        to transcript: Transcript,
        log: @escaping @Sendable (String) -> Void
    ) -> Transcript {
        guard !proposed.isEmpty else {
            log("Repair pass: no corrections proposed.")
            return transcript
        }

        let cap = max(3, transcript.segments.count / 10)
        guard proposed.count <= cap else {
            log("Repair pass: model proposed \(proposed.count) corrections (cap \(cap)) — rejecting the whole batch as unreliable.")
            return transcript
        }

        let names = Dictionary(uniqueKeysWithValues: transcript.speakers.map { ($0.id, $0.displayName) })
        // Player display name → primary cluster id (the one with the most speech).
        var primaryCluster: [String: String] = [:]
        for speaker in transcript.speakers.sorted(by: { $0.totalSeconds > $1.totalSeconds }) {
            let key = speaker.displayName.lowercased()
            if primaryCluster[key] == nil { primaryCluster[key] = speaker.id }
        }
        let index = Grounding.TranscriptIndex(text: transcript.segments.map(\.text).joined(separator: "\n"))

        var segments = transcript.segments
        var audit: [String] = transcript.repairs ?? []

        for correction in proposed {
            let targetKey = correction.proposedSpeaker.lowercased()
            guard segments.indices.contains(correction.segment) else {
                log("  ✗ rejected: segment \(correction.segment) does not exist")
                continue
            }
            let segment = segments[correction.segment]
            let currentName = names[segment.speaker] ?? segment.speaker
            guard currentName.lowercased() == correction.currentSpeaker.lowercased()
                || segment.speaker.lowercased() == correction.currentSpeaker.lowercased()
            else {
                log("  ✗ rejected: segment \(correction.segment) is \(currentName), not \(correction.currentSpeaker)")
                continue
            }
            guard let newClusterID = primaryCluster[targetKey] ?? transcript.speakers.first(where: { $0.id.lowercased() == targetKey })?.id
            else {
                log("  ✗ rejected: '\(correction.proposedSpeaker)' is not at this table")
                continue
            }
            guard newClusterID != segment.speaker else { continue }
            guard Grounding.supportScore(correction.evidence, index: index) >= 0.7 else {
                log("  ✗ rejected: evidence for segment \(correction.segment) not found in transcript")
                continue
            }

            segments[correction.segment] = Transcript.Segment(
                speaker: newClusterID,
                start: segment.start,
                end: segment.end,
                text: segment.text,
                originalSpeaker: segment.originalSpeaker ?? segment.speaker)
            let stamp = String(
                format: "%d:%02d:%02d", Int(segment.start) / 3600, (Int(segment.start) % 3600) / 60,
                Int(segment.start) % 60)
            audit.append(
                "segment \(correction.segment) [\(stamp)] \(currentName) → \(correction.proposedSpeaker): \(correction.reason)")
            log("  ✓ segment \(correction.segment) [\(stamp)] \(currentName) → \(correction.proposedSpeaker) (\(correction.reason))")
        }

        var repaired = Transcript(
            version: transcript.version,
            audioFile: transcript.audioFile,
            createdAt: transcript.createdAt,
            durationSeconds: transcript.durationSeconds,
            asrModel: transcript.asrModel,
            speakers: transcript.speakers,
            segments: segments)
        repaired.repairs = audit.isEmpty ? nil : audit
        return repaired
    }
}
