# 结构与运行时约束

| 模块 | 职责 |
|---|---|
| CameraCore | 设备和资源值对象、只读协议、FIFO 租约、导入状态、账本与导出适配接口 |
| PanasonicDriver | 设备描述、一次授权流程、ContentDirectory、SOAP、受限 XML、带会话的 HTTP |
| CameraSimulator | 与真实设备共用驱动合同，内置有限样本，可在没有网络时浏览 |
| TransferCore | 文件写入与校验、限量导入队列、速度采样、暂停和退避 |
| TransferStore | SQLite WAL、事务迁移、媒体和哈希索引、导入收据、重启对账 |
| LumivoApp | SwiftUI、ImageIO、Hotspot、PhotoKit、Files、后台生命周期 |
| LumivoProbe | 开发机 SSDP、诊断、原件比对和基准 |
| Tools/mock-camera | 仅监听 127.0.0.1 的测试服务，不打入 App |

## 串行性与数据边界

真实驱动实例拥有一个 Gate。任务等待期间可以取消，租约持有到 URLSession 完成回调，避免 actor 在 await 让出执行权时发生重叠。控制、授权、缩略图、分页、下载共享租约。CLI 实验双路仅对文件 GET 提供两个名额，排队的控制请求仍独占。App 无实验双路入口。

URLSession 关闭缓存、cookie、凭据存储和蜂窝接入。只接受选择的私网 IPv4 和端口，禁止重定向。设备描述给出控制路径。最多 2 MiB XML、32 层、12,000 个节点，每页最多 500 个条目，禁用外部实体和 DTD。会话字段只在内存中，资源不持久化。目录遍历维护已访问容器和对象位置，续页只在当前会话内有效。数据请求前重取对象所在页，获取新 URL。

## 文件和收据

数据库位于 Application Support/Transfers/history.sqlite。job_items 以任务项 UUID 为主键，job 字段分组，包含设备、媒体作用域、对象、变体、目标、状态、长度、SHA-256 与可恢复的 JSON 快照。import_receipts 在同一 SQLite 事务中更新。导入前落盘 importing，成功提交后写 completed 与系统占位标识。系统相册与数据库无法跨系统原子提交，崩溃时将 importing 改为 importUnknown。

每项在 Transfers/任务UUID 下独立写入 .part 和强校验标识侧文件。进度每秒落盘，UI 每 350 ms 采样，重启优先实际文件长度。强 ETag 和总长齐备才发 Range。匹配 416 必须重新验证本地数据。文件签名、MIME、响应长度及本地哈希用于筛错，只有外部源哈希比对能证明源一致性。按块读写和哈希，同卷 rename。空间按两份预算。小图使用内存成本限制和磁盘最近访问淘汰，传输时仅命中缓存。

五项一批或队尾提交。单个导出事务与下一批网络下载重叠，导出失败递归拆分，拒绝权限不拆分。网络断线、busy 和空间不足暂停，临时服务端错误或请求超时最多三次指数退避并加入随机抖动。探针基准不重试。

## 局限

未实现未经证实的加密配对、GENA、会话保活、模式切换、自动轮询或 BLE。大目录元数据在内存中随加载增长，预览缓存有上限。手动重新连接后需加载相关目录页。已完成导出的 staging 暂不回收，长期使用需留意磁盘空间。尚未验证本地网络下的后台 URLSession，使用前台流和检查点。视频与 RAW 的相册兼容性还取决于机身编码和 iOS。
