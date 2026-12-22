#!/bin/bash
# Builds "build/Screen Recorder.app". Pass --run to open it afterwards.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --product ScreenRecorder
app="build/Screen Recorder.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/ScreenRecorder" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"

# A real certificate lets macOS remember the privacy permissions across rebuilds.
# Ad-hoc signing ("-") also works, but permissions must be granted again after each build.
identity=$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID/ {print $2; exit}')
codesign --force --sign "${identity:--}" "$app"
echo "Built $app"
if [[ "${1:-}" == "--run" ]]; then open "$app"; fi
