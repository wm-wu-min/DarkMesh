<p align="center"><img src="DarkMesh/Assets.xcassets/AppIcon.appiconset/DarkMesh.png" width="112" alt="DarkMesh app icon"></p>

# DarkMesh

[简体中文](README.md) · [Field test notes](PROGRESS.md) · [Contributing](CONTRIBUTING.md) · [MIT license](LICENSE)

DarkMesh turns real LiDAR depth measurements into a live point cloud or triangular wireframe on an iPhone. It runs offline with SwiftUI, Metal, ARKit, AVFoundation and Core Motion. The interface is in Simplified Chinese.

> **Safety** · Black areas represent unknown space. Glass, thin obstacles and steps may be missing. The return guide follows recorded positions and cannot assess whether a route is clear. Never rely on the app for safe navigation.

## Run on an iPhone

You need an iPhone running iOS 17 or later with rear LiDAR or a compatible front TrueDepth camera and a Mac with Xcode and the iOS SDK. No third-party packages are required.

```sh
git clone https://github.com/wm-wu-min/DarkMesh.git
cd DarkMesh
cp Local.xcconfig.example Local.xcconfig
open DarkMesh.xcodeproj
```

Set your own development team and unique bundle identifier in the ignored local configuration file or in Signing & Capabilities. Select the DarkMesh scheme and your paired iPhone, enable Developer Mode and run. Allow camera and motion access. The simulator cannot supply LiDAR measurements.

## First scan

1. Start in **夜视** (Night Vision). Aim at a corner with furniture and wait for stable tracking. Use the layers menu to change the rendering style or measure between two points.
2. Switch to **扫描** (Scanner). Tap to capture a frame or hold to accumulate. Turn slowly, keeping some overlap, and scan again. The overlap indicator refers only to valid depth samples in the current view.
3. Open **地图** (Map). Drag to orbit, pinch to zoom and double-tap to fit. The automatic night layer and manual scans are separate. The map displays the last active layer.
4. Open the folder and choose **保存空间副本** to save a copy before leaving the app or switching sensor modes. Export binary XYZ PLY, untextured OBJ and segmented CSV paths. Coordinates use metres in a right-handed, Y-up frame.

The layers menu also offers **沿轨迹返程** to follow the latest continuous route segment. Tracking loss pauses guidance. Local projects can include an ARWorldMap for relocalization. Without a usable world map, you can still explore a saved scan and align a new depth frame manually.

## Close-ups and moving objects

Save your work before changing the camera. Select **设置 → 深度相机 → 前置 TrueDepth · 精扫** and start with an object about 20–50 cm from the front camera. Tap **单帧精扫** in Night Vision to inspect an isolated, full-resolution depth capture. Tap **加入空间** to add it to the scene, then **保存空间副本** in the folder to persist it. Saving the preview directly keeps only the isolated capture. Front mode uses 3 mm voxels and a default 65 cm depth cutoff. Voxel size is not a measurement accuracy claim. It does not read Face ID enrollment data, log routes or support world-map relocalization.

### Explore and extend a saved space

Use the walking icon in Map to look around by dragging and move forward or back by pinching. With reliable tracking, the eye icon follows the phone. The camera button blends in live video. Tap the shutter to add one scan or hold it to keep scanning.

To combine front TrueDepth and rear LiDAR captures, change the depth camera and choose **保留空间并切换**. The two cameras run in sequence. Frame the same distinctive area and tap **三点对齐并补扫**. Pick three well-separated, non-collinear landmarks in the same order on the old map and frozen capture. Inspect the mint and orange overlay before tapping **对齐并加入此帧**. If tracking breaks while picking, only the frozen frame is added. Repeat alignment with stable tracking to resume live capture.

**复扫更新旧物体** in the Scanner layers menu is on by default. A rescan removes old geometry when new depth and its neighbors show a farther surface behind it. Missing depth, nearer occlusion and out-of-view regions are protected. Disable this switch to accumulate both positions. Expiry and memory limits still apply. Undo restores the previous scan.

## Tracking and limits

ARKit supplies scene depth and world tracking. If depth drops out, DarkMesh can attempt direct LiDAR capture. A motion-constrained point-to-plane registration step estimates translation when visual tracking is limited. Single planes, low overlap and fast motion can make that estimate ambiguous. The app suspends map and path writes for unreliable poses. It does not guarantee drift-free tracking in total darkness.

Each layer is bounded to 240,000 points and 720,000 faces. The oldest data may be evicted. Exported surfaces preserve gaps in the measurements. Projects can reveal private layouts, paths and visual features. Review [SECURITY.md](SECURITY.md) before sharing.

## Verification

```sh
./test.sh                 # Mac with a Metal GPU
./test.sh --cpu-only      # geometry, tracking, route and file tests
./build.sh sim            # simulator build
./build.sh device         # unsigned iOS release build
```

Device logs on an iPhone 16 Pro Max confirmed depth acquisition through ARKit and direct rear LiDAR, rendering mode changes, accumulated geometry and route sampling. Short render submission samples were often near 60 FPS. Accuracy in total darkness, long-term thermal behavior front camera overlay, and cross-session alignment require further field testing. Synthetic test inputs are isolated in [Tests](Tests).

Contributions are welcome under the [MIT license](LICENSE).
