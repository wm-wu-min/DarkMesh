<p align="center">
  <img src="DarkMesh/Assets.xcassets/AppIcon.appiconset/DarkMesh.png" width="128" height="128" alt="DarkMesh 应用图标">
</p>
<h1 align="center">DarkMesh</h1>
<p align="center"><strong>用 iPhone 的 LiDAR 看见空间结构</strong><br>
实时三维夜视 · 主动点云扫描 · 空间记忆与循迹返程</p>
<p align="center">
  <a href="README.en.md">English</a> ·
  <a href="docs/guide.zh-CN.md">使用手册</a> ·
  <a href="PROGRESS.md">真机测试记录</a> ·
  <a href="CONTRIBUTING.md">参与开发</a> ·
  <a href="LICENSE">MIT License</a>
</p>

DarkMesh 是一款在 iPhone 上离线运行的空间扫描工具。它把 LiDAR 实测深度投影到三维空间，用 Metal 在纯黑背景上绘制点云、三角线框和表面。你可以实时观察桌椅轮廓，也可以只在按下扫描键时记录空间，转身后再回看之前扫过的区域。

**硬件要求** · 配有后置 LiDAR 的 iPhone，iOS 17 或更高版本。应用界面为简体中文。源码用 Swift 和 SwiftUI 编写，无第三方运行依赖。

> [!WARNING]
> 黑色空白代表未知区域。玻璃、反光面、细小物体和台阶边缘都可能漏检。返程箭头只指向历史轨迹，无法判断前方是否安全。请在安全环境中静止测试暗光功能。

## 三种模式

| 模式 | 使用方式 | 画面和数据 |
| --- | --- | --- |
| 夜视 | 对准物体，使用图层菜单切换点云、线框、表面或混合 | 实时深度、中心测距、近处高亮，可选择相机混合和历史记忆 |
| 扫描 | 轻触采集一次，长按连续采集，转向后继续 | 独立的手动地图，支持暂停、撤销上一轮、局部擦除和视野重合率 |
| 地图 | 拖动旋转，捏合缩放，双击查看全图 | 查看进入地图前的图层、历史路线与朝向，可切换平移、俯视和第一人称 |

**第一次扫描**：把手机对准有桌椅的墙角，等待定位稳定。切到「扫描」，轻触一次。缓慢向侧面转动，保留部分视野重叠，再扫一次。进入「地图」旋转检查拼接。回到「扫描」或对应地图，点文件夹 →「保存新副本」。

- **两点测量**：用图层菜单标记准星处的 A 点，移动到 B 点后点提示条，读取空间距离和高差。
- **循迹返程**：图层 →「沿轨迹返程」。只回溯最近一段连续轨迹，定位不可靠时暂停。
- **视野重合率**：统计当前有效深度采样中与已有点云重合的比例。该数值不表示房间整体完成度。

## 从源码安装

需要 Mac 和包含 iOS SDK 的 Xcode。可从 [GitHub 下载 ZIP](https://github.com/wm-wu-min/DarkMesh/archive/refs/heads/main.zip)，或运行

```sh
git clone https://github.com/wm-wu-min/DarkMesh.git
cd DarkMesh
cp Local.xcconfig.example Local.xcconfig
open DarkMesh.xcodeproj
```

1. 在 Xcode 中登录自己的 Apple 账号。编辑本地 `Local.xcconfig`，填入开发团队 ID 和唯一的 Bundle ID。也可在 Target → Signing & Capabilities 设置个人团队和标识符，保留自动签名。
2. 连接并解锁 iPhone，按系统提示信任电脑、开启开发者模式。选择 DarkMesh 和这台 iPhone，按 ⌘R。
3. 首次运行时允许相机和运动访问。若系统要求信任开发者，在「设置 → 通用 → VPN 与设备管理」中完成验证。

`Local.xcconfig` 已被 Git 忽略。模拟器可构建界面，无法提供真实 LiDAR 数据。请勿将开发证书、描述文件或私人空间扫描提交到仓库。

### 命令行与测试

```sh
./test.sh                         # 在有 Metal GPU 的 Mac 上运行全部离线测试
./test.sh --cpu-only              # 无 GPU 的环境运行算法与文件测试
./build.sh sim                    # 模拟器 Debug 构建
./build.sh device                 # 未签名的 iOS Release 构建
xcrun devicectl list devices
./build.sh install DEVICE_UDID TEAM_ID
```

测试数据仅存在于 [Tests](Tests)，不会被编进应用。构建输出在 `.build/Xcode/Build/Products/`。更多说明见[使用手册](docs/guide.zh-CN.md)。

## 文件与隐私

| 格式 | 内容 | 用途 |
| --- | --- | --- |
| `.darkmesh` | 点、面、分段路径及可用时的 ARWorldMap | 保存在本机，重新加载或续扫 |
| `.ply` | 二进制小端 XYZ 点云 | 点云处理 |
| `.obj` | 无纹理三角面 | 查看和编辑实测表面 |
| `.csv` | 带分段编号的三维轨迹 | 路线分析与误差评估 |

几何数据以米为单位，右手坐标系，Y 轴向上。夜视自动记忆和主动扫描分别存储，路径共用。保存、导出跟随当前图层。退出或手动切换传感器前请保存。缺少可用重定位数据的历史项目只能查看和导出。

深度处理、定位和建图均在设备上完成。关闭相机混合后，ARKit 仍可使用摄像头辅助定位。项目不保存原始彩色视频，但几何、路径和视觉特征可能暴露室内布局。请仅分享可公开的数据。

## 实现与限制

| 环节 | 源码 | 方法 |
| --- | --- | --- |
| 深度与位姿 | [Depth](DarkMesh/Depth.swift) · [Tracking](DarkMesh/Tracking.swift) | 相机内参反投影、无效深度过滤、ARKit 追踪、Core Motion 姿态约束与点到平面配准 |
| 空间融合 | [Fusion](DarkMesh/Fusion.swift) | 2.5 cm 体素加权融合、深度跳变过滤、历史冲突清理，每层最多 24 万点和 72 万个三角面 |
| 实时绘制 | [Renderer](DarkMesh/Renderer.swift) · [Shaders](DarkMesh/Shaders.swift) | Metal 深度测试、线框、点精灵与基于实测点的扫描动画 |
| 轨迹与返程 | [RouteCorrection](DarkMesh/RouteCorrection.swift) · [ReturnGuide](DarkMesh/ReturnGuide.swift) | AR 锚点局部修正与分段回溯 |
| 项目管理 | [Archive](DarkMesh/Archive.swift) · [Projects](DarkMesh/Projects.swift) | 本地归档、ARWorldMap 恢复、PLY / OBJ / CSV 导出 |

ARKit 持续缺少有效深度时，应用会尝试直接使用 AVFoundation LiDAR。光照恢复后可点提示切回 ARKit。单面墙、快速转动或缺少重叠可能导致位移估计失效，此时暂停写入历史地图和路径。尚无全局位姿图优化，无法保证纯黑环境下长期稳定定位。

**验证状态** · iPhone 16 Pro Max 真机日志已记录 ARKit 与直连深度、点云和线框切换、地图累积和路径采样。短时渲染提交频率多次接近 60 FPS。纯黑冷启动精度、长时间功耗和跨会话重定位仍待系统验证。参见[验收清单](PROGRESS.md)。

## 参与项目

欢迎通过 [Issues](https://github.com/wm-wu-min/DarkMesh/issues) 提交可复现的问题、设备测试结果或改进建议。请先阅读[贡献指南](CONTRIBUTING.md)和[隐私与安全说明](SECURITY.md)。

本项目采用 [MIT 许可证](LICENSE)。
