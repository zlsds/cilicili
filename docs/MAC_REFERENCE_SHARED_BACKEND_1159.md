# Mac 1158 参考后端完全迁移：1159 独立分支验收约定

本分支为本地独立开发分支，不是已发布 1159。参考基线固定为三端实装 `2.2.3 (1158)` production `ce69f2e47313e6647e9c1542a9bf95bffa2a651a`；测试基线 `60ef22ddb653574dcaf1fc7e313aa13d2fb36a62`。本次只创建分支和验收说明，没有启动新行为。原稳定版本、尚未完成验证的 mobile raw/retained 实验、历史数据与发版配置彼此独立。

## 目标与边界

- 以**真实 Mac 1158 生产调用链**为准，不以名称类似、共有工具函数或测试模拟器代理作为迁移完成证据。现有 `DesktopCatalog` 的入口/详情、ready/pending owner、WBI/raw 并行 claim、选流与恢复、`Desktop` 的 relay/audio/video admission、原生提交/owner 取消，逐段移植到可复用的后端执行器，再由 Mac 与 iPhone/iPad 真实生产入口调用相同编排。每次合入列出被删除的重复决策、两个 actual callsite、保留的 adapter 和明确未完成环节。
- 取流、选流、重试、音视频计划、预加载采用、身份校验、缓存生存期、提交授权、恢复与取消均由共享后端决定。前端只有平台窗口/视图、系统音频会话、渲染表面、native MPV/AVPlayer 桥、文件/系统目录和资源通知等 OS 适配；不另写平台策略。共用默认预算/路径；确需资源参数差异时显式命名、默认一致、独立验证，不把更改隐藏在 adapter。
- 不能牺牲账号、精确 BVID/CID/page、请求质量、编码/HDR、既有音轨与用户选项、签名 URL、MCDN 策略、风险拒绝、网络 epoch、历史续播、权限、取消或保底播放来追求首帧。不得生成签名 URL、跨账号缓存或令不同 owner 的晚结果覆盖当前动作。
- 原冻结 1158 是可回退基准。后续实验须另行审核并真实 runtime 证明，未通过的 mobile raw/retained 不能被当作参考已经实现。

## 验收矩阵（每项必须有两个实际平台适配入口）

| 场景 | 同一后端行为与不变量 | 证据 |
|---|---|---|
| 冷搜：无预加载、未知 CID | 同一个确认需求 owner，从真实 `/view` authoritative CID 后开始正常取流；不得偷偷预注入 CID | 同一 fixed sample、signed-in account class、网络 generation、实际请求数量与阶段 |
| 冷搜：已知 CID | 同路径/同预算/同 spec；只有经过授权的 exact part 才可进入提前 raw WBI | 真实 owner proof、HTTP transaction、cache publication 与 qualified drawable |
| Ready 命中 | 同一 exact scope/TTL/quality/CID receipt，完整避免重复请求；ready hit 不续新 TTL | 真实 ready receipt adoption、实际 lower API count、scope swap 失效 |
| Pending 命中 | 同一 owner 借用/晋升与绝对等待截止时刻；不取消其他合法消费者；超时才允许合规回退 | 手控等待门、ready/pending/claim结果、独立 request count、取消与超时 |
| Supersede / 前后台 / 退页 | 精确逻辑 owner 独立退役，旧请求不得发布、提交、回退、抢夺表面或音轨；新 owner 正常前进 | 真正 adapter 取消与下一个 owner；account/network/quality ABA |
| Raw WBI+`/view` | 已有显式 CID provisional raw handle 私有、单一真实 transport owner；验证后一次消费，scope/deny/risk 取消并 drain | actual HTTP before view、old body never publishes、quality 或 scope change、同 key 非缓存重试 |
| 音视频准备与提交 | 同一实际共享事件状态机、同一绝对 deadline、精确 signed anchor、音轨完整/范围 proof、带 owner 的提交 grant；未验证头不能冒充首包 | 真实 gated producer、video-first/audio-first、慢 audio scope loss、constructor failure、late local anchor loss |
| 精确音轨恢复与视频保留 | 原 grant/live owner、当前选项、有效 raw signature、同 video rendition/relay scope；只有真实 exhaustion 才允许兼容音轨，原 video proof 可保留必须证明，无权限时正常 rebuild | 同一 native engine and relay ownership、实际第二轮 producer/取消、pause/seek/resume/PiP，分别测试可保留与不可保留 |
| 取流前置和预热 | 先建立完全无预热的同输入基线；再一个共享模块/参数加回缓存、按压/候选/媒体 prewarm，不先改最终选流口径 | DEBUG 专用测试入口、已知/未知 CID 分组、同样点击与预热窗口、hit/owner/网络 evidence |

首帧计时统一 tap→API-ready→prepare→native loadfile→audio ready→raw frame→qualified drawable。阶段可重叠时报告单样本时间窗，不相加；报告样本数、P50/P90/P95、失败、缓存命中、实际选流规格与网络类别。不能把固定 Mac24 与不同 iPhone 样本、guest 与 signed-in、不同 quality/codec/HDR/audio、native raw 与真实 qualified drawable 混作性能结论。每一步通过 source 双端实际调用、确定性 XCTest、同版本实机 matched cohort 再声称统一；可重叠优化需独立对照。前端和系统适配的不可消除延迟只单列解释，不用总时间相近代替共享代码证据。

## 安全交付

- 所有开发、测试、编译在新分支；生产与测试源码逐文件相同，仅测试/文档差异。先独立审查每个真实执行器迁移，再合并并运行真实 Mac default/native 与 iOS 门禁（包括旧基线失败；不得抹消）。目前已知 7 个旧 UI/standby 断言见 `DEVELOPMENT_STATUS.md`，后续独立验证。
- 当前只准备分支，未提升构建号，未改前端/后端行为，未构建，未安装、未推送。后续版本及实机验证需独立授权安排。


## 1166 前的保留优化与验收边界

- AV 备用音视频包预热暂不恢复：R12 的 scoped range 禁止将非当前 owner 的媒体数据写入旧 hot/disk/alias 缓存；现有 HLS rendition 全局缓存键也缺少精确当前 owner/strong validator。禁止先等待 1.15 秒后丢弃已取包。正常显式或手动 AV 切换继续走共享 Catalog 已确认计划与实际 native HLS bootstrap，不额外取流或等待。后续需要同一保留 lease 的 exact 范围/validator/representation 证明，并用真实读测试证明二次消费确实复用，旧 owner 不能发布。
- Mac demux 管理策略已共享源码但暂保持原 native 默认 resource profile：1165 A/B 因独立 Screen Sharing 进程争夺前台，在 A 完成 5 个真实样本后安全终止，B 未执行；不能证明相同 iOS profile 的 Mac 性能或离线缓冲无回归。A 实际 native 值为 max150 MiB/back50 MiB/cache auto，cache-secs 3,600,000，hysteresis 0。后续完整同设置 A/B 和可控弱网/长断流验证前不强制切换。
- 以上均为单独优化验收项，不是已完成实机性能提升或正常发布声明。
