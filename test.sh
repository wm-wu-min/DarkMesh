#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
suites=(Depth Tracking Fusion Route Alignment Handoff AutoRegistration PreviewLink ScannerPreview)
case "${1:-all}" in
    all) suites+=(Shader) ;;
    --cpu-only) echo "Running CPU checks only. Metal pipelines require ./test.sh on a Mac with a GPU." ;;
    *) echo "Usage: ./test.sh [--cpu-only]" >&2; exit 2 ;;
esac
for suite in "${suites[@]}"; do
    case "$suite" in
        Depth) sources=(DarkMesh/{Types,Depth}.swift Tests/DepthTests.swift);;
        Tracking) sources=(DarkMesh/{Types,Tracking}.swift Tests/TrackingTests.swift);;
        Fusion) sources=(DarkMesh/{Types,Fusion,Archive}.swift Tests/FusionTests.swift);;
        Route) sources=(DarkMesh/ReturnGuide.swift DarkMesh/RouteCorrection.swift Tests/RouteTests.swift);;
        Alignment) sources=(DarkMesh/{Types,Alignment,Fusion,Archive}.swift Tests/AlignmentTests.swift);;
        Handoff) sources=(DarkMesh/Handoff.swift Tests/HandoffTests.swift);;
        AutoRegistration) sources=(DarkMesh/{Types,AutoRegistration}.swift Tests/AutoRegistrationTests.swift);;
        PreviewLink) sources=(Shared/PreviewLink.swift Tests/PreviewLinkTests.swift);;
        ScannerPreview) sources=(DarkMesh/ScannerPreview.swift Tests/ScannerPreviewTests.swift);;
        Shader) sources=(DarkMesh/Shaders.swift Tests/ShaderTest.swift);;
    esac
    xcrun swiftc -O "${sources[@]}" -o ".build/test$suite"
    ".build/test$suite"
done
