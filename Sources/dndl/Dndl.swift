import ArgumentParser
import FluidAudio
import Foundation
import ListenerCore

@main
struct Dndl: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dndl",
        abstract: "D&D Listener — record, transcribe, and digest tabletop sessions.",
        subcommands: [
            ProcessCommand.self, RecordCommand.self, PlayersCommand.self, EnrollCommand.self,
            IdentifyCommand.self, RepairCommand.self, DigestCommand.self,
        ]
    )
}

struct IdentifyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "identify",
        abstract: "Re-match a transcript's speakers against the enrolled voiceprints, without re-transcribing."
    )

    @Argument(help: "Path to a .transcript.json produced by 'dndl process'.")
    var transcript: String

    func run() throws {
        let transcriptURL = URL(fileURLWithPath: (transcript as NSString).expandingTildeInPath)
        let identified = SessionProcessor.reidentify(
            try Transcript.load(from: transcriptURL), store: try VoiceprintStore.load())

        let baseName = transcriptURL.lastPathComponent.replacingOccurrences(
            of: ".transcript.json", with: "")
        try identified.write(to: transcriptURL.deletingLastPathComponent(), baseName: baseName)
        for speaker in identified.speakers {
            let distance = speaker.matchDistance.map { String(format: ", distance %.2f", $0) } ?? ""
            print("\(speaker.id) → \(speaker.player ?? "unmatched") (\(speaker.attribution?.rawValue ?? "?")\(distance))")
        }
    }
}

struct RepairCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "repair",
        abstract: "Fix misattributed speakers from dialogue context via the local LLM."
    )

    @Argument(help: "Path to a .transcript.json produced by 'dndl process'.")
    var transcript: String

    @Option(help: "Ollama base URL.")
    var endpoint: String = "http://localhost:11434"

    @Option(help: "Model name as known to Ollama.")
    var llm: String = "qwen3:32b"

    func run() async throws {
        let transcriptURL = URL(fileURLWithPath: (transcript as NSString).expandingTildeInPath)
        let parsed = try Transcript.load(from: transcriptURL)

        guard let baseURL = URL(string: endpoint) else {
            throw ValidationError("Invalid endpoint URL: \(endpoint)")
        }
        let repaired = try await AttributionRepair.repair(
            transcript: parsed, client: OllamaClient(baseURL: baseURL, model: llm)
        ) { print($0) }

        let baseName = transcriptURL.lastPathComponent.replacingOccurrences(
            of: ".transcript.json", with: "")
        try repaired.write(to: transcriptURL.deletingLastPathComponent(), baseName: baseName)
        print("\(repaired.repairs?.count ?? 0) repair(s) recorded in \(transcriptURL.lastPathComponent).")
    }
}

struct DigestCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "digest",
        abstract: "Extract a structured session digest and recap from a transcript via a local LLM."
    )

    @Argument(help: "Path to a .transcript.json produced by 'dndl process'.")
    var transcript: String

    @Option(help: "Ollama base URL.")
    var endpoint: String = "http://localhost:11434"

    @Option(help: "Model name as known to Ollama.")
    var llm: String = "qwen3:32b"

    @Option(name: .shortAndLong, help: "Output directory (default: alongside the transcript).")
    var output: String?

    @Option(help: "Seconds to wait for each LLM reply.")
    var timeout: Double = 900

    @Flag(help: "Extract again even when a saved extraction for this transcript can be reused.")
    var fresh = false

    @Flag(help: "Reuse the saved extraction even if the roster or prompt changed: only the merge, summary and recap run.")
    var reuseExtraction = false

    func run() async throws {
        let transcriptURL = URL(fileURLWithPath: (transcript as NSString).expandingTildeInPath)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let parsed = try decoder.decode(Transcript.self, from: Data(contentsOf: transcriptURL))

        guard let baseURL = URL(string: endpoint) else {
            throw ValidationError("Invalid endpoint URL: \(endpoint)")
        }
        let client = OllamaClient(baseURL: baseURL, model: llm, requestTimeout: timeout)

        let outputDirectory = output.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? transcriptURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let base = transcriptURL.lastPathComponent.replacingOccurrences(of: ".transcript.json", with: "")
        let cacheURL = outputDirectory.appendingPathComponent("\(base).extractions.json")
        if fresh { try? FileManager.default.removeItem(at: cacheURL) }

        let started = Date()
        let digest = try await DigestGenerator.generate(
            transcript: parsed, client: client,
            bookmarks: Bookmarks.load(fromSessionDirectory: transcriptURL.deletingLastPathComponent()),
            playedOn: SessionStore.playedOn(sessionDirectory: transcriptURL.deletingLastPathComponent()),
            extractionCache: cacheURL,
            reuseStaleExtraction: reuseExtraction
        ) {
            print($0)
            fflush(stdout)
        }

        let jsonURL = outputDirectory.appendingPathComponent("\(base).session-digest.json")
        let mdURL = outputDirectory.appendingPathComponent("\(base).session-digest.md")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(digest).write(to: jsonURL)
        try DigestGenerator.markdown(for: digest).write(to: mdURL, atomically: true, encoding: .utf8)

        print(String(format: "\nDone in %.0fs", Date().timeIntervalSince(started)))
        print("Digest:   \(jsonURL.path)")
        print("Readable: \(mdURL.path)")
        print("\n" + DigestGenerator.markdown(for: digest))
    }
}

struct PlayersCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "players",
        abstract: "Manage the table's players and their voiceprints.",
        subcommands: [Add.self, List.self],
        defaultSubcommand: List.self
    )

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add a player.")

        @Argument(help: "Player name.")
        var name: String

        @Flag(help: "Mark this player as the DM (unmatched voices fall back to them).")
        var dm = false

        func run() throws {
            var store = try VoiceprintStore.load()
            guard store.player(named: name) == nil else {
                throw ValidationError("Player '\(name)' already exists.")
            }
            store.players.append(Player(name: name, isDM: dm))
            try store.save()
            print("Added \(name)\(dm ? " (DM)" : "").")
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List players and voiceprints.")

        func run() throws {
            let store = try VoiceprintStore.load()
            guard !store.players.isEmpty else {
                print("No players yet. Add one: dndl players add \"Name\" [--dm]")
                return
            }
            for player in store.players {
                print("\(player.name)\(player.isDM ? " (DM)" : "") — \(player.voiceprints.count) voiceprint(s)")
                for voiceprint in player.voiceprints {
                    print("  · \(voiceprint.label)\(voiceprint.source.map { "  (from \($0))" } ?? "")")
                }
            }
        }
    }
}

struct EnrollCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "enroll",
        abstract: "Save a transcript speaker's voice as a player's voiceprint."
    )

    @Argument(help: "Path to a .transcript.json produced by 'dndl process'.")
    var transcript: String

    @Option(help: "Speaker id in the transcript (e.g. S1).")
    var speaker: String

    @Option(help: "Player to assign this voice to.")
    var player: String

    @Option(help: "Label for this voice (e.g. \"table voice\", \"as Kaelen\").")
    var label: String?

    func run() throws {
        let url = URL(fileURLWithPath: (transcript as NSString).expandingTildeInPath)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let parsed = try decoder.decode(Transcript.self, from: Data(contentsOf: url))

        guard let transcriptSpeaker = parsed.speakers.first(where: { $0.id == speaker }) else {
            let available = parsed.speakers.map(\.id).joined(separator: ", ")
            throw ValidationError("No speaker '\(speaker)' in transcript. Available: \(available)")
        }
        guard let embedding = transcriptSpeaker.embedding else {
            throw ValidationError("Speaker '\(speaker)' has no embedding in this transcript.")
        }

        var store = try VoiceprintStore.load()
        guard let storePlayer = store.player(named: player) else {
            throw VoiceprintStore.StoreError.unknownPlayer(player)
        }

        let voiceprintLabel = label ?? "voice \(storePlayer.voiceprints.count + 1)"
        try store.addVoiceprint(
            Voiceprint(
                label: voiceprintLabel,
                embedding: embedding,
                source: "\(parsed.audioFile) · \(speaker)"),
            toPlayer: player)
        try store.save()

        let sample = parsed.segments.first { $0.speaker == speaker }?.text.prefix(90)
        print("Enrolled \(speaker) as \(storePlayer.name) · \"\(voiceprintLabel)\".")
        if let sample { print("Sample of that voice: “\(sample)…”") }
    }
}

struct RecordCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "record",
        abstract: "Record from the microphone into crash-safe WAV chunks. Stop with Ctrl+C."
    )

    @Option(name: .shortAndLong, help: "Session directory (default: ~/DnD Listener/sessions/<timestamp>).")
    var output: String?

    @Option(help: "Minutes per audio chunk file.")
    var chunkMinutes: Double = 5

    @Option(help: "Auto-stop after this many seconds (for testing).")
    var seconds: Double?

    func run() async throws {
        guard await SessionRecorder.requestMicrophoneAccess() else {
            throw SessionRecorder.RecorderError.microphoneAccessDenied
        }

        let directory: URL
        if let output {
            directory = URL(fileURLWithPath: (output as NSString).expandingTildeInPath)
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd-HHmm"
            directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("DnD Listener/sessions/\(formatter.string(from: Date()))/audio")
        }

        let recorder = SessionRecorder(
            directory: directory,
            config: .init(chunkSeconds: chunkMinutes * 60),
            onChunkStarted: { print("▸ \($0.lastPathComponent)") }
        )
        try recorder.start()
        print("Recording to \(directory.path)")
        print(seconds.map { "Auto-stopping in \(Int($0))s…" } ?? "Press Ctrl+C to stop.")

        await Self.waitForStop(autoStopSeconds: seconds)

        recorder.stop()
        let minutes = recorder.recordedSeconds / 60
        print(String(format: "\nStopped. Recorded %.1f min across %d chunk(s).", minutes, recorder.chunkURLs.count))
        print("Next: dndl process \"\(recorder.chunkURLs.first?.path ?? directory.path)\"")
    }

    private static func waitForStop(autoStopSeconds: Double?) async {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let once = Once()
        let queue = DispatchQueue(label: "dndl.record.stop")

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            signal(SIGINT, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
            source.setEventHandler {
                if once.claim() { continuation.resume() }
                _ = source  // keep the source alive until fired
            }
            source.resume()

            if let autoStopSeconds {
                queue.asyncAfter(deadline: .now() + autoStopSeconds) {
                    if once.claim() { continuation.resume() }
                }
            }
        }
    }
}

struct ProcessCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "process",
        abstract: "Transcribe and diarize an audio file into a speaker-attributed transcript."
    )

    @Argument(help: "Path to the audio file (wav/m4a/mp3…).")
    var audio: String

    @Option(name: .shortAndLong, help: "Output directory (default: alongside the audio file).")
    var output: String?

    @Option(help: "ASR model: v3, ultra, or v2.")
    var model: String = "v3"

    @Option(help: "Exact number of speakers, if known.")
    var speakers: Int?

    @Option(help: "Minimum number of speakers.")
    var minSpeakers: Int?

    @Option(help: "Maximum number of speakers.")
    var maxSpeakers: Int?

    func run() async throws {
        let audioURL = URL(fileURLWithPath: (audio as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw ValidationError("No such file: \(audioURL.path)")
        }

        let modelVersion: AsrModelVersion
        switch model.lowercased() {
        case "v3": modelVersion = .v3
        case "ultra": modelVersion = .ultra
        case "v2": modelVersion = .v2
        default: throw ValidationError("Unknown model '\(model)'. Use v3, ultra, or v2.")
        }

        let options = ProcessingOptions(
            modelVersion: modelVersion,
            modelName: "parakeet-tdt-\(model.lowercased())",
            exactSpeakers: speakers,
            minSpeakers: minSpeakers,
            maxSpeakers: maxSpeakers
        )

        let started = Date()
        let transcript = try await SessionProcessor.process(audioURL: audioURL, options: options) {
            print($0)
        }

        let outputDirectory = output.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? audioURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let base = audioURL.deletingPathExtension().lastPathComponent
        let jsonURL = outputDirectory.appendingPathComponent("\(base).transcript.json")
        let textURL = outputDirectory.appendingPathComponent("\(base).transcript.txt")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(transcript).write(to: jsonURL)
        try transcript.formattedText().write(to: textURL, atomically: true, encoding: .utf8)

        print(String(format: "\nDone in %.1fs", Date().timeIntervalSince(started)))
        print("Speakers: " + transcript.speakers.map { "\($0.id) (\(Int($0.totalSeconds))s)" }.joined(separator: ", "))
        print("Transcript: \(jsonURL.path)")
        print("Readable:   \(textURL.path)")
    }
}
