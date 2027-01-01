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

Install the iOS and watchOS SDKs and set `DEVELOPMENT_TEAM` and `DARKMESH_APP_ID` in Local.xcconfig. Both targets use these values. Rename any older PRODUCT_BUNDLE_IDENTIFIER override to DARKMESH_APP_ID. Select the DarkMesh scheme and your paired iPhone, enable Developer Mode and run. Allow camera and motion access. The simulator cannot supply LiDAR measurements.

## First scan

In **夜视**, open Layers and tap **光谱线框 · 低亮实景** for a faint camera background and a radial red-to-violet wireframe. Use **边看边调** to adjust the visible result and **高级调节** for depth, fusion and performance controls. The grid is a material drawn only over measured faces. Set its share to zero to see the original triangle edges. Display simplification leaves saved geometry intact.

Night Vision runs on a dedicated depth queue. The renderer takes the newest measured mesh even when map registration is busy. During tracking loss **局部夜视** shows local depth and range, including a temporary live fallback for model-only mode. Unregistered frames do not update history or the route. In a blend, a current depth reading takes precedence over a conflicting old surface. Rear Night Vision can recognize prior views in the background and verify alignment before rejoining the stored map.

Choose live depth (**仅实时**), a depth-aware blend (**实时＋模型**) or the continuously updated model (**仅模型**). Model-only mode writes to an aligned shared scene while tracking is reliable. Mixed mode requires explicit opt-in for automatic updates to a shared scene.

1. Start in **夜视** (Night Vision). Point at nearby objects to see current depth immediately. Use the layers menu to change the rendering style or measure between two points.
2. Switch to **扫描** (Scanner). Tap to capture a frame or hold to accumulate. Turn slowly, keeping some overlap, and scan again. The overlap indicator refers only to valid depth samples in the current view.
3. Open **地图** (Map). Drag to orbit, pinch to zoom and double-tap to fit. The automatic night layer and manual scans are separate. The map displays the last active layer.
4. Open the folder and choose **保存空间副本** to save a copy before leaving the app or switching sensor modes. Export binary XYZ PLY, untextured OBJ and segmented CSV paths. Coordinates use metres in a right-handed, Y-up frame.

The layers menu also offers **沿轨迹返程** to follow the latest continuous route segment. Tracking loss pauses guidance. Local projects can include an ARWorldMap for relocalization. Without a usable world map, you can still explore a saved scan and align a new depth frame manually.

## Close-ups and moving objects

Save your work before changing the camera. Select **设置 → 深度相机 → 前置 TrueDepth · 精扫** and start with an object about 20–50 cm from the front camera. Tap **单帧精扫** in Night Vision to inspect an isolated, full-resolution depth capture. Tap **加入空间** to add it to the scene, then **保存空间副本** in the folder to persist it. Saving the preview directly keeps only the isolated capture. Front mode uses 3 mm voxels and a default 65 cm depth cutoff. Voxel size is not a measurement accuracy claim. It does not read Face ID enrollment data, log routes or support world-map relocalization.

### Explore and extend a saved space

Use the walking icon in Map to look around by dragging and move forward or back by pinching. With reliable tracking, the eye icon follows the phone. The camera button blends in live video. Tap the shutter to add one scan or hold it to keep scanning.

Tap the stacked layers button and choose **切至前置 · 自动对齐** or **切至后置 · 自动对齐**. Aim the new lens at the area just scanned, holding the phone steady. The app keeps the motion reference across the camera switch, then checks two independent geometry fits before adding the first frame. Large moves, flat walls, repeated structures, lost tracking and insufficient overlap can prevent alignment. Move closer to the previous viewpoint or use the three-point manual fallback.

### Apple Watch viewfinder

Open DarkMesh on both devices and keep the iPhone app in the foreground. The watchOS 10+ companion requests downscaled frames of the real Metal output over WatchConnectivity. Tap the preview to toggle crop or fit. In front TrueDepth Night Vision, tap **精扫** to capture and **加入空间** to add the model to the scene. **采集** takes a single scan when tracking is stable. In Scanner the watch adds live, unsaved depth to its viewfinder even when the map is empty. The phone still requires a deliberate scan. Previews are bandwidth-limited, clear stale imagery and do not record video.

If WatchConnectivity is unavailable, the watch tries a local Wi-Fi connection. Keep both devices on the same private IPv4 subnet. If needed, tap Wi-Fi on the watch and enter the phone address from **设备设置 → Apple Watch**. Approve the matching code on the phone only after comparing it with your own watch. The encrypted local stream and shutter can be disabled or revoked in that section.

**复扫更新旧物体** in the Scanner layers menu is on by default. A rescan removes old geometry when new depth and its neighbors show a farther surface behind it. Missing depth, nearer occlusion and out-of-view regions are protected. Disable this switch to accumulate both positions. Expiry and memory limits still apply. Undo restores the previous scan.

## Tracking and limits

ARKit supplies scene depth and world tracking. If depth drops out, DarkMesh can attempt direct LiDAR capture. A motion-constrained point-to-plane registration step estimates translation and small yaw corrections. Single planes, low overlap and fast motion can make that estimate ambiguous. Drift-free tracking in total darkness is not guaranteed.

**极暗位姿核验** is enabled by default for rear Night Vision and Scanner. Under high exposure or insufficient visual features, automatic fusion checks the visual pose against measured depth from a recent reference frame and independent motion readings. It applies bounded corrections and pauses map updates on conflict. Where thermal limits allow, tracking retains native depth samples when rendering at lower resolution. When the reference has holes, the tracker also tries projecting its measured points into the new frame, checking the result across multiple regions. In Scanner, predictions without depth support stop displaying the old model after 0.18 seconds or 4 cm. The diagnostic ratio shows valid rays over total tracking samples.

If normal visual tracking returns but fusion is still paused, aim at previously scanned geometry and hold steady. A verified map match can bind the AR pose from the same depth capture. A nearby camera can also rejoin through a same-session anchor, continuous IMU agreement and multiple depth checks. A cold start in darkness can lack that anchor. In that case, recovery still requires overlapping measured geometry.

Hold still for about half a second to calibrate acceleration bias. During brief tracking gaps, the app integrates gravity-compensated motion, checks local depth patches and can match rear-camera texture against metric depth. Inertial preview alone cannot write a map. Consecutive depth checks across multiple regions permit scan updates without clearing displaced objects or recording the path. Prediction is bounded by elapsed time (default 1.5 seconds) and one metre of estimated travel. The depth input rate in Hz and render FPS are displayed separately.

Under **高级调节 → 定位与极暗环境**, choose automatic fusion, depth with inertial tracking, or ARKit. Geometry can correct small heading errors while estimating translation. Historical comparisons in Night Vision run independently of live display. A return from depth tracking checks simultaneous geometry for a shift in the AR coordinate frame. Enable strict checks to require three consecutive reliable estimates. Low-light compensation and manual exposure depend on camera support. Outdoor assistance optionally uses foreground Core Location fixes to check slow horizontal drift over longer distances. Projects do not contain geographic coordinates.

Use **高级调节 → 空间记忆** to set a fixed per-layer budget of 240,000–1,920,000 points (default 960,000). Night Vision and Scanner have separate maps until joined. At capacity, neighboring voxels merge to preserve spatial coverage at lower detail. Opt into **不限点数** for growth beyond 1.92 million points. Low process headroom, a system memory warning or the per-layer buffer guard (7 million points or 21 million triangles) triggers removal of the oldest points, incident faces and undo data. iOS can still terminate a memory-intensive scan.

**永久保留** disables timed expiration for the current session. Alternatively choose 30 seconds to 24 hours. Active rescans and Night Vision have independent switches for removing displaced objects. Save manually before closing the app. Exported surfaces preserve gaps in the measurements. Projects can reveal private layouts, paths and visual features. Review [SECURITY.md](SECURITY.md) before sharing.

## Verification

```sh
./test.sh                 # Mac with a Metal GPU
./test.sh --cpu-only      # geometry, tracking, route and file tests
./build.sh sim            # simulator build
./build.sh device         # unsigned iOS release build
```

Device logs on an iPhone 16 Pro Max confirmed depth acquisition through ARKit and direct rear LiDAR, rendering mode changes, accumulated geometry and route sampling. Short render submission samples were often near 60 FPS. Accuracy in total darkness, long-term thermal behavior front camera overlay, and cross-session alignment require further field testing. Synthetic test inputs are isolated in [Tests](Tests).

Contributions are welcome under the [MIT license](LICENSE).
