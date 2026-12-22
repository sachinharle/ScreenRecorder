import SwiftUI

@main
struct ScreenRecorderApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("Screen Recorder", id: "main") {
            ContentView(model: delegate.model)
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuBarContent(model: delegate.model)
        } label: {
            if delegate.model.isCapturing {
                Image(systemName: delegate.model.phase == .paused ? "pause.circle" : "record.circle.fill")
                Text(delegate.model.elapsedText)
            } else {
                Image(systemName: "record.circle")
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = RecorderModel()

    // The menu bar item keeps the app useful after its window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Saves a recording in progress before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !model.isIdle else { return .terminateNow }
        Task {
            while !model.isIdle {
                await model.stop()
                try? await Task.sleep(for: .milliseconds(50))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct MenuBarContent: View {
    let model: RecorderModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.isCapturing {
            Button("Stop Recording") { Task { await model.stop() } }
            Button(model.phase == .paused ? "Resume" : "Pause") { model.togglePause() }
        } else {
            Button("Start Recording") { Task { await model.start() } }
                .disabled(!model.isIdle || model.source == nil)
        }
        Divider()
        Button("Show Window") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Button("Quit Screen Recorder") { NSApp.terminate(nil) }
    }
}
