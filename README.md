# Lumivo

面向 iPhone 的只读相机原件导入工具。首个实验目标为 Panasonic LUMIX DC-S9。**S9 兼容性待真机验证。** 本项目与松下无隶属关系。应用无需电脑、账号或云端服务。

## 本地运行

在装有 Xcode 26、iOS 18 以上 iPhone 模拟器、Swift 6 和 Python 3 的 Mac 上进入工程根目录。没有外部 Swift 包依赖。

```sh
Scripts/bootstrap.sh
Scripts/build.sh
Scripts/test.sh
open Lumivo.xcodeproj
```

选择共享的 Lumivo scheme 和 iPhone 模拟器运行。点 **Mock Camera** 查看 1,050 个模拟项目。缩略图是重复的合成测试图，另有一个合成视频样本。长按预览，点选或打开滑动多选。全选只覆盖当前已加载的筛选结果，底部继续加载。选择保存位置与 JPEG、RAW 或两者后开始导入。视频独立保存。没有对应资源时不会用缩略图替代。模拟 App 内没有可供真实解码的 RAW 样张。

**文件** 写入“我的 iPhone → Lumivo”，使用 UUID 避免重名。**系统相册** 首次保存会请求添加权限，RAW 与 JPEG 各自保存，原件不经重新编码。传输页可以暂停、继续、重试和取消，取消保留局部文件。历史标为“保存结果待确认”时先在目标位置人工核对，再选择确认已保存或允许重试。重试可能新增副本。

真机需在 Signing & Capabilities 选择自己的 Team、唯一 Bundle ID 和 Hotspot Configuration 授权。若签名不支持该能力，可去掉此 entitlement，仅手动在系统设置加入 Wi-Fi，不填写应用内 SSID。需在手机上允许本地网络访问。参见 [权限与隐私](docs/privacy.md)。

## 在自己的 S9 上验证

1. 停止官方 App 的活动连接。记录相机型号、固件、网络模式和菜单实际路径。确认拍摄、录制、写卡已结束，按机身指引打开手机连接或远程浏览，手动加入热点。若浏览要求播放模式，在机身自行选择。Lumivo 不会更改模式。
2. 先按 [协议验证步骤](docs/protocol/S9.md) 在 Mac 核对一个原件及其 SD 卡 SHA-256。IP 只填相机实际私网 IPv4。探针与手机分开测试，不要同时连接。授权失败或 busy 时停止，检查相机状态。
3. 在手机上填 IP，点连接并在机身授权。首次信任的 UDN 绑定到该 IP，地址被其他相机占用时拒绝连接。核实换机后可在断开状态下从设置忘记绑定。每次真实会话使用新媒体作用域，以免换卡误跳过。跨会话可能重复下载。
4. 恢复历史任务前重新连接同一机身，并重新加载包含对应对象的目录页。核对对象、文件名、时间与大小。缺失可靠身份时重新选择。只有服务器返回匹配的强 ETag 与有效 206 才会续写。忽略 Range 的 200 响应从文件头重写。
5. 锁屏及后台需单独验证。iOS 18–25 进入后台时主动做短时检查点。iOS 26+ 尝试申请用户发起的持续处理任务，未获调度则暂停。

## 开发入口

- [架构与数据流](docs/architecture.md) · [协议和阻塞项](docs/protocol/S9.md) · [能力表](docs/protocol/capabilities.json)
- [测试报告](docs/test-report.md) · [性能验证](docs/benchmarks/README.md) · [实施范围](docs/specification.md)
- [第三方参考](THIRD_PARTY_NOTICES.md) · [维护规则](AGENTS.md)

Linux 仅运行核心包、CLI 与 HTTP 模拟。需要 Swift 6、SQLite3 和 OpenSSL 开发文件、Python 3。应用没有 Python 或 OpenSSL 运行时依赖。执行 `swift test --package-path Packages/LumivoCore` 可单独验证核心。HTTP 检查需允许回环套接字。
