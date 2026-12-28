import Foundation

/// Deterministic checks that extracted items are actually supported by the
/// transcript. The LLM must cite verbatim evidence; anything whose evidence
/// cannot be found in the transcript is discarded. This is the hallucination
/// guard — it runs in code, not in the model.
public enum Grounding {

    public struct TranscriptIndex: Sendable {
        let tokenSet: Set<String>
        let normalizedText: String

        public init(text: String) {
            let tokens = Grounding.tokens(of: text)
            self.tokenSet = Set(tokens)
            self.normalizedText = tokens.joined(separator: " ")
        }
    }

    static func tokens(of text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Fraction of the evidence's meaningful tokens present in the transcript.
    static func supportScore(_ evidence: String, index: TranscriptIndex) -> Double {
        let meaningful = tokens(of: evidence).filter { $0.count > 2 }
        guard !meaningful.isEmpty else { return 0 }
        let hits = meaningful.filter { index.tokenSet.contains($0) }.count
        return Double(hits) / Double(meaningful.count)
    }

    /// Whether a quote appears near-verbatim (as a normalized substring) in the transcript.
    static func isVerbatim(_ quote: String, index: TranscriptIndex) -> Bool {
        let normalized = tokens(of: quote).joined(separator: " ")
        guard !normalized.isEmpty else { return false }
        return index.normalizedText.contains(normalized)
    }

    public static func verify(
        _ digest: SessionDigest,
        against index: TranscriptIndex,
        evidenceThreshold: Double = 0.7,
        quoteThreshold: Double = 0.85
    ) -> SessionDigest {
        var verified = digest
        var discarded: [String] = digest.discarded ?? []

        func supported(_ evidence: String?, describing item: String, kind: String) -> Bool {
            guard let evidence, !evidence.isEmpty else {
                discarded.append("\(kind) \"\(item)\" — no evidence cited")
                return false
            }
            let score = supportScore(evidence, index: index)
            guard score >= evidenceThreshold else {
                discarded.append(
                    String(format: "%@ \"%@\" — evidence not found in transcript (support %.0f%%)",
                           kind, item, score * 100))
                return false
            }
            return true
        }

        verified.events = digest.events.filter { supported($0.evidence, describing: $0.what, kind: "event") }
        verified.loot = digest.loot.filter { supported($0.evidence, describing: $0.item, kind: "loot") }
        verified.npcs = digest.npcs.filter { supported($0.evidence, describing: $0.name, kind: "NPC") }
        verified.locations = digest.locations.filter { supported($0.evidence, describing: $0.name, kind: "location") }
        verified.plotThreads = digest.plotThreads.filter { supported($0.evidence, describing: $0.title, kind: "plot thread") }
        verified.quotes = digest.quotes.filter { quote in
            if isVerbatim(quote.quote, index: index) { return true }
            let score = supportScore(quote.quote, index: index)
            if score >= quoteThreshold { return true }
            discarded.append(
                String(format: "quote \"%@…\" — not found verbatim in transcript (support %.0f%%)",
                       String(quote.quote.prefix(50)), score * 100))
            return false
        }

        verified.discarded = discarded.isEmpty ? nil : discarded
        return verified
    }

    public static func verify(
        _ extraction: ChunkExtraction,
        against index: TranscriptIndex,
        discarded: inout [String]
    ) -> ChunkExtraction {
        var digest = SessionDigest(extraction: extraction)
        digest = verify(digest, against: index)
        discarded.append(contentsOf: digest.discarded ?? [])
        return ChunkExtraction(
            summary: extraction.summary, events: digest.events, loot: digest.loot, npcs: digest.npcs,
            locations: digest.locations, plotThreads: digest.plotThreads, quotes: digest.quotes)
    }
}
