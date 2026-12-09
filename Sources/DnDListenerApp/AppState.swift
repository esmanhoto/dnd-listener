import Foundation
import ListenerCore
import Observation

@MainActor
@Observable
final class AppState {
    enum Phase: Equatable {
        case idle
        case recording(started: Date)
        case busy(session: String, message: String)
    }

    var phase: Phase = .idle
    var statusMessage = ""
    var sessions: [SessionInfo] = []

    private var recorder: SessionRecorder?
    private var recordingDirectory: URL?

    var inputLevel: Float { recorder?.currentLevel ?? 0 }
    var bookmarkCount: Int { recorder?.bookmarks.count ?? 0 }

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    var isBusy: Bool {
        if case .busy = phase { return true }
        return false
    }

    init() {
        refreshSessions()
    }

    func refreshSessions() {
        sessions = SessionStore.listSessions()
    }

    // MARK: - Recording

    func startRecording() {
        guard case .idle = phase else { return }
        Task {
            guard await SessionRecorder.requestMicrophoneAccess() else {
                statusMessage = "Microphone access denied — enable it in System Settings."
                return
            }
            do {
                let directory = SessionStore.newSessionDirectory().appendingPathComponent("audio")
                let recorder = SessionRecorder(directory: directory)
                try recorder.start()
                self.recorder = recorder
                self.recordingDirectory = directory
                self.phase = .recording(started: Date())
                self.statusMessage = "Recording to \(directory.deletingLastPathComponent().lastPathComponent)"
            } catch {
                statusMessage = "Could not start recording: \(error.localizedDescription)"
            }
        }
    }

    func dropBookmark() {
        guard let recorder, let recordingDirectory else { return }
        let at = recorder.addBookmark()
        try? Bookmarks.write(recorder.bookmarks, to: recordingDirectory.deletingLastPathComponent())
        let total = Int(at)
        statusMessage = String(
            format: "Bookmarked %d:%02d:%02d (%d total).",
            total / 3600, (total % 3600) / 60, total % 60, recorder.bookmarks.count)
    }

    func stopRecording() {
        guard let recorder else { return }
        recorder.stop()
        if let recordingDirectory, !recorder.bookmarks.isEmpty {
            try? Bookmarks.write(recorder.bookmarks, to: recordingDirectory.deletingLastPathComponent())
        }
        let minutes = recorder.recordedSeconds / 60
        statusMessage = String(format: "Recorded %.1f min across %d chunk(s).", minutes, recorder.chunkURLs.count)
        self.recorder = nil
        self.recordingDirectory = nil
        phase = .idle
        refreshSessions()
    }

    // MARK: - Processing

    func processSession(_ session: SessionInfo) {
        guard case .idle = phase else { return }
        phase = .busy(session: session.id, message: "Transcribing \(session.id)…")
        Task {
            do {
                let audioURL = try SessionStore.joinedAudioURL(for: session)
                let playerCount = (try? VoiceprintStore.load().players.count) ?? 0
                let options = ProcessingOptions(minSpeakers: playerCount > 1 ? playerCount : nil)
                let transcript = try await SessionProcessor.process(
                    audioURL: audioURL, options: options, log: progress(for: session))
                try transcript.write(to: session.directory, baseName: "session")
                await self.autoDigest(transcript: transcript, session: session)
            } catch {
                self.statusMessage = "Processing failed: \(error.localizedDescription)"
            }
            self.phase = .idle
            self.refreshSessions()
        }
    }

    private func autoDigest(transcript: Transcript, session: SessionInfo) async {
        let client = OllamaClient()
        do {
            try await client.checkServer()
        } catch {
            statusMessage = "Transcript ready for \(session.id). Ollama isn't running — start it and click Digest for the summary."
            return
        }
        var transcript = transcript
        do {
            phase = .busy(session: session.id, message: "Reviewing speaker attribution…")
            transcript = try await AttributionRepair.repair(
                transcript: transcript, client: client, log: progress(for: session))
            try transcript.write(to: session.directory, baseName: "session")
        } catch {
            statusMessage = "Attribution repair skipped: \(error.localizedDescription)"
        }
        do {
            phase = .busy(session: session.id, message: "Transcript done — digesting \(session.id)…")
            let digest = try await DigestGenerator.generate(
                transcript: transcript, client: client,
                bookmarks: Bookmarks.load(fromSessionDirectory: session.directory),
                playedOn: SessionStore.playedOn(sessionDirectory: session.directory),
                extractionCache: session.directory.appendingPathComponent("session.extractions.json"),
                log: progress(for: session))
            try digest.write(to: session.directory, baseName: "session")
            statusMessage = "Transcript + digest ready for \(session.id)."
        } catch {
            statusMessage = "Transcript ready for \(session.id); digest failed: \(error.localizedDescription)"
        }
    }

    func digestSession(_ session: SessionInfo) {
        guard case .idle = phase, let transcriptURL = session.transcriptURL else { return }
        phase = .busy(session: session.id, message: "Digesting \(session.id)…")
        Task {
            do {
                let transcript = try Transcript.load(from: transcriptURL)
                let digest = try await DigestGenerator.generate(
                    transcript: transcript, client: OllamaClient(),
                    bookmarks: Bookmarks.load(fromSessionDirectory: session.directory),
                    playedOn: SessionStore.playedOn(sessionDirectory: session.directory),
                    extractionCache: session.directory.appendingPathComponent("session.extractions.json"),
                    log: progress(for: session))
                try digest.write(to: session.directory, baseName: "session")
                self.statusMessage = "Digest ready for \(session.id)."
            } catch {
                self.statusMessage = "Digest failed: \(error.localizedDescription)"
            }
            self.phase = .idle
            self.refreshSessions()
        }
    }

    private func progress(for session: SessionInfo) -> @Sendable (String) -> Void {
        { message in
            Task { @MainActor in
                guard case .busy(let busySession, _) = self.phase, busySession == session.id else { return }
                self.phase = .busy(session: session.id, message: message)
            }
        }
    }

    var latestUnprocessed: SessionInfo? {
        sessions.first { !$0.hasTranscript && !$0.audioChunks.isEmpty }
    }
}
