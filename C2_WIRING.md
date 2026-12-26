# C2 接线契约

先合包 1 和任务 B，再由唯一集成人接下面三个文件。方法名来自 `3b523c43`。合流后按职责找同一位置。C2 交付的两个共享 Swift 文件已登记 symlink，现有 Mac 调用点需要本轮接入。

## Catalog.swift

1. **`startupKey(_:auth:)` 和 `StartupWarmKey`**
   用 `SharedPlaybackStartupPolicy.Scope` 记录两份凭据的 MID、版本和登录状态。`/view` 取包 1 的 `.main`，WBI nav 和 PlayURL 取 `.playback`。角色绑定、guest 或账号配置变化时递增 `accountGeneration`。网络字段取同一次 `PlaybackCDNRouteHealthScope.current()`。把实际查询的画质、codec 策略、源协议、手动 CDN、备用音轨、硬解和蜂窝兼容写入 scope。复用包 1 的完整凭据快照比较，每次发请求和提交结果时都核对两份快照。键和诊断只带身份字段。
2. **`prewarmStartup(_:)` 和 `fetchStartupData(_:selectedCID:auth:key:)`**
   保留当前预热环境门禁。只有 `/view` 已确定 `bvid + cid + page` 后，才用 `SharedPlaybackStartupPolicy.Key(media:scope:)` 登记 PlayURL。CID 未知时可以用包 1 的详情预取。详情回来后再次检查原预热 owner 与双凭据，再开始 PlayURL。为每次 PlayURL 工作新建 `Pending(key:ownerID:beganAt:)`。任务完成时在 Catalog actor 内用 `pending.promote(current:expected:expiresAt:now:)` 核对仍在途的 owner 和重算的键，原子发布 raw payload 和回执。expiry 沿用 `PlayURLMediaExpiration.expirationDate` 与 `StartupSpeculationPolicy.readyTTL`。每次替换清掉前一个待领取值，失败或取消只清理自己的 owner。
3. **`stream(_:selectedCID:expectedAuth:startupTapIntent:)` 中原有 `reserved = startupWarm` 段**
   先从显式 CID 或本次已验证的详情确定分 P。首 P 归一化为 `nil`。已有结果用 `receipt.canReopen(current:expected:now:)`，在途任务用 `pending.join(current:expected:now:)` 领取 `JoinReceipt`。在 await 前将命中的任务保留给当前需求，UI hover 清理只取消未领用任务。将该保留项继续放在可查的 owner 表里，直到发布结果或被作用域切换撤销。await 后重算 scope 和 CID，在同一 actor turn 内读取结果及当前回执，并调用原 `JoinReceipt.canClaim(_:current:expected:now:)`。随后用现有 `MacDeclaredPlaybackPlan.resolve` 选流。任何校验失败都走现有 cold 分支，预热选不出流时保留现有一次 cold fallback。继续用真实 `completedAt` 记录 ready/joined。iOS 的普通 CID 证明页码别名只在 `StartupPlayURLLookupIdentity.allowsLookup` 的兼容调用中使用。
4. **`wbi(_:purpose:)` 和 `fetchStartupData` 里的 `/x/player/wbi/playurl` 调用**
   继续用 `WBISigner.isKeyFresh`、`WBISigner.sign`、`BiliSharedPlayURLQuery.base` 和同一 HTTP transport。按已验证的 playback credential epoch 管 WBI keys、共享在途 nav 刷新和冷却时间。对该签名请求的一次重试，用 `SharedWBIRefreshPolicy.isRiskControlError` 判断，再用 `SharedWBIRefreshPolicy.canRefresh` 检查 epoch 和 5 秒冷却。在启动新 nav 前登记 cooldown；同域已有刷新则等它。刷新结束、签名发送和写 key 前都复验原 owner。在同一播放请求链里只允许一次这样的重试，继续使用原账号、CID 和请求参数。HTTP 退避交给当前 transport。
5. **给 Desktop 的强制刷新入口**
   在 `stream` 末尾加默认 `false` 的 `forcePlayURLRefresh`，或接任务 B 已有的同义入口。为 `true` 时复用安全的详情元数据，带当前 `selectedCID` 重新执行 PlayURL，跳过预热结果与旧 PlayURL 缓存。既有 HTTP 退避、签名和选流照常执行。回传计划时携带本次双凭据、媒体和网络 scope，供 `isCurrent(_ plan:)` 复验。

## Desktop.swift

- **`WindowState.open(_:preferredCID:resume:userTap:)`、`openFile()`、`play(_:generation:)`**
  WindowState 持有 `SharedPlaybackGenerations(ownerID:)`，ID 在窗口生命周期内固定。继续用现有窗口 `generation` 处理详情和页面生命周期。普通打开调用 `begin(.coldStart)`。确认历史记录仍属当前 CID 且位置有效后，原生启动使用 `begin(.resume(at:))`。如果位置在流请求回来后才确定，先以窗口 `generation` 加目录 scope 校验流结果，再在启动 native 前取唯一的 load token。把 load token 与每次 native attempt UUID 一起传给 `launchNativeEngine`，`.loaded` 时调用 `mediaLoaded(_:)`。所有拷回 UI 的位置和 cache 值按采样 token 校验。
- **`launchNativeEngine` 的 `.failed`、`startNativeIfReady()` 和 `attachNativeSurface(_:)`**
  先检查 attempt 和 scope，沿用 `MacMPVRecoveryPolicy.recoveryDecision`。对于首帧前的未分类打开失败，保留 `allowsSameRepresentationRouteRetry`、`canReuseDeclaredRouteForContext`、`SameRepresentationRouteRetryBudget` 和 `selectSameRepresentationAlternate`。只有选出同一表示的合规声明线路时才花 route 预算，并用 `begin(.routeRevalidation(resumeAt:))` 启新 handle。保留当下 position、pause 和 rate。移去这条分支里的 `recoveryAttemptCount += 1`，PlayURL 次数只在批准发新请求时扣。仅换 surface、沿旧有效计划重新打开 native handle 时也使用 `.routeRevalidation`。
- **`.failed` 中换线未启动后的 PlayURL 路径**
  如果决策是 `.reloadPlayURL`，或 iOS 同表示分支因旧 scope 失效而需要重取，按当前有效 scope 调 `SharedPlaybackRefreshPolicy.canStartPlayURLRefresh`。传入本次视频和 CID 的次数、在途状态、当前打开上下文、网络可用性和同域 HTTP 退避 deadline。旧 plan 有效性用于能否重用 URL。刷新前另核对当前打开上下文和新请求快照。批准后同步占位并扣一次，`begin(.reload(resumeAt:))`，按上节强制刷新入口拉取同一 CID。await 后校验 reload token、窗口 generation、CID 和双凭据，再装新 plan。完成回调只清自己的占位。连续失败最多两次，手动切媒体/分 P 时再重置。原 `.audioExhausted` 分支继续走 503 V4.1 的音频恢复。
- **`.qualifiedVideoAdvancing` 和 `.failed` 的主动 CDN 提示**
  首次已确认展示后，用 `canProbeAfterFirstFrame` 检查自动模式、当前 plan 授权的真实媒体 URL、提示状态及是否到期。失败只在现有决策给出 `shouldRefreshCDN` 时尝试 `canStartCDNPressureProbe`；两处都用 `canStartCDNProbe` 核对在途工作。保持 iOS 的 10 分钟 pressure 门禁。probe 提交要复验原 scope 和 lease。提示由实际探测结果更新。
- **`seek(_:)`、`seekAbsolute(_:)`、`readControls()`、`closePlayback(preservingStartupWarmFor:)`**
  保留 delta 限制和 absolute clamp，把提交改为 `begin(.seek(.relative(...)))` 或 `.seek(.absolute(...))`，发送 typed token 后清掉已显示的缓存观测。控制轮询发出时捕获 `cacheToken` 与 native attempt。回调先确认还是同一轮请求，再清它自己的 `controlsPending`；写位置和 cache 前再调用 `acceptsCache`。关闭、切媒体或权限失效调用 `invalidate()`。关闭时的最终历史快照继续用关闭前的 history key、CID 和 playbackID；seek 未结算时保留该记录最近的有效进度。

## MacMPVBackend.swift

1. **`start`、`stop` 和 `destroy`**
   在已有 serial queue 上保存 native attempt 与 load token，回传提交时捕获的 attempt。清理 handle 时清掉 native seek/controls 请求的关联。WindowState 负责共享状态机，native queue 只保留归属信息。
2. **`command(_ args:)` 的 seek 分支与 `drain()`**
   加一个 typed seek 提交入口，仍执行现有 seek 的 backup probe lease 清理。将命令成功或失败回传给 `seekSubmitted(_:succeeded:)`。原生一次只执行一条 seek，后续输入可合并为最新等待项。为每条已提交命令保留其 token，只有确认属于它的 `MPV_EVENT_SEEK` 和随后的 `MPV_EVENT_PLAYBACK_RESTART` 才调用 `seekStarted(_:)` 与 `seekRestarted(_:)`。先处理提交结果，再交付这对事件。若旧命令还在排空，仍回传旧 token；共享状态会丢弃。原生无法关联事件时保留 pending，等待可靠的同次重启信号或重建 handle。原有泛用 `.restart` 继续用于播放/音频门控，seek 结算有独立事件。
3. **`readControls(expected:callback:)` 和可能新增的 demuxer cache 回调**
   请求与结果原样携带 `CacheToken`。在 queue 回读前检查 handle attempt；位置和缓存的最终写入由发起端按 `acceptsCache(_:)` 再确认。cache 局部失效用 `invalidateCache(for:)`，媒体替换由 load token 切代。保持 503 V4.1 的 command reply、延迟打开、abort 与音频期限路径。

## 复验

- 在目录层覆盖普通 cold、同 CID ready/joined、分 P 跳转、双凭据切换、网络和手动 CDN 切换。检查原 owner 完成之后无旧 payload 写入。
- 在原生回调层回放两次快速 seek，插入旧 `SEEK`、`PLAYBACK_RESTART` 和 controls 回执。再回放 resume、同表示换线和 reload，核对位置、暂停意图和预算。确认同表示重试没有请求新 PlayURL，第三次 PlayURL 刷新被拒绝。
- 对照 iOS 跑 `SharedPlaybackCoreTests` 的纯策略测试和 provenance。完成 Mac 真实播放与 iOS 构建/设备验收后，再更新同源状态。
