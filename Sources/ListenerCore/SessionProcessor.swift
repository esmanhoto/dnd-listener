import FluidAudio
import Foundation

public struct ProcessingOptions: Sendable {
    public var modelVersion: AsrModelVersion
    public var modelName: String
    public var exactSpeakers: Int?
    public var minSpeakers: Int?
    public var maxSpeakers: Int?
    public var voiceprintStoreURL: URL?
    /// Max cosine distance for a cluster to count as a voiceprint match.
    /// Same-speaker ~<0.3, different speakers ~>0.7; 0.45 leaves margin for
    /// character voices drifting from the enrolled table voice.
    public var matchThreshold: Double
    /// Campaign knowledge for vocabulary boosting; nil disables the pass.
    public var campaignContext: CampaignContext?

    public init(
        modelVersion: AsrModelVersion = .v3,
        modelName: String = "parakeet-tdt-v3",
        exactSpeakers: Int? = nil,
        minSpeakers: Int? = nil,
        maxSpeakers: Int? = nil,
        voiceprintStoreURL: URL? = VoiceprintStore.defaultURL(),
        matchThreshold: Double = 0.45,
        campaignContext: CampaignContext? = CampaignContext.load()
    ) {
        self.modelVersion = modelVersion
        self.modelName = modelName
        self.exactSpeakers = exactSpeakers
        self.minSpeakers = minSpeakers
        self.maxSpeakers = maxSpeakers
        self.voiceprintStoreURL = voiceprintStoreURL
        self.matchThreshold = matchThreshold
        self.campaignContext = campaignContext
    }
}

public enum SessionProcessor {

    public static func process(
        audioURL: URL,
        options: ProcessingOptions = ProcessingOptions(),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> Transcript {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Transcribing a session")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        log("Loading ASR models (\(options.modelName))…")
        let asrModels = try await AsrModels.downloadAndLoad(version: options.modelVersion)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(asrModels)

        log("Transcribing \(audioURL.lastPathComponent)…")
        var decoderState = try TdtDecoderState()
        let asrResult = try await asr.transcribe(audioURL, decoderState: &decoderState)
        log(String(format: "ASR done: %.1f min of audio in %.1fs (%.0fx realtime)",
                   asrResult.duration / 60, asrResult.processingTime, asrResult.rtfx))

        var diarizerConfig = OfflineDiarizerConfig.default
        diarizerConfig.postProcessing.exclusiveSegments = true
        if let exact = options.exactSpeakers {
            diarizerConfig = diarizerConfig.withSpeakers(exactly: exact)
        } else if options.minSpeakers != nil || options.maxSpeakers != nil {
            diarizerConfig = diarizerConfig.withSpeakers(min: options.minSpeakers, max: options.maxSpeakers)
        }
        diarizerConfig.postProcessing.exclusiveSegments = true

        log("Loading diarization models…")
        let diarizer = OfflineDiarizerManager(config: diarizerConfig)
        try await diarizer.prepareModels()

        log("Diarizing…")
        let diarization = try await diarizer.process(audioURL)
        log("Diarization done: \(Set(diarization.segments.map(\.speakerId)).count) speakers, \(diarization.segments.count) segments")

        let words = buildWordTimings(from: asrResult.tokenTimings ?? [])
        var segments = attribute(words: words, to: diarization.segments)

        if let context = options.campaignContext {
            do {
                segments = try await boostVocabulary(
                    in: segments, context: context,
                    tokenTimings: asrResult.tokenTimings ?? [],
                    audioURL: audioURL, log: log)
            } catch {
                log("Vocabulary boosting skipped: \(error.localizedDescription)")
            }
            segments = substituteAliases(in: segments, context: context, log: log)
        }
        var speakers = speakerSummaries(from: diarization)

        if let storeURL = options.voiceprintStoreURL,
            let store = try? VoiceprintStore.load(from: storeURL),
            !store.players.isEmpty
        {
            speakers = identify(speakers: speakers, store: store, threshold: options.matchThreshold)
            for speaker in speakers {
                switch speaker.attribution {
                case .voiceprint:
                    log(String(format: "%@ → %@ (voiceprint \"%@\", distance %.2f)",
                               speaker.id, speaker.player ?? "?", speaker.matchedVoiceprint ?? "?",
                               speaker.matchDistance ?? 0))
                case .dmFallback:
                    log(String(format: "%@ → %@ (no voiceprint match%@; closed-world DM fallback)",
                               speaker.id, speaker.player ?? "?",
                               speaker.matchDistance.map { String(format: ", nearest %.2f", $0) } ?? ""))
                default:
                    log("\(speaker.id) → unmatched (enroll it: dndl enroll <transcript.json> --speaker \(speaker.id) --player <name>)")
                }
            }
        }

        return Transcript(
            audioFile: audioURL.lastPathComponent,
            durationSeconds: asrResult.duration,
            asrModel: options.modelName,
            speakers: speakers,
            segments: segments
        )
    }

    // MARK: - Campaign vocabulary boosting

    /// Rescore each utterance against CTC acoustic evidence so campaign proper
    /// nouns ("Drakenheim", player and NPC names) transcribe correctly.
    /// Segment-level because rescoring outputs text without updated timings —
    /// per-utterance, the text is the unit we keep.
    static func boostVocabulary(
        in segments: [Transcript.Segment],
        context: CampaignContext,
        tokenTimings: [TokenTiming],
        audioURL: URL,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> [Transcript.Segment] {
        let terms = context.vocabularyTerms()
        guard !terms.isEmpty else { return segments }

        log("Boosting \(terms.count) campaign vocabulary term(s)…")
        let ctcModels = try await CtcModels.downloadAndLoad()
        let vocabulary = CustomVocabularyContext(
            terms: terms.map { CustomVocabularyTerm(text: $0.text, aliases: $0.aliases.isEmpty ? nil : $0.aliases) })
        // Dictation-safe thresholds: a wrong replacement in a transcript costs
        // more than a miss (the default recall-favoring setting turned filler
        // "uh"s into player names).
        let session = try await VocabularyBoostingSession(
            vocabulary: vocabulary, ctcModels: ctcModels,
            thresholds: .init(cbw: 0, minSimilarity: 0.7))
        let samples = try AudioConverter().resampleAudioFile(audioURL)
        let sampleRate = 16_000.0

        var boosted: [Transcript.Segment] = []
        var replacedCount = 0
        for segment in segments {
            let startSample = max(0, Int(segment.start * sampleRate))
            let endSample = min(samples.count, Int(segment.end * sampleRate))
            let localTokens = tokenTimings
                .filter { ($0.startTime + $0.endTime) / 2 >= segment.start && ($0.startTime + $0.endTime) / 2 <= segment.end }
                .map {
                    TokenTiming(
                        token: $0.token, tokenId: $0.tokenId,
                        startTime: $0.startTime - segment.start, endTime: $0.endTime - segment.start,
                        confidence: $0.confidence)
                }
            guard startSample < endSample, !localTokens.isEmpty else {
                boosted.append(segment)
                continue
            }
            let output = await session.rescore(
                text: segment.text,
                tokenTimings: localTokens,
                audioSamples: Array(samples[startSample..<endSample]))
            if let output, output.wasModified {
                replacedCount += output.replacements.filter(\.shouldReplace).count
                boosted.append(
                    Transcript.Segment(
                        speaker: segment.speaker, start: segment.start, end: segment.end,
                        text: output.text, originalSpeaker: segment.originalSpeaker))
            } else {
                boosted.append(segment)
            }
        }
        log("Vocabulary boosting applied \(replacedCount) replacement(s).")
        return boosted
    }

    /// Declared aliases are dictionary statements ("Christian" always means
    /// Chrystian at this table), so they apply as exact word substitutions —
    /// acoustic boosting can't decide between perfect homophones.
    static func substituteAliases(
        in segments: [Transcript.Segment],
        context: CampaignContext,
        log: @escaping @Sendable (String) -> Void
    ) -> [Transcript.Segment] {
        var substitutions: [(pattern: NSRegularExpression, canonical: String)] = []
        for (canonical, aliases) in context.aliasMap() {
            for alias in aliases {
                let escaped = NSRegularExpression.escapedPattern(for: alias)
                if let regex = try? NSRegularExpression(
                    pattern: "\\b\(escaped)\\b", options: [.caseInsensitive])
                {
                    substitutions.append((regex, canonical))
                }
            }
        }
        guard !substitutions.isEmpty else { return segments }

        var count = 0
        let result = segments.map { segment in
            var text = segment.text
            for (regex, canonical) in substitutions {
                let range = NSRange(text.startIndex..., in: text)
                let matches = regex.numberOfMatches(in: text, range: range)
                if matches > 0 {
                    count += matches
                    text = regex.stringByReplacingMatches(
                        in: text, range: range, withTemplate: canonical)
                }
            }
            guard text != segment.text else { return segment }
            return Transcript.Segment(
                speaker: segment.speaker, start: segment.start, end: segment.end,
                text: text, originalSpeaker: segment.originalSpeaker)
        }
        if count > 0 { log("Alias substitution applied \(count) replacement(s).") }
        return result
    }

    // MARK: - Word → speaker attribution

    static func attribute(
        words: [WordTiming],
        to diarizationSegments: [TimedSpeakerSegment],
        maxAttachGap: Double = 2.0,
        utteranceBreak: Double = 1.5
    ) -> [Transcript.Segment] {
        let spans = diarizationSegments
            .map { (speaker: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds)) }
            .sorted { $0.start < $1.start }

        func speaker(forWordAt mid: Double) -> String {
            guard !spans.isEmpty else { return "UNKNOWN" }
            var low = 0
            var high = spans.count - 1
            var candidate = 0
            while low <= high {
                let probe = (low + high) / 2
                if spans[probe].start <= mid {
                    candidate = probe
                    low = probe + 1
                } else {
                    high = probe - 1
                }
            }
            let current = spans[candidate]
            if mid <= current.end { return current.speaker }
            let gapAfter = mid - current.end
            let next = candidate + 1 < spans.count ? spans[candidate + 1] : nil
            let gapBefore = next.map { $0.start - mid } ?? .infinity
            let nearestGap = min(gapAfter, gapBefore)
            guard nearestGap <= maxAttachGap else { return "UNKNOWN" }
            return gapAfter <= gapBefore ? current.speaker : next!.speaker
        }

        var segments: [Transcript.Segment] = []
        var runWords: [WordTiming] = []
        var runSpeaker = ""

        func flush() {
            guard let first = runWords.first, let last = runWords.last else { return }
            segments.append(
                Transcript.Segment(
                    speaker: runSpeaker,
                    start: first.startTime,
                    end: last.endTime,
                    text: runWords.map(\.word).joined(separator: " ")
                ))
            runWords.removeAll()
        }

        for word in words {
            let mid = (word.startTime + word.endTime) / 2
            let wordSpeaker = speaker(forWordAt: mid)
            let pause = runWords.last.map { word.startTime - $0.endTime } ?? 0
            if wordSpeaker != runSpeaker || pause > utteranceBreak {
                flush()
                runSpeaker = wordSpeaker
            }
            runWords.append(word)
        }
        flush()
        return segments
    }

    /// Re-matches an existing transcript's speakers against the voiceprint store; segments are untouched.
    public static func reidentify(
        _ transcript: Transcript, store: VoiceprintStore, threshold: Double = ProcessingOptions().matchThreshold
    ) -> Transcript {
        var result = Transcript(
            version: transcript.version,
            audioFile: transcript.audioFile,
            createdAt: transcript.createdAt,
            durationSeconds: transcript.durationSeconds,
            asrModel: transcript.asrModel,
            speakers: identify(speakers: transcript.speakers, store: store, threshold: threshold),
            segments: transcript.segments)
        result.repairs = transcript.repairs
        return result
    }

    static func identify(
        speakers: [Transcript.Speaker],
        store: VoiceprintStore,
        threshold: Double
    ) -> [Transcript.Speaker] {
        speakers.map { speaker in
            var resolved = speaker
            let match = speaker.embedding.flatMap { store.bestMatch(for: $0) }
            if let match, match.distance <= threshold {
                resolved.player = match.playerName
                resolved.attribution = .voiceprint
                resolved.matchedVoiceprint = match.voiceprintLabel
                resolved.matchDistance = match.distance
            } else if let dm = store.dmName {
                resolved.player = dm
                resolved.attribution = .dmFallback
                resolved.matchDistance = match?.distance
            } else {
                resolved.attribution = .unmatched
                resolved.matchDistance = match?.distance
            }
            return resolved
        }
    }

    static func speakerSummaries(from diarization: DiarizationResult) -> [Transcript.Speaker] {
        var totals: [String: Double] = [:]
        for segment in diarization.segments {
            totals[segment.speakerId, default: 0] += Double(segment.durationSeconds)
        }
        return totals
            .sorted { $0.value > $1.value }
            .map { id, total in
                Transcript.Speaker(
                    id: id,
                    totalSeconds: (total * 10).rounded() / 10,
                    embedding: diarization.speakerDatabase?[id]
                )
            }
    }
}
