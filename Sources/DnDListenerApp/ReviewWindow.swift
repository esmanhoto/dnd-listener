import AVFoundation
import ListenerCore
import SwiftUI

@MainActor
final class SegmentPlayer {
    private var player: AVAudioPlayer?
    private var stopTask: Task<Void, Never>?

    func play(url: URL, start: Double, end: Double) {
        stop()
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        self.player = player
        player.currentTime = start
        player.play()
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.5, end - start)))
            self?.player?.stop()
        }
    }

    func stop() {
        stopTask?.cancel()
        player?.stop()
    }
}

struct ReviewWindow: View {
    @Environment(AppState.self) private var state
    @State private var selectedSessionID: String?
    @State private var transcript: Transcript?
    @State private var transcriptURL: URL?
    @State private var store = (try? VoiceprintStore.load()) ?? VoiceprintStore()
    @State private var message = ""
    private let player = SegmentPlayer()

    private var sessionsWithTranscript: [SessionInfo] {
        state.sessions.filter(\.hasTranscript)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Session:", selection: $selectedSessionID) {
                    ForEach(sessionsWithTranscript) { session in
                        Text(session.id).tag(Optional(session.id))
                    }
                }
                .frame(maxWidth: 280)
                Button("Apply to transcript") { applyVoices() }
                    .disabled(transcript == nil || state.isBusy)
                    .help("Re-match this session's speakers against the saved voiceprints. Keeps the words; no re-transcription.")
                Spacer()
                if !message.isEmpty {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }

            if let transcript {
                List(transcript.speakers, id: \.id) { speaker in
                    SpeakerRow(
                        speaker: speaker,
                        sample: sampleSegment(for: speaker, in: transcript),
                        players: store.players.map(\.name),
                        onPlay: { segment in
                            if let audio = transcript.resolveAudioURL(transcriptURL: transcriptURL!) {
                                player.play(url: audio, start: segment.start, end: min(segment.end, segment.start + 12))
                            } else {
                                message = "Audio file not found for this transcript."
                            }
                        },
                        onAssign: { playerName, label in
                            assign(speaker: speaker, to: playerName, label: label)
                        }
                    )
                }
            } else {
                ContentUnavailableView(
                    "No transcript", systemImage: "person.wave.2",
                    description: Text("Process a session first, then review its voices here."))
            }
        }
        .padding()
        .onAppear {
            state.refreshSessions()
            if selectedSessionID == nil { selectedSessionID = sessionsWithTranscript.first?.id }
            loadTranscript()
        }
        .onChange(of: selectedSessionID) { loadTranscript() }
    }

    private func loadTranscript() {
        guard
            let id = selectedSessionID,
            let session = sessionsWithTranscript.first(where: { $0.id == id }),
            let url = session.transcriptURL
        else {
            transcript = nil
            return
        }
        transcriptURL = url
        transcript = try? Transcript.load(from: url)
    }

    private func applyVoices() {
        guard let transcript, let transcriptURL else { return }
        do {
            let identified = SessionProcessor.reidentify(transcript, store: try VoiceprintStore.load())
            let baseName = transcriptURL.lastPathComponent.replacingOccurrences(of: ".transcript.json", with: "")
            try identified.write(to: transcriptURL.deletingLastPathComponent(), baseName: baseName)
            self.transcript = identified
            message = "Speakers re-matched. Re-run the digest to use them."
        } catch {
            message = error.localizedDescription
        }
    }

    private func sampleSegment(for speaker: Transcript.Speaker, in transcript: Transcript)
        -> Transcript.Segment?
    {
        let own = transcript.segments.filter { $0.speaker == speaker.id }
        return own.first { $0.end - $0.start >= 3 } ?? own.max { ($0.end - $0.start) < ($1.end - $1.start) }
    }

    private func assign(speaker: Transcript.Speaker, to playerName: String, label: String) {
        guard let embedding = speaker.embedding else {
            message = "\(speaker.id) has no embedding to enroll."
            return
        }
        do {
            var current = try VoiceprintStore.load()
            let voiceprintLabel =
                label.isEmpty
                ? "voice \((current.player(named: playerName)?.voiceprints.count ?? 0) + 1)"
                : label
            try current.addVoiceprint(
                Voiceprint(
                    label: voiceprintLabel, embedding: embedding,
                    source: "\(transcript?.audioFile ?? "?") · \(speaker.id)"),
                toPlayer: playerName)
            try current.save()
            store = current
            message = "Enrolled \(speaker.id) as \(playerName) · \"\(voiceprintLabel)\". Apply to transcript to use it."
        } catch {
            message = error.localizedDescription
        }
    }
}

struct SpeakerRow: View {
    let speaker: Transcript.Speaker
    let sample: Transcript.Segment?
    let players: [String]
    let onPlay: (Transcript.Segment) -> Void
    let onAssign: (String, String) -> Void

    @State private var chosenPlayer = ""
    @State private var label = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(speaker.displayName).fontWeight(.semibold)
                attributionBadge
                Text("\(Int(speaker.totalSeconds))s").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let sample {
                    Button {
                        onPlay(sample)
                    } label: {
                        Label("Play sample", systemImage: "play.circle")
                    }
                }
            }

            if let sample {
                Text("“\(sample.text.prefix(140))…”")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                Picker("Assign to:", selection: $chosenPlayer) {
                    Text("—").tag("")
                    ForEach(players, id: \.self) { Text($0).tag($0) }
                }
                .frame(maxWidth: 220)
                TextField("voice label (optional)", text: $label)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                Button("Save voiceprint") {
                    onAssign(chosenPlayer, label)
                }
                .disabled(chosenPlayer.isEmpty)
            }
        }
        .padding(.vertical, 6)
    }

    private var attributionBadge: some View {
        let (text, color): (String, Color) =
            switch speaker.attribution {
            case .voiceprint:
                (String(format: "matched %.2f", speaker.matchDistance ?? 0), .green)
            case .dmFallback: ("DM fallback", .orange)
            case .unmatched: ("unmatched", .red)
            case nil: ("no identification", .secondary)
            }
        return Text(text)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}
