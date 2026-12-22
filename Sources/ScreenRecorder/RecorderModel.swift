import AppKit
import AVFoundation
import Observation
import RecorderCore
import ScreenCaptureKit

enum CaptureSource: Hashable {
    case display(CGDirectDisplayID)
    case window(CGWindowID)
}

struct SourceItem: Identifiable {
    let source: CaptureSource
    let name: String
    var id: CaptureSource { source }
}

@MainActor @Observable
final class RecorderModel {
    enum Phase { case idle, starting, recording, paused, saving }

    private(set) var phase = Phase.idle
    private(set) var displays: [SourceItem] = []
    private(set) var windows: [SourceItem] = []
    private(set) var microphones: [AVCaptureDevice] = []
    private(set) var hasScreenAccess = CGPreflightScreenCaptureAccess()
    private(set) var preview: NSImage?
    private(set) var levels = AudioLevels()
    private(set) var elapsed: TimeInterval = 0
    private(set) var lastRecording: URL?
    var errorMessage: String?

    var source: CaptureSource?
    var options: RecordingOptions { didSet { saveSettings() } }
    var folder: URL { didSet { saveSettings() } }

    private var recording: ScreenRecording?
    private var ticker: Task<Void, Never>?
    private var runningSince: Date?
    private var elapsedBeforePause: TimeInterval = 0

    var isIdle: Bool { phase == .idle }
    var isCapturing: Bool { phase == .recording || phase == .paused }

    var elapsedText: String {
        let s = Int(elapsed)
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }

    init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: ["systemAudio": true, "microphone": true, "fps": 60, "showsCursor": true])
        var options = RecordingOptions()
        options.systemAudio = defaults.bool(forKey: "systemAudio")
        options.microphone = defaults.bool(forKey: "microphone")
        options.microphoneID = defaults.string(forKey: "microphoneID")
        options.fps = defaults.integer(forKey: "fps")
        options.showsCursor = defaults.bool(forKey: "showsCursor")
        self.options = options
        folder = defaults.url(forKey: "folder")
            ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
    }

    private func saveSettings() {
        let defaults = UserDefaults.standard
        defaults.set(options.systemAudio, forKey: "systemAudio")
        defaults.set(options.microphone, forKey: "microphone")
        defaults.set(options.microphoneID, forKey: "microphoneID")
        defaults.set(options.fps, forKey: "fps")
        defaults.set(options.showsCursor, forKey: "showsCursor")
        defaults.set(folder, forKey: "folder")
    }

    // MARK: - Sources

    func refresh() async {
        guard isIdle else { return }
        microphones = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        if let id = options.microphoneID, !microphones.contains(where: { $0.uniqueID == id }) {
            options.microphoneID = nil
        }

        hasScreenAccess = CGPreflightScreenCaptureAccess()
        guard hasScreenAccess, let content = try? await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: true) else { return }

        displays = content.displays.map { display in
            let screen = NSScreen.screens.first { $0.displayID == display.displayID }
            return SourceItem(source: .display(display.displayID), name: screen?.localizedName ?? "Display")
        }
        windows = content.windows
            .filter {
                $0.windowLayer == 0 && $0.frame.width > 100 && $0.frame.height > 100
                    && $0.owningApplication?.processID != getpid()
            }
            .compactMap { window in
                guard let app = window.owningApplication?.applicationName, !app.isEmpty else { return nil }
                let title = window.title ?? ""
                return SourceItem(source: .window(window.windowID), name: title.isEmpty ? app : "\(app) — \(title)")
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        if source == nil || !(displays + windows).contains(where: { $0.source == source }) {
            source = displays.first { $0.source == .display(CGMainDisplayID()) }?.source ?? displays.first?.source
        }
        await updatePreview()
    }

    func updatePreview() async {
        guard hasScreenAccess, let requested = source, let filter = try? await makeFilter() else {
            preview = nil
            return
        }
        let config = SCStreamConfiguration()
        let size = filter.contentRect.size
        let scale = min(1, 960 / max(size.width, size.height, 1))
        config.width = max(1, Int(size.width * scale))
        config.height = max(1, Int(size.height * scale))
        config.showsCursor = false
        let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard requested == source else { return }   // The selection changed while capturing.
        preview = image.map { NSImage(cgImage: $0, size: .zero) }
    }

    private func makeFilter() async throws -> SCContentFilter {
        // Includes off-screen windows so this app is always found and left out of the recording.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        switch source {
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { break }
            let ownApp = content.applications.filter { $0.processID == getpid() }
            return SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { break }
            return SCContentFilter(desktopIndependentWindow: window)
        case nil:
            break
        }
        throw RecorderError.sourceUnavailable
    }

    // MARK: - Permissions

    func requestScreenAccess() {
        if !CGRequestScreenCaptureAccess() { openPrivacySettings("Privacy_ScreenCapture") }
    }

    private func openPrivacySettings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    // MARK: - Recording

    func start() async {
        guard isIdle else { return }
        phase = .starting
        do {
            if options.microphone, !(await AVCaptureDevice.requestAccess(for: .audio)) {
                errorMessage = "Microphone access is off. Allow it in System Settings → Privacy & Security → Microphone, or turn the microphone off here."
                openPrivacySettings("Privacy_Microphone")
                phase = .idle
                return
            }
            let recording = try ScreenRecording(
                filter: try await makeFilter(), options: options, destination: newFileURL())
            recording.onInterruption = { [weak self] error in
                Task { @MainActor in await self?.handleInterruption(error) }
            }
            try await recording.start()
            self.recording = recording
            lastRecording = nil
            elapsed = 0
            elapsedBeforePause = 0
            runningSince = .now
            phase = .recording
            startTicker()
        } catch {
            errorMessage = error.localizedDescription
            phase = .idle
        }
    }

    func togglePause() {
        switch phase {
        case .recording:
            recording?.pause()
            elapsedBeforePause += -(runningSince ?? .now).timeIntervalSinceNow
            runningSince = nil
            elapsed = elapsedBeforePause
            phase = .paused
        case .paused:
            recording?.resume()
            runningSince = .now
            phase = .recording
        default:
            break
        }
    }

    func stop() async {
        guard isCapturing, let recording else { return }
        phase = .saving
        ticker?.cancel()
        levels = AudioLevels()
        do {
            lastRecording = try await recording.stop()
        } catch {
            errorMessage = error.localizedDescription
        }
        self.recording = nil
        phase = .idle
        await refresh()
    }

    private func handleInterruption(_ error: Error) async {
        guard isCapturing else { return }
        await stop()
        // Stopping from the macOS menu bar is a normal way to end a recording.
        if (error as? SCStreamError)?.code != .userStopped, errorMessage == nil {
            errorMessage = "Recording ended early: \(error.localizedDescription)"
        }
    }

    private func startTicker() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, let recording = self.recording else { return }
                self.levels = recording.takeLevels()
                if let since = self.runningSince {
                    self.elapsed = self.elapsedBeforePause - since.timeIntervalSinceNow
                }
            }
        }
    }

    private func newFileURL() throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return folder.appendingPathComponent("Screen Recording \(formatter.string(from: .now)).mp4")
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
