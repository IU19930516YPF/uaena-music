#!/bin/bash
# Host-only tests of the actual typography/timing sources, independent of
# unrelated application test targets. Never invokes iOS automation.
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HARNESS_ROOT="$(mktemp -d /tmp/uaena-lyrics-tests.XXXXXX)"
trap 'rm -rf "$HARNESS_ROOT"' EXIT
mkdir -p "$HARNESS_ROOT/Sources/UaenaCore" "$HARNESS_ROOT/Tests/UaenaCoreTests"
cat > "$HARNESS_ROOT/Package.swift" <<'PACKAGE'
// swift-tools-version: 6.1
import PackageDescription
let package = Package(name: "UaenaLyricsChecks", platforms: [.macOS(.v15)], targets: [
    .target(name: "UaenaCore", swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(name: "UaenaCoreTests", dependencies: ["UaenaCore"], swiftSettings: [.swiftLanguageMode(.v5)])
])
PACKAGE
for source in \
    Sources/Uaena/Core/PlatformCompatibility.swift \
    Sources/Uaena/DesignSystem/RubyText.swift \
    Sources/Uaena/Features/Player/KaraokeGlyphRenderer.swift \
    Sources/Uaena/Core/Player/Lyrics/LyricModels.swift \
    Sources/Uaena/Core/Player/Lyrics/LyricTimingTextAttribute.swift \
    Sources/Uaena/Core/Player/Lyrics/TimedLyricTextBuilder.swift \
    Sources/Uaena/Core/Player/Lyrics/LyricWordSegmenter.swift \
    Sources/Uaena/Core/Player/Lyrics/LyricLongToneEmphasis.swift \
    Sources/Uaena/Core/Player/Lyrics/LyricHighlightRevealProgress.swift; do
    cp "$PROJECT_ROOT/$source" "$HARNESS_ROOT/Sources/UaenaCore/"
done
# Use the production model declarations without the API/parser dependencies.
python3 - "$PROJECT_ROOT" "$HARNESS_ROOT" <<'PY'
import pathlib, sys
root, harness = map(pathlib.Path, sys.argv[1:])
models = (root / 'Sources/Uaena/Core/Models/LyricsParser.swift').read_text().split('struct ParsedLyrics:')[0]
ruby = (root / 'Sources/Uaena/Core/Models/Furigana/RubyAligner.swift').read_text().split('/// Splits a word')[0]
(harness / 'Sources/UaenaCore/Models.swift').write_text(models + '\n' + ruby)
PY
cp "$PROJECT_ROOT/Tests/UaenaCoreTests/KaraokeGlyphVisualStateTests.swift" "$HARNESS_ROOT/Tests/UaenaCoreTests/"
cp "$PROJECT_ROOT/Tests/UaenaCoreTests/KaraokeGlyphRendererTests.swift" "$HARNESS_ROOT/Tests/UaenaCoreTests/"
swift test --package-path "$HARNESS_ROOT"
