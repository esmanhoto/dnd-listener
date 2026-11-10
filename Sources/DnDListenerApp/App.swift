import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
    }
}

@main
struct DnDListenerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var state = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuPanel()
                .environment(state)
        } label: {
            Image(systemName: state.isRecording ? "record.circle.fill" : "d.circle")
        }
        .menuBarExtraStyle(.window)

        Window("Sessions", id: "sessions") {
            SessionsWindow()
                .environment(state)
        }
        .defaultSize(width: 680, height: 420)

        Window("Voices", id: "voices") {
            ReviewWindow()
                .environment(state)
        }
        .defaultSize(width: 680, height: 460)
    }
}

struct MenuPanel: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch state.phase {
            case .recording(let started):
                HStack {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    Text("Recording").fontWeight(.semibold)
                    Text(started, style: .timer).monospacedDigit()
                    Spacer()
                }
                Button("Stop recording") { state.stopRecording() }
                    .keyboardShortcut(.defaultAction)

            case .busy(let message):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(message).lineLimit(2)
                }

            case .idle:
                Button {
                    state.startRecording()
                } label: {
                    Label("Start recording", systemImage: "record.circle")
                }
                .keyboardShortcut(.defaultAction)

                if let next = state.latestUnprocessed {
                    Button("Process \(next.id)") { state.processSession(next) }
                }
            }

            if !state.statusMessage.isEmpty {
                Text(state.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            Divider()

            Button("Sessions…") { open(window: "sessions") }
            Button("Review voices…") { open(window: "voices") }

            Divider()

            Button("Quit D&D Listener") { NSApplication.shared.terminate(nil) }
        }
        .buttonStyle(.plain)
        .padding(14)
        .frame(width: 260)
        .onAppear { state.refreshSessions() }
    }

    private func open(window id: String) {
        openWindow(id: id)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
