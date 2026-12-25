# 权限与隐私

- 本地网络仅用于用户选择的私网相机。NSLocalNetworkUsageDescription 提供中英说明，NSAllowsLocalNetworking 限制在本地场景，无全局 ATS 例外。若系统拒绝，前往设置 → Lumivo 检查局域网权限。
- 可选 Hotspot Configuration 由系统弹窗批准，joinOnce 开启。应用不持久化 SSID 密码，不强制频段。系统可能自行保留网络信息。
- Photos 只申请 addOnly，NSPhotoLibraryAddUsageDescription。未请求读取、定位、蓝牙或组播。不创建账号，无遥测、广告和第三方上传。用户开启 iCloud 照片后，系统可能同步相册内容。
- UserDefaults 本地保存上次地址、客户端随机 ID、设备绑定和偏好。数据库包含媒体元数据、本地哈希、进度及保存收据，文件 URL 和会话头不进入数据库。任务文件夹排除可重新获取数据的 iCloud 备份。Documents 原件供用户通过“文件”使用。清理缓存只影响缩略图。
- 未加密的局域网 HTTP 可能被同网设备观察。仅连接自己的相机和可信网络。探针 list 会向本地终端显示对象 ID 与文件名。分享日志前删除个人信息，真实照片、凭据、地址、UDN、完整 URL 和抓包不得提交到仓库。
- 发布前需在 Xcode 审查隐私清单、签名和系统权限，真实核实后台、锁屏、存储与拒绝状态。
