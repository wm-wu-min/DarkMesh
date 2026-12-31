# 安全与隐私 · Security and privacy

请仅打开可信来源的扫描文件。地图、导出模型和分段轨迹可能包含可定位的房间结构、活动路线及视觉特征。请勿把私人数据作为公开问题的附件。

默认室内模式不请求位置。开启室外位置辅助后，后置扫描可在使用期间读取精确位置，在本机计算相对水平位移。经纬度不写入扫描项目、导出文件或预览，也不写入应用诊断日志。关闭辅助或进入后台会停止请求位置。拒绝位置权限仍可进行本地扫描。

打开手表端并保持手机端在前台时，配对手表可以接收渲染预览、定位状态和距离读数，或触发快门。开启实景叠加后，预览也包含相机画面。请勿把配对设备交给不信任的人使用。

局域网备用通道使用 CryptoKit 的 Curve25519 密钥协商和 AES-GCM 加密请求、画面及快门指令。请只批准自己设备上相同的配对数字。可在设备设置中关闭直连或撤销授权。

发现涉及未授权数据访问、文件解析或敏感信息泄露的问题时，请优先使用 GitHub Security 页面的私密报告入口（若可用）。若该入口不可用，请只提交不包含复现细节的联系请求，等待维护者提供私密渠道。请勿公开发布密钥、证书、完整日志、攻击代码或敏感样本。

Only open trusted scan files. A project may contain room geometry, motion paths and visual features. Do not attach personal scans or full logs to public issues.

Indoor mode does not request location. Optional outdoor assistance uses precise foreground location during rear-camera scanning to estimate relative horizontal motion on the phone. Geographic coordinates are excluded from projects, exports, previews and app diagnostics. Location updates stop when assistance is disabled or the app enters the background. Local scanning works without location permission.

The paired watch can request live rendered frames, tracking status and distance while the iPhone app is in the foreground. It can also trigger the shutter. Enabling camera blending includes the camera view in the preview.

Local fallback uses CryptoKit Curve25519 key agreement and AES-GCM for requests, preview data and shutter commands. Only approve a matching code on your own devices. Disable the listener or revoke authorization in device settings.

For security-sensitive reports, use GitHub's private vulnerability reporting option if available. Otherwise, open a minimal public request for a private contact channel without technical details or sensitive attachments. Include affected versions and a concise impact description in the private report.
