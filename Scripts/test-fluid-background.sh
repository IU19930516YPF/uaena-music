#!/bin/bash
# Host-only checks of production artwork shader, appearance and beat envelopes.
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HARNESS_ROOT="$(mktemp -d /tmp/uaena-background-tests.XXXXXX)"
trap 'rm -rf "$HARNESS_ROOT"' EXIT
mkdir -p "$HARNESS_ROOT/Sources/UaenaCore" "$HARNESS_ROOT/Tests/UaenaCoreTests"
cat > "$HARNESS_ROOT/Package.swift" <<'PACKAGE'
// swift-tools-version: 6.1
import PackageDescription
let package = Package(name: "UaenaBackgroundChecks", platforms: [.macOS(.v15)], targets: [
    .target(name: "UaenaCore", swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(name: "UaenaCoreTests", dependencies: ["UaenaCore"], swiftSettings: [.swiftLanguageMode(.v5)])
])
PACKAGE
for source in \
    Sources/Uaena/Core/PlatformCompatibility.swift \
    Sources/Uaena/Core/MainWindowVisibility.swift \
    Sources/Uaena/Core/Player/AudioSpectrum.swift \
    Sources/Uaena/DesignSystem/ArtworkPalette.swift \
    Sources/Uaena/Features/Player/NowPlayingFluidBackground.swift; do
    cp "$PROJECT_ROOT/$source" "$HARNESS_ROOT/Sources/UaenaCore/"
done
cp "$PROJECT_ROOT/Tests/UaenaCoreTests/FluidBackgroundTests.swift" "$HARNESS_ROOT/Tests/UaenaCoreTests/"
swift test --package-path "$HARNESS_ROOT"
