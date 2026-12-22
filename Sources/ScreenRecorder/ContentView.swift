import RecorderCore
import SwiftUI

struct ContentView: View {
    @Bindable var model: RecorderModel

    var body: some View {
        VStack(spacing: 0) {
            if model.hasScreenAccess { previewArea } else { permissionPrompt }
            settings
            Divider()
            controls.padding(16)
        }
        .frame(width: 520)
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
        .onChange(of: model.source) { Task { await model.updatePreview() } }
        .alert("Screen Recorder", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var previewArea: some View {
        ZStack {
            Color.black
            if let preview = model.preview {
                Image(nsImage: preview).resizable().scaledToFit()
                    .accessibilityLabel("Preview of the selected source")
            } else {
                Image(systemName: "display").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .frame(height: 280)
    }

    private var permissionPrompt: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.display").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("Screen recording is not allowed yet").font(.headline)
            Text("Turn on Screen Recorder in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen the app.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Allow Screen Recording…") { model.requestScreenAccess() }
                .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, minHeight: 280)
    }

    private var settings: some View {
        Form {
            Picker("Record", selection: $model.source) {
                Section("Screens") {
                    ForEach(model.displays) { Text($0.name).tag(Optional($0.source)) }
                }
                Section("Windows") {
                    ForEach(model.windows) { Text($0.name).tag(Optional($0.source)) }
                }
            }
            HStack {
                Toggle("System audio", isOn: $model.options.systemAudio)
                if model.isCapturing && model.options.systemAudio {
                    LevelMeter(name: "System audio level", level: model.levels.system)
                }
            }
            HStack {
                Toggle("Microphone", isOn: $model.options.microphone)
                if model.isCapturing && model.options.microphone {
                    LevelMeter(name: "Microphone level", level: model.levels.microphone)
                }
            }
            if model.options.microphone {
                Picker("Input", selection: $model.options.microphoneID) {
                    Text("System default").tag(String?.none)
                    ForEach(model.microphones, id: \.uniqueID) {
                        Text($0.localizedName).tag(Optional($0.uniqueID))
                    }
                }
            }
            Picker("Frame rate", selection: $model.options.fps) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
            }
            Toggle("Show pointer", isOn: $model.options.showsCursor)
            LabeledContent("Save to") {
                Button(model.folder.lastPathComponent) { chooseFolder() }
                    .help(model.folder.path)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(!model.isIdle)
    }

    private var controls: some View {
        HStack(spacing: 12) {
            status
            Spacer()
            if model.isCapturing {
                Button(model.phase == .paused ? "Resume" : "Pause") { model.togglePause() }
                    .keyboardShortcut("p")
                Button("Stop", systemImage: "stop.fill") { Task { await model.stop() } }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .keyboardShortcut("r")
            } else {
                Button("Record", systemImage: "record.circle") { Task { await model.start() } }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .keyboardShortcut("r")
                    .disabled(!model.isIdle || !model.hasScreenAccess || model.source == nil)
            }
        }
        .controlSize(.large)
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .recording, .paused:
            Text(model.elapsedText).font(.title2.monospacedDigit())
            if model.phase == .paused { Text("Paused").foregroundStyle(.secondary) }
        case .starting, .saving:
            ProgressView().controlSize(.small)
            Text(model.phase == .saving ? "Saving…" : "Starting…").foregroundStyle(.secondary)
        case .idle:
            if let url = model.lastRecording {
                Button("Play") { NSWorkspace.shared.open(url) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = model.folder
        if panel.runModal() == .OK, let url = panel.url { model.folder = url }
    }
}

private struct LevelMeter: View {
    let name: String
    let level: Float

    var body: some View {
        // Maps -60…0 dB to 0…1, which matches how loudness is heard.
        let value = level > 0 ? max(0, min(1, 1 + Double(20 * log10(level)) / 60)) : 0
        ProgressView(value: value)
            .tint(value > 0.95 ? .red : .green)
            .frame(width: 120)
            .animation(.linear(duration: 0.1), value: value)
            .accessibilityLabel(name)
    }
}
