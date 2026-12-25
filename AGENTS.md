# Lumivo 工程约束

* iOS 18 起，Swift 6 严格并发，平台依赖仅放在 LumivoApp。核心修改执行 swift test --package-path Packages/LumivoCore。交付前执行 Scripts/build.sh 与 Scripts/test.sh，记录实际跳过原因。
* 不修改相机文件或设置，不拍摄，不停止录制，不写入相机。不穷举授权，不上传照片、密码、会话、标识符或完整请求 URL。禁止把模拟结果用于机型背书。
* 请求经同一 Gate。App 全局单请求。实验并发仅限显式授权的 CLI，未验证固件保持串行。失败立刻停止并发。不得把预览、缩略图当作原件。
* 未完成文件、用户导出和相册内容不得自动删除。相册事务不确定时进入 importUnknown，必须由用户核对。
* 真机原件逐一与 SD 卡 SHA-256 一致才可宣称相应能力。后台、BLE、并发、机型和固件分别取证。没有证据维持 unverified。未经要求不发布、不推送。
