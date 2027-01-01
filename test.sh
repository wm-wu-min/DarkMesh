#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
suites=(Depth Tracking Inertial Fusion Route Alignment Handoff AutoRegistration PreviewLink ScannerPreview DisplayMesh StableDepth Exposure Outdoor VisualSeed Memory MapRelock)
case "${1:-all}" in
    all) suites+=(Shader) ;;
    --cpu-only) echo "Running CPU checks only. Metal pipelines require ./test.sh on a Mac with a GPU." ;;
    *) echo "Usage: ./test.sh [--cpu-only]" >&2; exit 2 ;;
esac
for suite in "${suites[@]}"; do
    case "$suite" in
        Depth) sources=(DarkMesh/{Types,Depth,StableDepth,NightFeed}.swift Tests/DepthTests.swift);;
        Tracking) sources=(DarkMesh/{Types,Inertial,DepthLandmarks,Tracking,Fusion}.swift Tests/TrackingTests.swift);;
        Inertial) sources=(DarkMesh/{Types,Inertial,DepthLandmarks,Tracking}.swift Tests/InertialTests.swift);;
        Fusion) sources=(DarkMesh/{Types,Fusion,MemoryPressure,Archive}.swift Tests/FusionTests.swift);;
        Route) sources=(DarkMesh/ReturnGuide.swift DarkMesh/RouteCorrection.swift Tests/RouteTests.swift);;
        Alignment) sources=(DarkMesh/{Types,Alignment,Fusion,Archive}.swift Tests/AlignmentTests.swift);;
        Handoff) sources=(DarkMesh/Handoff.swift Tests/HandoffTests.swift);;
        AutoRegistration) sources=(DarkMesh/{Types,AutoRegistration}.swift Tests/AutoRegistrationTests.swift);;
        PreviewLink) sources=(Shared/PreviewLink.swift Tests/PreviewLinkTests.swift);;
        ScannerPreview) sources=(DarkMesh/ScannerPreview.swift Tests/ScannerPreviewTests.swift);;
        DisplayMesh) sources=(DarkMesh/{Types,Fusion,DisplayMesh}.swift Tests/DisplayMeshTests.swift);;
        StableDepth) sources=(DarkMesh/{Types,StableDepth}.swift Tests/StableDepthTests.swift);;
        Exposure) sources=(DarkMesh/ExposureControl.swift Tests/ExposureTests.swift);;
        Outdoor) sources=(DarkMesh/OutdoorAid.swift Tests/OutdoorTests.swift);;
        VisualSeed) sources=(DarkMesh/{Types,VisualSeed}.swift Tests/VisualSeedTests.swift);;
        MapRelock) sources=(DarkMesh/{Types,AutoRegistration,MapRelock}.swift Tests/MapRelockTests.swift);;
        Memory) sources=(DarkMesh/MemoryPressure.swift Tests/MemoryTests.swift);;
        Shader) sources=(DarkMesh/Shaders.swift Tests/ShaderTest.swift);;
    esac
    if [[ " ${sources[*]} " == *" DarkMesh/Types.swift "* ]]; then
        sources+=(DarkMesh/ExposureControl.swift)
    fi
    xcrun swiftc -O "${sources[@]}" -o ".build/test$suite"
    ".build/test$suite"
done
