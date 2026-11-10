import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)

        // Appear in ⌘-Tab/Dock only while a window is open, like other
        // menu-bar companions: back to accessory when the last window closes.
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { notification in
            let closing = notification.object as? NSWindow
            DispatchQueue.main.async {
                let remaining = NSApplication.shared.windows.filter {
                    $0 !== closing && $0.isVisible && $0.styleMask.contains(.titled)
                        && !$0.className.contains("StatusBar")
                }
                if remaining.isEmpty {
                    NSApplication.shared.setActivationPolicy(.accessory)
                }
            }
        }
        // One-time placement diagnostic: a status item whose window is occluded
        // at launch is usually hidden behind the notch of a full menu bar.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard
                let window = NSApplication.shared.windows.first(where: {
                    $0.className.contains("NSStatusBarWindow")
                })
            else { return }
            NSLog(
                "dndl-app: status item frame=%@ occluded=%@",
                NSStringFromRect(window.frame),
                window.occlusionState.contains(.visible) ? "no" : "YES (menu bar full / notch?)")
        }
    }
}

@main
struct DnDListenerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var state = AppState()

    init() {
        // Must happen before any scene is built: a status item created while the
        // policy is .prohibited (the default for unbundled executables) never appears.
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuPanel()
                .environment(state)
        } label: {
            Image(systemName: state.isRecording ? "record.circle.fill" : "dice")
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
        NSApplication.shared.setActivationPolicy(.regular)
        openWindow(id: id)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
