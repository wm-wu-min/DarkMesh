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

**硬件要求** · iOS 17 或更高版本。后置模式需要配有 LiDAR 的 iPhone，前置精扫需要支持绝对深度输出的 TrueDepth 相机。应用界面为简体中文。源码用 Swift 和 SwiftUI 编写，无第三方运行依赖。

> [!WARNING]
> 黑色空白代表未知区域。玻璃、反光面、细小物体和台阶边缘都可能漏检。返程箭头只指向历史轨迹，无法判断前方是否安全。请在安全环境中静止测试暗光功能。

## 三种模式

| 模式 | 使用方式 | 画面和数据 |
| --- | --- | --- |
| 夜视 | 对准物体，使用图层菜单切换点云、线框、表面或混合 | 实时深度、中心测距、近处高亮，可选择相机混合和历史记忆 |
| 扫描 | 轻触采集一次，长按连续采集，转向后继续 | 独立的手动地图，支持暂停、撤销上一轮、局部擦除和视野重合率 |
| 地图 | 拖动旋转，捏合缩放，双击查看全图 | 查看进入地图前的图层、历史路线与朝向，可切换平移、俯视和第一人称 |

### 光谱夜视

在「夜视」点右上角三层图标，选择 **光谱线框 · 低亮实景**。预设使用 18% 相机实景，近处从红经橙、黄过渡到绿，远处转为青、蓝和淡紫。保留纯黑背景时，把相机实景调到零。网纹只画在有实测三角面的区域，网纹间距不代表测距精度。

- 「仅实时」隐藏历史模型。「实时＋模型」分别绘制两层深度，同一表面按比例合成。「仅模型」隐藏即时画面，定位稳定时仍会更新模型。
- 「边看边调」让画面保留在屏幕上，左右滑动参数列表，选择近端颜色距离、网纹间距、模型不透明度、面数或相机实景等参数。
- 「高级调节」提供深度接缝、防抖、融合、连扫和刷新率控制。查看[图层与光谱设置](docs/guide.zh-CN.md#图层与光谱设置)了解哪些参数影响后续建图。

**第一次扫描**：把手机对准有桌椅的墙角，等待定位稳定。切到「扫描」，轻触一次。缓慢向侧面转动，保留部分视野重叠，再扫一次。进入「地图」旋转检查拼接。回到「扫描」或对应地图，点文件夹 →「保存空间副本」。

- **两点测量**：用图层菜单标记准星处的 A 点，移动到 B 点后点提示条，读取空间距离和高差。
- **循迹返程**：图层 →「沿轨迹返程」。只回溯最近一段连续轨迹，定位不可靠时暂停。
- **视野重合率**：统计当前有效深度采样中与已有点云重合的比例。该数值不表示房间整体完成度。

## 近距离精扫与复扫更新

**前置 TrueDepth** · 先保存当前项目，前往「设置 → 深度相机 → 前置 TrueDepth · 精扫」，确认切换。将小物体朝向屏幕顶部镜头，建议从 20–50 cm 开始调整。在夜视中点「单帧精扫」，可从一张原生分辨率的深度图生成独立模型。预览中点「加入空间」，再打开文件夹点「保存空间副本」。直接保存预览则只保存这一帧。

前置采用结构光深度，不读取 Face ID 身份数据。距离上限默认 65 cm，可调为 25–100 cm。前置体素边长 3 mm 是融合参数，无法据此推断测量精度。纯平面、反光和过快移动会影响配准。前置不记录路线，不支持 ARWorldMap 续扫。

**游览和补扫** · 地图里点行走图标可自由漫游已保存的空间，拖动转向，捏合前进或后退。定位稳定时点眼睛，移动手机查看同一个空间。相机按钮叠加实景，快门轻触补扫，长按连续采集。

**前后摄自动对齐** · 扫描一处有结构变化的区域，点右上角三层图标 →「切至前置 · 自动对齐」或「切至后置 · 自动对齐」。转动手机，让新镜头对准刚扫过的同一区域并保持稳定。两次独立匹配一致时自动加入一帧，进入相机漫游，可直接点快门或长按补扫。两个镜头分时工作。匹配不可靠时保留原图，移动到更有特征的位置重试或使用三点对齐。[使用步骤](docs/guide.zh-CN.md#空间游览与跨镜头补扫)

**Apple Watch 取景** · 可选的 watchOS 10+ 配套应用会显示手机实际渲染的点云、线框、实景混合或地图。两端打开 DarkMesh，保持手机应用在前台。在手表轻点画面切换裁切和完整视野，用快门遥控前置精扫或补扫。扫描模式中，即使尚未按快门，手表也显示当前深度，手机继续按主动扫描规则绘制。优先使用系统配对通道，失联时自动尝试已授权的同一 Wi-Fi 连接。[安装和取景](docs/guide.zh-CN.md#apple-watch-取景)

**大空间扫描** · 在「设置 → 高级调节 → 空间记忆」选择保留方式。夜视记忆和主动扫描各有一张地图，加入共享空间后共用一张。要保留整片区域，选「永久保留」并使用固定容量（每层 24–192 万点，默认 96 万点），接近上限会合并邻近点。要优先保留近期细节，打开「不限点数」。该模式可以超过 192 万点，内存紧张或接近渲染上限时会清理最早的点、关联三角面和撤销缓存。永久保留只关闭按时过期。退出前需手动保存。[容量和限制](docs/guide.zh-CN.md#大空间与记忆保留)

**极暗环境和漂移** · 打开「高级调节 → 定位与极暗环境」。室内默认使用自动融合，视觉追踪正常时历史点云匹配待命。深度惯性用实测表面同步估算位移和小幅航向偏差。看到「定位弱」时，先缓慢回看扫过的墙角或桌椅。可以开启「严格核验后写图」和定位详情。室外可选系统位置辅助，仅用于长距离水平漂移校核。[曝光、传感器和定位说明](docs/guide.zh-CN.md#低照度和中断)

**极暗位姿核验** · 后置夜视和主动扫描默认开启。曝光很高或视觉特征不足时，自动融合会把当帧实测深度与近期参考帧对齐，用姿态核对小幅转动，即使视觉状态仍显示正常也会检查慢漂移。小偏差逐步修正，明显冲突时暂停写图。旧参考帧缺点较多时，会反过来把旧点投向新帧复核。极暗下纯推算超过 0.18 秒或 4 厘米仍无深度支持，就暂时隐藏旧模型。开启「主画面显示定位详情」可查看核验状态与有效点数。

**自动融合恢复** · 如果亮度恢复后仍提示「仅姿态」，请缓慢看回刚扫过的立体结构并持稳。应用会利用同一会话的空间锚点、连续深度和姿态自动核验，找回地图后再继续融合。锚点与路径记录开关独立。纯黑启动或完全没有重叠时仍可能需要回到已扫描区域。

**短距离移动** · 开始时静止约半秒，让手机校准加速度偏差。短暂失配时用姿态和加速度预测位移，在预测位置附近搜索深度特征，后置还可结合图像纹理。「仅预览」暂停写图。「深度辅助」在多帧深度一致后允许补扫，但不删除旧物体或续写路径。推算默认最多 1.5 秒、累计 1 米。只对着平墙时仍可能失去横向位置。若出现「视觉追踪可用」，可一键切回自动融合。

**复扫更新旧物体** · 在「扫描 → 图层」或「设置 → 主动扫描」切换，默认开启。打开时，如果新视角在旧物体位置测到更远的表面且相邻深度一致，移除已腾空位置的旧点和相连三角面。关闭时，新扫描叠加到已有地图。两者均受记忆时限和容量限制。遮挡、缺失深度和视野外区域不作为删除证据。可撤销上一轮扫描。

## 从源码安装

需要 Mac 和包含 iOS SDK 的 Xcode。可从 [GitHub 下载 ZIP](https://github.com/wm-wu-min/DarkMesh/archive/refs/heads/main.zip)，或运行

```sh
git clone https://github.com/wm-wu-min/DarkMesh.git
cd DarkMesh
cp Local.xcconfig.example Local.xcconfig
open DarkMesh.xcodeproj
```

1. 在 Xcode 中登录自己的 Apple 账号。编辑本地 `Local.xcconfig`，填写 `DEVELOPMENT_TEAM` 和唯一的 `DARKMESH_APP_ID`，两个目标共用此配置。升级旧配置请将 `PRODUCT_BUNDLE_IDENTIFIER` 更名为 `DARKMESH_APP_ID`，原值保持不变。Xcode 需安装 iOS 和 watchOS 平台组件。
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
./build.sh install DEVICE_UDID TEAM_ID WATCH_UDID  # 同时注册、安装配对手表
```

测试数据仅存在于 [Tests](Tests)，不会被编进应用。构建输出在 `.build/Xcode/Build/Products/`。更多说明见[使用手册](docs/guide.zh-CN.md)。

## 文件与隐私

| 格式 | 内容 | 用途 |
| --- | --- | --- |
| `.darkmesh` | 点、面、分段路径及可用时的 ARWorldMap | 保存在本机，重新加载或续扫 |
| `.ply` | 二进制小端 XYZ 点云 | 点云处理 |
| `.obj` | 无纹理三角面 | 查看和编辑实测表面 |
| `.csv` | 带分段编号的三维轨迹 | 路线分析与误差评估 |

几何数据以米为单位，右手坐标系，Y 轴向上。默认夜视记忆和主动扫描分层，加入空间后各模式共用选定地图。保存、导出跟随当前图层。退出前请手动保存。缺少重定位数据的历史项目也可自由漫游、导出或三点对齐后续扫。

深度处理、定位和建图均在设备上完成。关闭相机混合后，ARKit 仍可使用摄像头辅助定位。项目不保存原始彩色视频，但几何、路径和视觉特征可能暴露室内布局。请仅分享可公开的数据。

## 实现与限制

| 环节 | 源码 | 方法 |
| --- | --- | --- |
| 深度与位姿 | [Depth](DarkMesh/Depth.swift) · [Tracking](DarkMesh/Tracking.swift) | 相机内参反投影、无效深度过滤、ARKit 追踪、Core Motion 姿态约束与点到平面配准 |
| 短时推算 | [Inertial](DarkMesh/Inertial.swift) · [DepthLandmarks](DarkMesh/DepthLandmarks.swift) · [VisualSeed](DarkMesh/VisualSeed.swift) | 静止校准、速度与位移积分、局部深度特征和图像纹理交叉核验 |
| 跨镜头对齐 | [Alignment](DarkMesh/Alignment.swift) · [选点界面](DarkMesh/AlignmentView.swift) | 三点刚体配准、局部迭代细化、误差与重叠检查 |
| 空间融合 | [Fusion](DarkMesh/Fusion.swift) · [MemoryPressure](DarkMesh/MemoryPressure.swift) | 后置 2.5 cm、前置 3 mm 体素加权融合、深度跳变过滤、历史冲突清理、固定容量合并或按内存余量回收 |
| 定位辅助 | [MapRelock](DarkMesh/MapRelock.swift) · [OutdoorAid](DarkMesh/OutdoorAid.swift) · [ExposureControl](DarkMesh/ExposureControl.swift) | 回看历史点云、室外水平漂移校核、低光与手动曝光 |
| 实时绘制 | [Renderer](DarkMesh/Renderer.swift) · [Shaders](DarkMesh/Shaders.swift) | Metal 双深度合成、距离光谱、空间网纹、点精灵与实测扫描动画 |
| 显示调节 | [参数](DarkMesh/VisionControls.swift) · [深度防抖](DarkMesh/StableDepth.swift) · [网格简化](DarkMesh/DisplayMesh.swift) | 重投影、保留边界的显示减面、实时调节与持久化 |
| 轨迹与返程 | [RouteCorrection](DarkMesh/RouteCorrection.swift) · [ReturnGuide](DarkMesh/ReturnGuide.swift) | AR 锚点局部修正与分段回溯 |
| 项目管理 | [Archive](DarkMesh/Archive.swift) · [Projects](DarkMesh/Projects.swift) | 本地归档、ARWorldMap 恢复、PLY / OBJ / CSV 导出 |

ARKit 持续缺少有效深度时，应用会尝试直接使用 AVFoundation LiDAR。光照恢复后可点提示切回 ARKit。单面墙、快速转动或缺少重叠可能导致位移估计失效，此时暂停写入历史地图和路径。尚无全局位姿图优化，无法保证纯黑环境下长期稳定定位。

**验证状态** · iPhone 16 Pro Max 真机日志已记录 ARKit 与直连深度、点云和线框切换、地图累积和路径采样。短时渲染提交频率多次接近 60 FPS。纯黑冷启动精度、长时间功耗和跨会话重定位仍待系统验证。参见[验收清单](PROGRESS.md)。

## 参与项目

欢迎通过 [Issues](https://github.com/wm-wu-min/DarkMesh/issues) 提交可复现的问题、设备测试结果或改进建议。请先阅读[贡献指南](CONTRIBUTING.md)和[隐私与安全说明](SECURITY.md)。

本项目采用 [MIT 许可证](LICENSE)。
