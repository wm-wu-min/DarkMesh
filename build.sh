#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
args=(-project DarkMesh.xcodeproj -scheme DarkMesh -derivedDataPath .build/Xcode)
case "${1:-device}" in
sim) args+=(-configuration Debug -destination 'generic/platform=iOS Simulator');;
device) args+=(-configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO);;
install) args+=(-configuration Release -destination "id=$2" -allowProvisioningUpdates DEVELOPMENT_TEAM="$3");;
esac
xcodebuild "${args[@]}" build
if [[ "${1:-}" == install ]]; then
    xcrun devicectl device install app --device "$2" .build/Xcode/Build/Products/Release-iphoneos/DarkMesh.app
    xcrun devicectl device process launch --device "$2" com.gzf.darkmesh.lidar
fi
