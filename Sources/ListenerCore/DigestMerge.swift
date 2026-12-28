import Foundation

protocol DigestEntity {
    var evidence: String? { get set }
    var name: String { get set }
    var description: String? { get set }
    var heardAs: [String]? { get set }
}

extension SessionDigest.NPC: DigestEntity {}
extension SessionDigest.Location: DigestEntity {}

extension ChunkExtraction {
    func appending(_ other: ChunkExtraction) -> ChunkExtraction {
        ChunkExtraction(
            summary: [summary, other.summary].compactMap { $0 }.joined(separator: " "),
            events: events + other.events, loot: loot + other.loot, npcs: npcs + other.npcs,
            locations: locations + other.locations, plotThreads: plotThreads + other.plotThreads,
            quotes: quotes + other.quotes)
    }
}

extension DigestGenerator {

    static func merge(
        _ extractions: [ChunkExtraction], context: CampaignContext?, preferring preferred: Set<String> = []
    ) -> SessionDigest {
        let cast = context?.castNames ?? []
        let npcs = extractions.flatMap(\.npcs).map {
            canonical($0, roster: context?.npcs, cast: cast, preferring: preferred)
        }
        let locations = extractions.flatMap(\.locations).map {
            canonical($0, roster: context?.locations, cast: cast, preferring: preferred)
        }
        var seenQuotes = Set<String>()
        return SessionDigest(extraction: ChunkExtraction(
            events: extractions.flatMap(\.events),
            loot: extractions.flatMap(\.loot),
            npcs: mergeSameName(npcs, name: { $0.name }, combine: combineEntities),
            locations: mergeSameName(locations, name: { $0.name }, combine: combineEntities),
            plotThreads: mergeSameName(extractions.flatMap(\.plotThreads), name: { $0.title }, combine: combineThreads),
            quotes: extractions.flatMap(\.quotes).filter { seenQuotes.insert(normalizedKey($0.quote)).inserted }
        ))
    }

    /// Roster names the session mentions unambiguously; they settle names that sound like several entries.
    static func sessionRosterNames(in extractions: [ChunkExtraction], context: CampaignContext?) -> Set<String> {
        guard let context else { return [] }
        let npcs = extractions.flatMap(\.npcs).compactMap {
            rosterName(for: $0.name, in: context.npcs ?? [], cast: context.castNames, resolvingTies: false)
        }
        let locations = extractions.flatMap(\.locations).compactMap {
            rosterName(for: $0.name, in: context.locations ?? [], cast: context.castNames, resolvingTies: false)
        }
        return Set(npcs + locations)
    }

    /// Credits lines and actions to characters, never the DM; drops table talk, narration, people as NPCs and off-topic quest updates.
    static func attributingToCharacters(
        _ extraction: ChunkExtraction, context: CampaignContext?, preferring preferred: Set<String> = [],
        properNouns: Set<[Character]> = [], speakerOf: (String) -> String? = { _ in nil },
        discarded: inout [String]
    ) -> ChunkExtraction {
        guard let context else { return extraction }
        let characters = context.players.flatMap(\.characters).map { CampaignContext.NamedTerm(name: $0) }

        func mentionsDM(_ text: String) -> Bool {
            let words = Set(normalizedKey(text).split(separator: " ").map(String.init))
            return words.contains("dm") || context.dm.map { words.contains(normalizedKey($0)) } ?? false
        }
        func isDM(_ name: String) -> Bool {
            normalizedKey(name) == "dungeon master" || mentionsDM(name)
        }
        func player(named name: String) -> CampaignContext.PlayerRef? {
            let key = normalizedKey(name)
            return context.players.first { ([$0.name] + ($0.aliases ?? [])).map(normalizedKey).contains(key) }
        }
        func resolved(_ name: String) -> String? {
            if let player = player(named: name), player.characters.count == 1 { return player.characters[0] }
            return rosterName(for: name, in: characters)
                ?? rosterName(for: name, in: context.npcs ?? [], cast: context.castNames, preferring: preferred)
        }
        func character(_ name: String) -> String {
            let parts = name.split(whereSeparator: { $0 == "(" || $0 == ")" })
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if parts.count > 1, let known = parts.lazy.compactMap(resolved).first { return known }
            return resolved(name) ?? name
        }
        func isUnidentified(_ speaker: String) -> Bool {
            let key = normalizedKey(speaker)
            return key == "unknown" || (key.count > 1 && key.first == "s" && key.dropFirst().allSatisfy(\.isNumber))
        }
        let openThreads = Set((context.openThreads ?? []).map { normalizedKey($0.title) })
        func actor(of event: SessionDigest.Event) -> String? {
            if let who = event.who, !isDM(who) {
                let resolvedWho = character(who)
                let isFragment = event.what.first?.isLowercase == true
                if isFragment || mentions(significantWords(who) + significantWords(resolvedWho), in: event.what) {
                    return resolvedWho
                }
            }
            return leadingName(of: event.what).flatMap(resolved)
        }
        func isNamed<E: DigestEntity>(_ entity: E, roster: [CampaignContext.NamedTerm]) -> Bool {
            guard let rosterEntry = rosterName(for: entity.name, in: roster, cast: context.castNames, preferring: preferred),
                let term = roster.first(where: { $0.name == rosterEntry })
            else { return true }
            let words = ([entity.name, term.name] + (term.aliases ?? [])).flatMap(significantWords)
            return words.isEmpty || mentions(words, in: entity.evidence ?? "")
                || words.contains { word in properNouns.contains { keysAlike(soundKey(word), $0) } }
        }

        var result = extraction
        result.events = extraction.events.compactMap { event in
            guard !mentionsDM(event.what) else {
                discarded.append("event \"\(event.what)\" — table talk by the DM, not the story")
                return nil
            }
            var event = event
            event.what = inCharacter(event.what, context: context)
            event.who = actor(of: event)
            return event
        }
        result.quotes = extraction.quotes.compactMap { quote in
            guard !isDM(quote.speaker), !isUnidentified(quote.speaker), quote.quote.count <= maxQuoteCharacters
            else { return nil }
            guard !isRulesTalk(quote.quote) else {
                discarded.append("quote \"\(quote.quote)\" — rules talk, not an in-character line")
                return nil
            }
            var quote = quote
            quote.speaker = character(quote.speaker)
            if let said = speakerOf(quote.quote), rosterName(for: quote.speaker, in: characters) != nil {
                if isDM(said) {
                    discarded.append("quote \"\(quote.quote)\" — said by the DM, not \(quote.speaker)")
                    return nil
                }
                if let player = player(named: said), player.characters.count == 1 {
                    quote.speaker = player.characters[0]
                }
            }
            guard !isAddressed(quote.quote, to: quote.speaker) else {
                discarded.append("quote \"\(quote.quote)\" — addressed to \(quote.speaker), not said by them")
                return nil
            }
            return quote
        }
        result.plotThreads = extraction.plotThreads.compactMap { thread in
            guard openThreads.contains(normalizedKey(thread.title)) else { return thread }
            let titleWords = significantWords(thread.title)
            guard titleWords.isEmpty || mentions(titleWords, in: thread.evidence ?? "") else {
                discarded.append("plot thread \"\(thread.title)\" — the cited evidence is not about this quest")
                return nil
            }
            var thread = thread
            if thread.status == "resolved" { thread.status = "advanced" }
            return thread
        }
        result.locations = extraction.locations.filter { location in
            guard location.name.contains(where: \.isUppercase) else {
                discarded.append("location \"\(location.name)\" — not a named place")
                return false
            }
            guard isNamed(location, roster: context.locations ?? []) else {
                discarded.append("location \"\(location.name)\" — from the roster, but never named in the transcript")
                return false
            }
            return true
        }
        result.npcs = extraction.npcs.filter { npc in
            if isDM(npc.name) || player(named: npc.name) != nil {
                discarded.append("NPC \"\(npc.name)\" — a person at the table, not an NPC")
                return false
            }
            if rosterName(for: npc.name, in: characters) != nil {
                discarded.append("NPC \"\(npc.name)\" — a player character, not an NPC")
                return false
            }
            if (context.locations ?? []).contains(where: { normalizedKey($0.name) == normalizedKey(npc.name) }) {
                discarded.append("NPC \"\(npc.name)\" — a place, not a person")
                return false
            }
            guard isNamed(npc, roster: context.npcs ?? []) else {
                discarded.append("NPC \"\(npc.name)\" — from the roster, but never named in the transcript")
                return false
            }
            return true
        }
        return result
    }

    /// "Alex uses Investigation", "Sam's character casts" → "Brom uses Investigation", "Mirelle casts".
    static func inCharacter(_ text: String, context: CampaignContext) -> String {
        context.players.filter { $0.characters.count == 1 }.reduce(text) { text, player in
            let shortName = String(player.characters[0].split(separator: " ").first ?? "")
            return ([player.name] + (player.aliases ?? [])).reduce(text) { text, name in
                text.replacingOccurrences(
                    of: "\\b\(NSRegularExpression.escapedPattern(for: name))\\b('s character\\b)?(\\s*\\((as\\s+)?[^)]*\\))?",
                    with: NSRegularExpression.escapedTemplate(for: shortName),
                    options: [.regularExpression, .caseInsensitive])
            }
        }
    }

    /// A part's narration in character: player names become characters and sentences about the DM are dropped.
    static func storyOnly(_ narration: String, context: CampaignContext) -> String {
        let dmWords = ["dm"] + (context.dm.map { [normalizedKey($0)] } ?? [])
        var sentences: [String] = []
        narration.enumerateSubstrings(in: narration.startIndex..., options: .bySentences) { sentence, _, _, _ in
            guard let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty else { return }
            let words = Set(normalizedKey(sentence).split(separator: " ").map(String.init))
            if dmWords.allSatisfy({ !words.contains($0) }) { sentences.append(sentence) }
        }
        return inCharacter(sentences.joined(separator: " "), context: context)
    }

    static func respellingNames(in digest: SessionDigest, context: CampaignContext) -> SessionDigest {
        let respelled = respeller(for: digest, context: context)
        var digest = digest
        digest.events = digest.events.map { event in
            var event = event
            event.what = respelled(event.what)
            return event
        }
        digest.plotThreads = digest.plotThreads.map { thread in
            var thread = thread
            thread.title = respelled(thread.title)
            thread.notes = thread.notes.map(respelled)
            return thread
        }
        digest.npcs = digest.npcs.map { npc in
            var npc = npc
            npc.description = npc.description.map(respelled)
            return npc
        }
        digest.locations = digest.locations.map { location in
            var location = location
            location.description = location.description.map(respelled)
            return location
        }
        return digest
    }

    /// Rewrites misheard names in free text to the roster's spelling: "Andra attacks Amber" → "Endra attacks Ember".
    static func respeller(for digest: SessionDigest, context: CampaignContext) -> (String) -> String {
        func capitalisedWords(_ names: [String]) -> Set<String> {
            Set(names.flatMap { $0.split(whereSeparator: { !$0.isLetter }).map(String.init) }
                .filter { $0.first?.isUppercase == true })
        }
        let characters = context.players.flatMap(\.characters)
        let nameWords = capitalisedWords(
            characters + digest.npcs.filter { $0.known == true }.map(\.name)
                + digest.locations.filter { $0.known == true }.map(\.name))
        let roster = (context.npcs ?? []) + (context.locations ?? [])
        let rosterWords = capitalisedWords(characters + roster.flatMap { [$0.name] + ($0.aliases ?? []) })
        let canonicalWords = capitalisedWords(characters + roster.map(\.name))
        var aliasSpellings: [String: String?] = [:]
        for term in roster {
            let targets = capitalisedWords([term.name])
            for word in capitalisedWords(term.aliases ?? []) where !canonicalWords.contains(word) {
                let target = targets.min { editDistance(Array($0.lowercased()), Array(word.lowercased()))
                    < editDistance(Array($1.lowercased()), Array(word.lowercased())) }
                aliasSpellings[word] = aliasSpellings[word].map { $0 == target ? target : nil } ?? target
            }
        }

        func respelled(_ text: String) -> String {
            var result = ""
            var word = ""
            func flush() {
                if let spelling = aliasSpellings[word] ?? nil {
                    result += spelling
                } else if word.first?.isUppercase == true, !rosterWords.contains(word) {
                    let matches = nameWords.filter { soundsAlike(Substring(word), Substring($0)) }
                    result += matches.count == 1 ? matches.first! : word
                } else {
                    result += word
                }
                word = ""
            }
            for letter in text {
                if letter.isLetter {
                    word.append(letter)
                } else {
                    flush()
                    result.append(letter)
                }
            }
            flush()
            return result
        }
        return respelled
    }

    static let rulesWords: Set<String> = [
        "check", "checks", "roll", "rolls", "rolled", "initiative", "dc", "d20", "modifier",
    ]

    /// "Make a deception check", "roll initiative": the table running the game, not a line from the story.
    static func isRulesTalk(_ line: String) -> Bool {
        let words = normalizedKey(line).split(separator: " ").map(String.init)
        let phrase = " " + words.joined(separator: " ") + " "
        return words.contains(where: rulesWords.contains)
            || [" saving throw", " hit points", " spell slot", " bonus action"].contains { phrase.contains($0) }
    }

    /// Who the transcript says spoke a quote: the label of the one line holding it, nil when unclear.
    static func transcriptSpeaker(of quote: String, in lines: [(speaker: String, words: Set<String>)]) -> String? {
        let quoteWords = Grounding.tokens(of: quote)
        guard quoteWords.count >= 3 else { return nil }
        let holders = lines.filter { line in
            Double(quoteWords.filter(line.words.contains).count) / Double(quoteWords.count) >= 0.9
        }
        let speakers = Set(holders.map(\.speaker))
        return speakers.count == 1 ? speakers.first : nil
    }

    static func transcriptLines(_ source: String) -> [(speaker: String, words: Set<String>)] {
        source.split(separator: "\n").compactMap { line in
            guard let colon = line.range(of: ": ") else { return nil }
            return (String(line[..<colon.lowerBound]), Set(Grounding.tokens(of: String(line[colon.upperBound...]))))
        }
    }

    static let groupRecipients: Set<String> = ["party", "group", "everyone", "team", "all", "us"]

    /// "a healthy horse" and "horse" are one item; a recipient like "the party" names no one.
    static func combiningSameItems(_ loot: [SessionDigest.Loot]) -> [SessionDigest.Loot] {
        func words(_ item: String) -> Set<Substring> { Set(normalizedKey(item).split(separator: " ")) }
        var kept: [SessionDigest.Loot] = []
        for var item in loot {
            if let recipient = item.recipient, groupRecipients.contains(normalizedKey(recipient)) {
                item.recipient = nil
            }
            let itemWords = words(item.item)
            guard let same = kept.firstIndex(where: {
                let keptWords = words($0.item)
                return keptWords.isSubset(of: itemWords) || itemWords.isSubset(of: keptWords)
            }) else {
                kept.append(item)
                continue
            }
            if itemWords.count > words(kept[same].item).count { kept[same].item = item.item }
            kept[same].recipient = kept[same].recipient ?? item.recipient
            kept[same].notes = kept[same].notes ?? item.notes
        }
        return kept
    }

    /// Speech-to-text keeps stutters and fillers: "I I I cannot, uh, go" → "I cannot, go".
    static func tidied(_ quote: String) -> String {
        [
            ("\\b(?:uh|um|uhm|erm)\\b,?\\s*", ""),
            ("\\b([\\w']+)(?:\\s+\\1\\b)+", "$1"),
            ("\\s{2,}", " "),
        ].reduce(quote) { text, rule in
            text.replacingOccurrences(of: rule.0, with: rule.1, options: [.regularExpression, .caseInsensitive])
        }.trimmingCharacters(in: .whitespaces)
    }

    static func collapsingRepeats(_ lines: [String]) -> [String] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for line in lines {
            if counts[line] == nil { order.append(line) }
            counts[line, default: 0] += 1
        }
        return order.map { counts[$0]! > 1 ? "\($0) (×\(counts[$0]!))" : $0 }
    }

    static let maxQuoteCharacters = 200

    static let genericTitleWords: Set<String> = ["adventure", "quest", "fate", "story", "mission", "chapter", "thread"]

    /// The capitalised words a sentence opens with, up to the first comma: "Jakarom Brasswell attempts…" → "Jakarom Brasswell".
    static func leadingName(of text: String) -> String? {
        var words: [Substring] = []
        for word in text.split(separator: " ") {
            guard word.first?.isUppercase == true else { break }
            let trimmed = word.trimmingCharacters(in: .punctuationCharacters)
            let bare = trimmed.hasSuffix("'s") || trimmed.hasSuffix("’s") ? String(trimmed.dropLast(2)) : trimmed
            words.append(Substring(bare))
            if bare.count < word.count { break }
        }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    /// Whether a line names its own speaker other than to introduce them: "Ricard, please stop!" is said to Ricard.
    static func isAddressed(_ quote: String, to speaker: String) -> Bool {
        let names = significantWords(speaker)
        let tokens = Grounding.tokens(of: quote)
        var named = false
        for (i, token) in tokens.enumerated() where names.contains(where: { soundsAlike(Substring(token), $0) }) {
            let oneBefore = i > 0 ? tokens[i - 1] : ""
            let twoBefore = i > 1 ? "\(tokens[i - 2]) \(oneBefore)" : ""
            if ["am", "im", "named"].contains(oneBefore) || ["i m", "name is", "call me"].contains(twoBefore) { return false }
            named = true
        }
        return named
    }

    static func significantWords(_ name: String) -> [Substring] {
        normalizedKey(name).split(separator: " ").filter { $0.count >= 4 && !genericTitleWords.contains(String($0)) }
    }

    static func mentions(_ words: [Substring], in text: String) -> Bool {
        let textWords = normalizedKey(text).split(separator: " ")
        return words.contains { word in textWords.contains { soundsAlike(word, $0) } }
    }

    static func canonical<E: DigestEntity>(
        _ entity: E, roster: [CampaignContext.NamedTerm]?, cast: Set<String> = [], preferring preferred: Set<String> = []
    ) -> E {
        guard let name = rosterName(for: entity.name, in: roster ?? [], cast: cast, preferring: preferred),
            name != entity.name
        else { return entity }
        var entity = entity
        entity.heardAs = [entity.name]
        entity.name = name
        return entity
    }

    /// Tonight's cast first, then the whole roster: an exact name or alias wins, else the one entry that sounds
    /// like every word; ties go to `preferred`, then to the entry whose whole name or alias sounds like it.
    static func rosterName(
        for name: String, in roster: [CampaignContext.NamedTerm], cast: Set<String> = [],
        preferring preferred: Set<String> = [], resolvingTies: Bool = true
    ) -> String? {
        let words = normalizedKey(name).split(separator: " ")
        guard !words.isEmpty else { return nil }
        let soundsLikeAName = words.contains { !titles.contains(String($0)) && !connectives.contains(String($0)) }
        func forms(_ term: CampaignContext.NamedTerm) -> [[Substring]] {
            ([term.name] + (term.aliases ?? [])).map { normalizedKey($0).split(separator: " ") }
        }
        func contains(_ form: [Substring]) -> Bool {
            words.allSatisfy { word in form.contains { soundsAlike(word, $0) } }
        }
        func whole(_ form: [Substring]) -> Bool {
            form.count == words.count && zip(words, form).allSatisfy { soundsAlike($0, $1) }
        }
        func pick(from pool: [CampaignContext.NamedTerm]) -> String? {
            if let exact = pool.first(where: { forms($0).contains(words) }) { return exact.name }
            guard soundsLikeAName else { return nil }
            let matches = pool.filter { forms($0).contains(where: contains) }
            if matches.count == 1 { return matches[0].name }
            guard resolvingTies, matches.count > 1 else { return nil }
            let preferredMatches = matches.filter { preferred.contains($0.name) }
            if preferredMatches.count == 1 { return preferredMatches[0].name }
            let wholeMatches = matches.filter { forms($0).contains(where: whole) }
            return wholeMatches.count == 1 ? wholeMatches[0].name : nil
        }
        let castTerms = roster.filter { cast.contains($0.name) }
        return (castTerms.isEmpty ? nil : pick(from: castTerms)) ?? pick(from: roster)
    }

    static let connectives: Set<String> = ["of", "the", "and", "a", "an", "von", "van", "de", "du", "la", "le", "on", "in"]

    static let titles: Set<String> = [
        "captain", "lord", "lady", "sir", "dame", "king", "queen", "prince", "princess", "brother", "sister",
        "father", "mother", "old", "young", "guard", "master", "mister", "doctor", "elder", "lieutenant", "sergeant",
    ]

    /// Spelling-insensitive word match: Ricard/Rickard/Recard ~ Rikard, Marlow ~ Marlowe, Andra ~ Endra.
    static func soundsAlike(_ a: Substring, _ b: Substring) -> Bool {
        keysAlike(soundKey(a), soundKey(b))
    }

    static func keysAlike(_ a: [Character], _ b: [Character]) -> Bool {
        if a == b { return true }
        guard min(a.count, b.count) >= 5 else { return false }
        return editDistance(a, b) <= 1
    }

    /// Sound keys of the words capitalised mid-sentence, i.e. the names speech-to-text recognised as names.
    static func properNouns(in transcript: String) -> Set<[Character]> {
        var keys = Set<[Character]>()
        for line in transcript.split(whereSeparator: \.isNewline) {
            var sentenceStart = true
            for token in line.split(separator: " ") {
                let word = token.trimmingCharacters(in: .punctuationCharacters)
                if !sentenceStart, word.count >= 4, word.first?.isUppercase == true {
                    keys.insert(soundKey(Substring(word.lowercased())))
                }
                sentenceStart = token.last.map { ".?!:".contains($0) } ?? false
            }
        }
        return keys
    }

    static func soundKey(_ word: Substring) -> [Character] {
        let spelled = word.lowercased()
            .replacingOccurrences(of: "ck", with: "k")
            .replacingOccurrences(of: "ph", with: "f")
            .map { $0 == "c" ? "k" : $0 == "z" ? "s" : $0 }
        var key: [Character] = []
        for letter in spelled where key.last != letter { key.append(letter) }
        if key.count > 4, key.last == "e" { key.removeLast() }
        return key
    }

    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for (i, letterA) in a.enumerated() {
            var current = [i + 1]
            for (j, letterB) in b.enumerated() {
                current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (letterA == letterB ? 0 : 1)))
            }
            previous = current
        }
        return previous[b.count]
    }

    static func normalizedKey(_ text: String) -> String {
        var words = Grounding.tokens(of: text.folding(options: .diacriticInsensitive, locale: nil))
        if words.count > 1, ["the", "a", "an"].contains(words[0]) { words.removeFirst() }
        return words.joined(separator: " ")
    }

    static func mergeSameName<T>(_ items: [T], name: (T) -> String, combine: ([T]) -> T) -> [T] {
        var order: [String] = []
        var groups: [String: [T]] = [:]
        for item in items {
            let key = normalizedKey(name(item)).split(separator: " ").map { String(soundKey($0)) }.joined(separator: " ")
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(item)
        }
        return order.compactMap { groups[$0].map(combine) }
    }

    static func combineEntities<E: DigestEntity>(_ members: [E]) -> E {
        var entity = members[0]
        entity.description = members.compactMap(\.description).filter { !$0.isEmpty }.max { $0.count < $1.count }
        var seen: Set<String> = [normalizedKey(entity.name)]
        let heardAs = members.flatMap { $0.heardAs ?? [] }.filter { seen.insert(normalizedKey($0)).inserted }
        entity.heardAs = heardAs.isEmpty ? nil : heardAs
        return entity
    }

    static let threadProgress = ["new": 0, "advanced": 1, "resolved": 2]

    static func combineThreads(_ members: [SessionDigest.PlotThread]) -> SessionDigest.PlotThread {
        var thread = members[0]
        if let furthest = members.max(by: { threadProgress[$0.status, default: 0] < threadProgress[$1.status, default: 0] }) {
            thread.status = furthest.status
            thread.evidence = furthest.evidence
        }
        var seenNotes = Set<String>()
        let notes = members.compactMap(\.notes).filter { !$0.isEmpty && seenNotes.insert(normalizedKey($0)).inserted }
        thread.notes = notes.isEmpty ? nil : notes.joined(separator: " ")
        return thread
    }
}
