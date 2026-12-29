# 参与 DarkMesh · Contributing

欢迎用中文或英文反馈。先阅读 [README](README.md) 和 [验收记录](PROGRESS.md)，确认设备条件与已知限制。

## 提交问题

1. 写明 iPhone 型号、iOS 版本、构建版本或提交号。无需提供设备序列号、UDID、Apple 账号或开发者团队 ID。
2. 描述光照、扫描距离、手机移动方式、显示模式、定位提示和复现步骤。区分 ARKit 与直连 LiDAR。
3. 写明预期、实际结果、是否可重复。性能问题请分别记录传感器帧数、渲染 FPS、时长和热状态。
4. 不要公开上传能识别住宅的点云、世界地图、路线或完整设备日志。安全问题见 [SECURITY.md](SECURITY.md)。

## 开发与提交

从 main 新建分支。项目自动编译 DarkMesh/ 下的 Swift 文件。合成深度帧、测试程序和固定输入仅放在 Tests/。修改算法时增加可重复的测试，避免用模拟数据填补正式应用的未知区域。

```sh
./test.sh
./build.sh device
git diff --check
```

无 GPU 的 macOS 环境可用 `./test.sh --cpu-only`。该命令跳过 Metal 管线验证。没有 LiDAR 时注明真机未测。若改动坐标、定位或渲染，请记录至少一个相关的实机验收场景和已知偏差。

Pull Request 请聚焦一个问题，简述行为变化、测试环境、测试结果和剩余风险。贡献代码按仓库 [MIT 许可证](LICENSE) 提供。

## English

Branch from main and keep changes focused. Put synthetic inputs in Tests/ only. Include reproducible tests for algorithm changes. Run the checks above and state which hardware checks you could not perform. Report lighting, movement, tracking status and capture mode without publishing private room scans, account identifiers or device logs. Contributions are submitted under the project's MIT license.

## 可选持续集成 / Optional CI

[macOS 检查模板](docs/ios-checks.yml) 用于运行 CPU 测试和未签名设备构建。模板默认不运行。仓库维护者可在启用 Actions 后，用拥有工作流写入权限的账号将它复制到 `.github/workflows/ios.yml` 并提交。模板仅读取仓库内容，无需签名证书。Metal 和 LiDAR 验收仍需本地硬件。

The [macOS CI template](docs/ios-checks.yml) runs CPU checks and an unsigned iPhone build. It is inactive by default. Maintainers with workflow permissions can copy it to `.github/workflows/ios.yml` to enable it. Metal and LiDAR checks still require local hardware.
