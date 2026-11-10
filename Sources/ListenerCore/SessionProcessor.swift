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

    public init(
        modelVersion: AsrModelVersion = .v3,
        modelName: String = "parakeet-tdt-v3",
        exactSpeakers: Int? = nil,
        minSpeakers: Int? = nil,
        maxSpeakers: Int? = nil,
        voiceprintStoreURL: URL? = VoiceprintStore.defaultURL(),
        matchThreshold: Double = 0.45
    ) {
        self.modelVersion = modelVersion
        self.modelName = modelName
        self.exactSpeakers = exactSpeakers
        self.minSpeakers = minSpeakers
        self.maxSpeakers = maxSpeakers
        self.voiceprintStoreURL = voiceprintStoreURL
        self.matchThreshold = matchThreshold
    }
}

public enum SessionProcessor {

    public static func process(
        audioURL: URL,
        options: ProcessingOptions = ProcessingOptions(),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> Transcript {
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
        let segments = attribute(words: words, to: diarization.segments)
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
