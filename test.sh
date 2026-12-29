#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
for suite in Depth Tracking Fusion Route Shader; do
    case "$suite" in
        Depth) sources=(DarkMesh/{Types,Depth}.swift Tests/DepthTests.swift);;
        Tracking) sources=(DarkMesh/{Types,Tracking}.swift Tests/TrackingTests.swift);;
        Fusion) sources=(DarkMesh/{Types,Fusion,Archive}.swift Tests/FusionTests.swift);;
        Route) sources=(DarkMesh/ReturnGuide.swift DarkMesh/RouteCorrection.swift Tests/RouteTests.swift);;
        Shader) sources=(DarkMesh/Shaders.swift Tests/ShaderTest.swift);;
    esac
    xcrun swiftc -O "${sources[@]}" -o ".build/test$suite"
    ".build/test$suite"
done
