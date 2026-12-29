#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

mode="${1:-device}"
args=(-project DarkMesh.xcodeproj -scheme DarkMesh -derivedDataPath .build/Xcode)
case "$mode" in
    sim) args+=(-configuration Debug -destination 'generic/platform=iOS Simulator') ;;
    device) args+=(-configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO) ;;
    install)
        if [[ $# -ne 3 && $# -ne 4 ]]; then
            echo "Usage: ./build.sh install DEVICE_UDID TEAM_ID [WATCH_UDID]" >&2
            exit 2
        fi
        if [[ $# -eq 4 ]]; then
            xcodebuild -project DarkMesh.xcodeproj -scheme DarkMeshWatch -derivedDataPath .build/Xcode \
                -configuration Release -destination "platform=watchOS,id=$4" -allowProvisioningUpdates \
                -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$3" build
        fi
        args+=(-configuration Release -destination "id=$2" -allowProvisioningUpdates DEVELOPMENT_TEAM="$3")
        ;;
    *) echo "Usage: ./build.sh [device|sim|install DEVICE_UDID TEAM_ID [WATCH_UDID]]" >&2; exit 2 ;;
esac
xcodebuild "${args[@]}" build
if [[ "$mode" == install ]]; then
    app=.build/Xcode/Build/Products/Release-iphoneos/DarkMesh.app
    bundle_id=$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")
    xcrun devicectl device install app --device "$2" "$app"
    xcrun devicectl device process launch --device "$2" "$bundle_id"
    if [[ $# -eq 4 ]]; then
        watch="$app/Watch/DarkMeshWatch.app"
        watch_id=$(plutil -extract CFBundleIdentifier raw -o - "$watch/Info.plist")
        xcrun devicectl device install app --device "$4" "$watch"
        xcrun devicectl device process launch --device "$4" "$watch_id"
    fi
fi
