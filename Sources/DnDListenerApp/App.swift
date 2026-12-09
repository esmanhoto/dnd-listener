import AppKit
import ServiceManagement
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var screenshotWindows: [NSWindow] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)

        if ProcessInfo.processInfo.environment["DNDL_SCREENSHOT"] == "1" {
            let state = AppState()
            screenshotWindows = [
                presentForScreenshot(
                    SessionsWindow().environment(state), title: "Sessions",
                    frame: NSRect(x: 120, y: 300, width: 780, height: 500)),
                presentForScreenshot(
                    ReviewWindow().environment(state), title: "Voices",
                    frame: NSRect(x: 940, y: 300, width: 720, height: 500)),
            ]
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)

            if let dir = ProcessInfo.processInfo.environment["DNDL_SCREENSHOT_DIR"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [self] in
                    for (window, name) in zip(screenshotWindows, ["sessions", "voices"]) {
                        guard let view = window.contentView,
                            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                        else { continue }
                        view.cacheDisplay(in: view.bounds, to: rep)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
                        }
                    }
                    NSApplication.shared.terminate(nil)
                }
            }
        }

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
            if !window.occlusionState.contains(.visible) {
                NSApplication.shared.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "The D&D Listener icon is hidden"
                alert.informativeText =
                    "Your menu bar is full, so macOS placed the dice icon in a spot it can't draw "
                    + "(usually behind the notch). Free some space by holding ⌘ and dragging a "
                    + "menu bar icon you don't need off the bar — the dice will slide into view."
                alert.runModal()
            }
        }
    }
}

extension AppDelegate {
    @MainActor
    fileprivate func presentForScreenshot(_ root: some View, title: String, frame: NSRect) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.title = title
        window.styleMask = [.titled, .closable, .resizable]
        window.setFrame(frame, display: true)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        return window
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
                TimelineView(.periodic(from: .now, by: 0.15)) { _ in
                    ProgressView(value: Double(state.inputLevel))
                        .tint(state.inputLevel > 0.02 ? .green : .secondary)
                        .controlSize(.small)
                }
                Button {
                    state.dropBookmark()
                } label: {
                    Label(
                        state.bookmarkCount > 0 ? "Mark moment (\(state.bookmarkCount))" : "Mark moment",
                        systemImage: "bookmark.fill")
                }
                .keyboardShortcut("m")
                Button("Stop recording") { state.stopRecording() }
                    .keyboardShortcut(.defaultAction)

            case .busy(let session, let message):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message).lineLimit(2)
                        Text(session).font(.caption).foregroundStyle(.secondary)
                    }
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

            LaunchAtLoginToggle()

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

struct LaunchAtLoginToggle: View {
    @State private var enabled = SMAppService.mainApp.status == .enabled
    @State private var error: String?

    var body: some View {
        Toggle("Start at login", isOn: $enabled)
            .toggleStyle(.checkbox)
            .onChange(of: enabled) { _, on in
                do {
                    if on {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                    enabled = SMAppService.mainApp.status == .enabled
                }
            }
        if let error {
            Text(error).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
