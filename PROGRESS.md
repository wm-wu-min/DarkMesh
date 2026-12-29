# DarkMesh 进度

- Xcode 27.3 / iOS 27.3 SDK，最低 iOS 17。已配对 iPhone 16 Pro Max，开发者模式开启。首次未签名 arm64 构建通过。签名待复查。
- 正在接入 ARKit sceneDepth、独立 AVFoundation LiDAR、CoreMotion、Metal、体素地图和项目存储。工程自动包含 DarkMesh 目录下源文件。
- 运行 ./build.sh device 或 ./build.sh sim。真机验收尚未开始。不要把构建、模拟器和真机结果混用。
- 已签名、安装并成功启动首个硬件检查包。用户已信任开发证书。离线几何、追踪、归档、深度采样与 Mac Metal 管线测试通过。
- 已接入传感器、渲染、项目、HUD；现进行集成构建和真机启动。首包启动不代表传感器验收。
