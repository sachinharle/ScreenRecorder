# Screen Recorder

A native macOS app (15 or later) that records a screen or window together with system audio and the microphone, and saves an MP4.

## Build and run

    ./build.sh --run

On first use, allow **Screen & System Audio Recording** and **Microphone** in System Settings → Privacy & Security, then reopen the app.

## How it works

- `Sources/RecorderCore`: capture with ScreenCaptureKit, writing with AVFoundation. The two audio sources are recorded on separate tracks, then mixed into one when you stop.
- `Sources/ScreenRecorder`: the SwiftUI window and menu bar item.

While recording, a `.recording.mov` file sits in the save folder. It is replaced by the MP4 when you stop. If the app or the Mac crashes, that file still plays, up to the last few seconds.

## Test

    swift test

## License

[MIT](LICENSE)
