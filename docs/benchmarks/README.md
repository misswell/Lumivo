# 模拟基准

[原始报告](mock/) 包含清单、13 份 JSON 和串行场景的 CSV。Linux x86_64、Swift 6.2 Release 和 Python 回环相机。JPEG 是同一测试图的多个对象，RAW 是带模拟头的合成字节流，视频为合成 MP4。没有测试真实 RAW 解码或相册。

| 场景 | 每轮项数 | 轮数 | SHA-256 一致 |
|---|---:|---:|---:|
| JPEG 串行 | 100 | 3 | 300 |
| RAW 合成流 | 50 | 3 | 150 |
| JPEG、RAW、视频混合 | 36 | 3 | 108 |
| 连续串行 | 500 | 1 | 500 |
| JPEG 双路实验 | 100 | 3 | 300 |

共 1,358 项逐条匹配。恢复版回环 JPEG 串行中位数 0.846 MB/s，双路 0.847 MB/s，未达到提升 15% 的门槛。维持串行。Python 服务、重取 SOAP 页、文件落盘和哈希均影响结果。不可用来估算 Wi-Fi 吞吐或对比 LUMIX Lab。

计时从列出所需对象后开始，覆盖重新解析、下载、落盘、哈希、SQLite 收据与逐项检查。MBps 为收到字节数除以秒数再除以 1,000,000。durations、p50、p95 单位为秒。Linux 本次无 URLSessionTaskMetrics，不能据空数组推算网络耗时。基准遇错立即退出，不做自动重试，失败时不要复用旧报告目录。

## 复现和门禁

运行 `Scripts/mock-benchmark.sh bench-data/mock`。脚本仅启动 127.0.0.1，依次执行三组串行、500 项串行和双路实验。使用真实相机前按 [S9 步骤](../protocol/S9.md) 先做单件哈希验证。

清单为 JSON 数组，每项含 id、variant 和 sha256。使用 list 的对象 ID，variant 取 originalJPEG、originalRAW 或 originalVideo，sha256 由 SD 卡原件计算。

```sh
Scripts/benchmark.sh "$ip" manifest.json bench-data/serial
"$probe" benchmark --host "$ip" --manifest stress.json --output bench-data/long --report bench-data/serial/stress.json --concurrency 1
```

只有机主明确同意且三轮串行和压力测试无误后，才可对同一清单单次执行以下命令。探针要求 1.json、2.json、3.json、stress.json 同机型和已知固件，且清单比对成功。压力清单应有 500 项或持续至少 30 分钟。

```sh
"$probe" benchmark --host "$ip" --manifest manifest.json --output bench-data/pair1 --report bench-data/pair1.json --concurrency 2 --allow-experimental-concurrency --serial-evidence bench-data/serial
```

出现 busy、超时、断线或校验错误立即停止。不自动升级并发。真实设备固定固件、手机、频段、距离、温度和文件清单，交替运行官方应用、Mac 和 iPhone。补测大视频、千张浏览及锁屏、断线、存储不足。记录首屏、首件完成、纯网络与端到端耗时、失败重试、峰值 RSS、CPU、磁盘和机身状态。
