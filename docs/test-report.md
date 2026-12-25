# Lumivo 恢复版测试报告

环境为 Debian Linux x86_64、Swift 6.2、SQLite3 和 OpenSSL 开发文件、Python 3。此版本根据原实现记录恢复，以下结果由恢复后的代码重新运行产生。

| 检查 | 结果 |
|---|---|
| Scripts/bootstrap.sh | Swift Package 描述成功 |
| Scripts/build.sh | Release 核心库与 LumivoProbe 构建、链接成功 |
| swift test --package-path Packages/LumivoCore | Swift Testing 14 通过，0 失败 |
| python3 Scripts/integration.py | 回环 HTTP 21 通过，0 失败 |
| Scripts/test.sh | 顺序执行上述 35 项和 App、UITest 语法检查，通过 |
| plutil -lint | 工程、Info.plist、entitlements、PrivacyInfo.xcprivacy 语法通过 |
| Scripts/mock-benchmark.sh | 13 轮，1,358 次哈希匹配。见 [基准](benchmarks/README.md) |
| xcodebuild -list、iOS build、模拟器 test | 本地缺少 macOS/Xcode，1 个 XCUITest 未运行 |
| 真机与对照测试 | 无 S9、签名设备、原始 SD 卡样本或官方 App 对照数据 |

Swift Testing 核心测试覆盖请求互斥与取消、媒体身份、XML、目录、Range、磁盘水位、暂停恢复、隔离失败、SQLite 对账和 1,050 个模拟项目。回环服务覆盖授权、忙、重定向、截断、慢速、断线和错误类型。超过 4 GiB 只测试合成总长与跨界偏移的 206 头，未落盘完整 4 GiB 视频。磁盘不足使用注入数值。

本地未验证 SwiftUI 实际布局、相册原件导出、真实固件握手、设备网络和后台、Mac SSDP、iOS 内存、CPU、包体积、温升及 LUMIX Lab 对比。BLE、自动导入、GENA、加密配对和后台 URLSession 未启用。
