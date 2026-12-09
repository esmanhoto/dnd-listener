import AppKit
import ListenerCore
import SwiftUI

extension View {
    func pointingHandOnHover() -> some View {
        onHover { inside in
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

struct SessionsWindow: View {
    @Environment(AppState.self) private var state
    @State private var selectedSessionID: String?

    var body: some View {
        NavigationSplitView {
            List(state.sessions, selection: $selectedSessionID) { session in
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.id).fontWeight(.medium)
                    HStack(spacing: 6) {
                        badge("audio", active: !session.audioChunks.isEmpty)
                        badge("transcript", active: session.hasTranscript)
                        badge("digest", active: session.hasDigest)
                    }
                }
                .padding(.vertical, 2)
                .tag(session.id)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            if let session = state.sessions.first(where: { $0.id == selectedSessionID }) {
                SessionDetail(session: session)
            } else {
                ContentUnavailableView(
                    "No session selected", systemImage: "waveform",
                    description: Text("Record a session from the menu bar icon."))
            }
        }
        .onAppear {
            state.refreshSessions()
            if selectedSessionID == nil { selectedSessionID = state.sessions.first?.id }
        }
    }

    private func badge(_ text: String, active: Bool) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(active ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.1))
            .foregroundStyle(active ? Color.primary : Color.secondary)
            .clipShape(Capsule())
    }
}

struct SessionDetail: View {
    @Environment(AppState.self) private var state
    let session: SessionInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(session.id).font(.title3).fontWeight(.semibold)
                Spacer()
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([session.directory])
                }
            }

            HStack(spacing: 8) {
                let locked = state.isBusy || state.isRecording

                if !session.audioChunks.isEmpty {
                    if session.hasTranscript {
                        Button("Re-process audio") { state.processSession(session) }
                            .buttonStyle(.bordered)
                            .disabled(locked)
                            .pointingHandOnHover()
                            .help("Transcribe and identify speakers again, then re-run the digest. Overwrites the current transcript.")
                    } else {
                        Button("Process") { state.processSession(session) }
                            .buttonStyle(.borderedProminent)
                            .disabled(locked)
                            .pointingHandOnHover()
                            .help("Transcribe, identify speakers, and digest this session.")
                    }
                }

                if session.hasTranscript {
                    if session.hasDigest {
                        Button("Re-run digest") { state.digestSession(session) }
                            .buttonStyle(.bordered)
                            .disabled(locked)
                            .pointingHandOnHover()
                            .help("Run the summary again from the transcript. Overwrites the current digest.")
                    } else {
                        Button("Digest") { state.digestSession(session) }
                            .buttonStyle(.borderedProminent)
                            .disabled(locked)
                            .pointingHandOnHover()
                            .help("Extract the summary, loot, NPCs, and plot threads via the local LLM.")
                    }
                }

                if case .busy(let busySession, let message) = state.phase {
                    ProgressView().controlSize(.small)
                    Text(busySession == session.id ? message : "Working on \(busySession)…")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }

            if let digestURL = session.digestURL, let digest = try? SessionDigest.load(from: digestURL) {
                DigestView(digest: digest)
            } else if let transcriptURL = session.transcriptURL,
                let transcript = try? Transcript.load(from: transcriptURL)
            {
                ScrollView {
                    Text(transcript.formattedText())
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView(
                    "Not processed yet", systemImage: "waveform.badge.magnifyingglass",
                    description: Text("\(session.audioChunks.count) audio chunk(s) recorded."))
            }
            Spacer(minLength: 0)
        }
        .padding()
    }
}
