# 实盘交易差距分析、职责边界与改造路线图

> 结合 `~/src/quant` 下的策略与工程调研（`docs/research/00~06` 主观+量化执行体系、`intraday-research/` Studies 00–19 中金所股指与国债微观结构实证、`INFRASTRUCTURE_IMPROVEMENT_PROPOSAL.md` 及多轮外部代码审计），对 `ctp.luajit` 直接用于实盘交易时的现存问题、模块边界与逐项改造方案进行梳理。

---

## 0. 代码基线说明

`~/src/quant` 冻结清单引用的提交为 `625ae0f`。在此之上，当前 `ctp.luajit` 本地工作区已有一批尚未提交的实盘增强改动（离线测试全绿）：

- **报单参数扩展**（`lua/ctp/init.lua`）：`Trader:order_insert` 支持第 5 参数 `opts`（`tif = "GFD" | "IOC" | "FAK" | "FOK"`、`exchange_id`、`hedge_flag`、`min_volume`），并拆出零 FFI 依赖的 `lua/ctp/constants.lua`。
- **封板空盘口保护**（`lua/ctp/order_rules.lua`）：`aggressive_price` 在对手盘一档无效（`0` 或 `DBL_MAX`）时默认返回 `nil, "no_opponent_quote"`，仅在显式开启 `allow_last_fallback = true` 时回退 `LastPrice`。
- **订单簿补录与跨日防重**（`lua/ctp/order_book.lua`）：`make_trade_key` 支持纳入 `trading_day`，新增 `book:hydrate_from_query(orders, trades)` 静默补录接口。
- **交易模板流式接口与对账门禁**（`lua/ctp/templates/trader.lua`）：新增非阻塞 `S.submit`、流式回调 `S.on_order / S.on_trade / S.on_state / S.on_reconcile`、登录/重连串行四联查门禁（`reconcile = true`）以及 `S.query_instrument_commission_rate`。
- **行情模板盘口缓存与健康检查**（`lua/ctp/templates/collector.lua`）：新增按合约原地复用的一档盘口表 `S.get_quote / S.get_books` 及 `S.check_health / S.on_health_alert`。
- **C 层线程同步与退出顺序**（`src/trader.c`、`src/ctpc.cpp`）：`password` 读写加互斥锁，`state` 原子读写，`Release()` 前先 `RegisterSpi(NULL)`。

下文列出的所有问题，均是在**包含上述工作区改动之后**仍需解决的实盘差距（含新改动自身引入的边界缺陷）。

---

## 1. 职责边界划分准则

为了避免把策略假设塞进底层网关、同时避免上层每个策略重复踩 CTP 协议坑，两层按以下准则严格切分：

- **`ctp.luajit`（本项目：CTP 协议网关与确定性原语层，专面向 `service.lua` 宿主）**
  - 职责：**对 CTP 协议忠实、连接高可用、单连接/单订单生命周期自洽、不在网关层内置具体业务账本与策略假设。**
  - 管辖范围：多前置连接与假死重连、穿透式认证、SDK 客户端与柜台双层流控退避、重连物理报单锁（`trading_locked`）、私有流重放隔离、全量 SPI 回调生成、单订单状态机（含断线撤单补偿）、原始行情清洗纯函数（`tick_rules`）、报单/开平规则纯函数（`order_rules`）、按合约报撤单事实计数、以及可选的零拷贝原始行情落盘（`.ybt` 录制）。
- **实盘交易策略与执行项目（`sibyl.luajit` + 实盘宿主工程）**
  - 职责：**投资组合会计、跨市场多源时钟归并、目标仓位执行算法、账户级事前风控预算、持久化崩溃恢复与多方结算对账。**
  - 管辖范围：中金所 LIFO 平今费账本与子策略分账、`CANCEL_FIRST` 冲突撤单锁、分片拆单与 0.5s 逐帧止损解耦、期货+证券 ETF 双源因果水位门控、最坏敞口保证金与永久锁存 `safe_mode`、WAL+原子快照恢复、四方结算对账（含经纪商日终结算价对账）、换月编排（如 `DTE=1 14:15`）及主观/量化 `Regime Directive` 状态交接。

---

## 2. 本项目（`ctp.luajit`）待解决问题清单

按重要度与依赖顺序排列，逐项讨论确认方案后再编码。

| 编号 | 级别 | 主题 | 涉及文件 | 当前状态 |
|---|---|---|---|---|
| **#1** | **P0** | 查询队列双层流控（`-2/-3` 与 `ErrorID 90`）、单调队头超时与重连报单锁解耦 | `lua/ctp/templates/trader.lua`、`lua/ctp/order_book.lua`、`src/macros.h` | ✅ 已定稿实施 |
| **#2** | **P0** | 不订阅公有流、私有流固定 `THOST_TERT_RESUME` 与 `S.on_order` 终态幂等去重 | `src/ctpc.cpp`、`lua/ctp/templates/trader.lua` | ✅ 已定稿实施 |
| **#3** | **P0** | 断线期间超时撤单耗尽重试导致的“幽灵在途挂单”重连精准自动补撤 | `lua/ctp/order_book.lua`、`lua/ctp/templates/trader.lua` | ✅ 已定稿实施 |
| **#5** | **P1** | `UserID` 长度对齐、`CTP_ACCOUNTS_FILE` 环境变量与 `ErrorID 4040` 握手模式快速诊断 | `src/ctpc.h`、`lua/ctp/init.lua`、`lua/ctp/accounts.lua`、`lua/ctp/templates/{trader,collector}.lua` | ✅ 已定稿实施 |
| **#6** | **P1** | 回报侧代码自动生成（扩展 `tools/gen.lua` 自动生成私有流/会话流/查询全量 SPI 回调转发） | `tools/gen.lua`、`src/CustomTradeSpi.h/.cpp` | 待讨论 |
| **#7** | **P1** | 核心行情清洗模块 `ctp.tick_rules` 提炼 + `order_book` 按合约报撤单/FAK 撤单事实计数器 | `lua/ctp/tick_rules.lua`、`lua/ctp/templates/collector.lua`、`lua/ctp/order_book.lua` | 待讨论 |
| **#8** | **P2** | 热路径紧凑 FFI Tick / 原生 `.ybt` 盘中旁路录制器、`uv_async_t` 停机安全与 `S.place` 并发互斥锁 | `lua/ctp/init.lua`、`src/md.c`、`src/trader.c`、`lua/ctp/templates/trader.lua` | 待讨论 |
| **#4** | **P0** | 多前置地址容灾注册（`front_addrs`）、行情假死主动重连与重订阅失败重试 | `src/ctpc.h`、`src/ctpc.cpp`、`lua/ctp/init.lua`、`lua/ctp/templates/collector.lua` | 暂缓（队尾待处理） |

### 各条目核心问题摘要

#### #1 查询队列流控、重连对账死锁与单调定时器（P0）
1. **50ms 间隔撞上真实 CTP 客户端 1s 限流**：`QUERY_INTERVAL_NS = 50ms`，而官方 `libthosttraderapi_se` 客户端对 `ReqQry*` 限制约 1 次/秒，超限同步返回 `-3`（`CTPC_E_RATE`）或 `-2`（`CTPC_E_PENDING`）。当前 `query:process()` 对 `rc < 0` 直接 `finish(q, err)` 报错终止，导致 `run_reconciliation()` 四联查在第二笔 `QryInvestorPosition` 必败；同时 `src/macros.h` 对每次 `-3` 都会打 `WARN` 日志并消耗一个 `req_id`。
2. **重连对账的队头死锁（Head-of-Line Deadlock）**：断线时 `query:abort_inflight` 只中止已发出的队头 `q1`，未发出的普通查询 `q2`（`reconcile = false`）留在队头；重连进入 `reconciling` 后，`run_reconciliation()` 调用 `request_async(..., { reconcile = true })` 将四联查排在 `q2` **后面**，而 `query:process()` 只检查队头 `q2`，因 `status.state == "reconciling"` 且 `q2.reconcile == false` 直接 `return`，导致四联查永远发不出去直至双双超时锁死在 `reconcile_failed`。
3. **非单调墙钟定时器与排队超时预算冲突**：单笔查询超时使用 `scheduler:at(os.time() + 10, ...)`（依赖系统墙钟、1 秒粗粒度、提前完成无法取消句柄）；且在 1 次/秒限流下，入队即开始倒计时的 10 秒总超时与 `max_length = 100` 矛盾，也使 `S.start({ timeout = 10000, reconcile = true })` 的默认启动超时偏紧；重连时若四联查偶然超时进入 `reconcile_failed`，缺乏可控的重试/恢复出口。
4. **`slice(rst, "field")` 空包稀疏表细节**：多包回包末尾若出现 `field == nil, is_last = true`，直接按索引赋值可能产生边界歧义，改为仅收集非空 `field` 更稳妥。

#### #2 公有流广播噪音、私有流 `THOST_TERT_RESTART` 重连重放风暴与终态钩子重复触发（P0）
- `src/ctpc.cpp` 同时订阅了 `PublicTopic(THOST_TERT_RESTART)` 与 `PrivateTopic(THOST_TERT_RESTART)`：公有流会在每次登录及早晚盘节拍切换时推送全市场上万个期权/期货合约的 `OnRtnInstrumentStatus` 广播，纯属无用带宽与队列噪音；私有流使用 `RESTART` 则导致盘中每次瞬断重连都从 `Seq = 0` 全量重放当日全部历史委托与成交。
- `templates/trader.lua` 对同一笔终态订单在柜台拒单双推（`OnRspOrderInsert` + `OnErrRtnOrderInsert`）、先推满成交再到 `OnRtnOrder(AllTraded)`、或首次启动 `Seq = 0` 重放与 `QryOrder` 交错时，会重复触发终态 `S.on_order`。

#### #3 断线期间超时撤单耗尽重试导致的“幽灵在途单”（P0）
- `order_book.lua` 中带 `timeout` 的挂单若在断线（>3 秒）期间触发超时撤单，3 次瞬态重试与 `cancel_grace` 均在断线态耗尽，订单进入 `state = "cancel_timeout"`、`settled = true`，但 `cancel_sent` 始终为 `false`。
- 随后 CTP 重连并执行 `hydrate_from_query` 时，状态机未对“曾请求撤单但从未成功送达柜台、且柜台仍处于排队态”的订单补发 `send_cancel`，导致真实挂单全天滞留交易所。

#### #4 多前置容灾、行情假死重连与重订阅重试（P0）
- `ctp_md_t` / `ctp_trader_t` 仅支持单一 `front_addr`，不支持注册电信/联通多前置列表（多次调用 `RegisterFront`）。
- 行情侧遇到“TCP 不断但无数据推送”的假死连接时，`collector` 仅能触发 `feed_stall` 告警，缺少主动断线重连入口；且 `resubscribe()` 分批发送时若某批返回非 0，会静默漏订后续合约而不重试。

#### #5 穿透式监管字段、采集自检与生产/测评模式诊断（P1）
- `CustomTradeSpi::reqAuthenticate` 与 `reqUserLogin` 未支持配置 `UserProductInfo`、`AuthInfo` 等实盘柜台常校验的字段。
- Linux 下非特权运行或缺少 `dmidecode` / `lshw` 时采集硬件信息不完整缺少自检提示；CTP 6.7.13+ 连测评/SimNow 前置忘记设置 `production = false` 时缺少直白提示。

#### #6 回报侧 SPI 代码生成（P1）
- `CustomTradeSpi` 目前仅手写宏转发 18 个回调，缺少 `OnRtnTradingNotice`、`OnRspQrySettlementInfo` 等私有流/会话流/查询回调（注：由于 #2 已架构性移除 `PublicTopic` 订阅，`OnRtnInstrumentStatus` / `OnRtnBulletin` 等公有流广播不再下发）。应扩展 `tools/gen.lua` 从 `ThostFtdcTraderApi.h` 自动生成回报转发代码，消除手工维护 `CUSTOM_ON` 漏绑回调的隐患。

#### #7 `ctp.tick_rules` 提炼与报撤单/FAK 事实计数器（P1）
- `collector.lua` 的 `quotes / books` 直接缓存未经清洗的 `DBL_MAX` 空价与盘中重订阅补发的陈旧快照；应将 `examples/watcher/tick_rules.lua` 提炼为正式模块 `ctp.tick_rules`。
- 2026-06-01 起中金所将 `FAK/FOK (IOC)` 撤单纳入频繁报撤单（500 次/日）与自成交监管统计；`ctp.order_book` 应按合约统计当日报单数、撤单数（含 IOC 未成/部成自动撤单）等纯事实指标供上层风控查询。

#### #8 高频热路径、`.ybt` 旁路录制、`uv_async_t` 生命周期与 `S.place` 互斥（P2）
- 每笔 Tick 经 `calloc/free` + 44 字段 Lua 表分配在全市场订阅开盘高峰期存在 GC 压力；可在 FFI 边界提供紧凑结构读取或原生 `.ybt` 盘中旁路录制器（服务每日盘后 `yabt` 同源零误差回放）。
- `stop()` 时应安全解绑 `async` 指针防止外部先关闭 `uv_async_t` 引发后台线程悬垂写；`S.place / S.nuke` 应支持串行互斥锁防止手工多协程并发读到同一旧持仓。

---

## 3. 实盘策略与执行项目负责的边界与协同契约

以下问题高度依赖具体策略组合、跨市场数据源与账户资金制度，**不应写入 `ctp.luajit`**，而应在实盘策略宿主项目中实现，并通过清晰接口与 `ctp.luajit` 结合：

| 领域 | 实盘策略与执行项目实现内容 | `ctp.luajit` 提供的底层支撑契约 |
|---|---|---|
| **中金所 LIFO 会计与子策略分账** | 维护 `yd_long/td_long/yd_short/td_short` 与真实 LIFO 平今/平昨成本账本；执行底仓同日禁二次波段、换月日禁做 MR 联锁；多策略共账户虚拟子仓位拆分 | `order_rules.close_plan` 按交易所规则输出合法开平字节（CFFEX `'1'`，SHFE/INE `'3'/'4'`）；`query_instrument_commission_rate` 提供柜台费率核验 |
| **目标仓位状态机与拆单算法** | `CANCEL_FIRST`（冲突在途单未达终态前严禁反向发单）；分片拆单（Slicing）与 0.5s 逐帧止损/封板保护解耦；`TL <= 0.5 tick` 实时滑点熔断；`Trade Manager` 保本/分批止盈/移动止损 | 非阻塞 `Trader:order_insert(..., { tif = "IOC"\|"GFD", exchange_id = ... })` / `S.submit`；`order_book` 幂等终态与精确 `volume_traded` 回报 |
| **跨市场多源行情归并** | 接入证券端 ETF 实时行情（`511090.SH`、12 只宽基/行业 ETF），与 CTP 期货行情统一事件时钟；执行 `recv_ts <= decision_ts` 水位、15m 陈旧度及同品种 4 合约 RVOL 乱序/量回退防护 | `ctp.tick_rules` 清洗后的标准化期货 L1 盘口、单调接收时间戳 `recv_ts`、`ticks_dropped` 与 `feed_stall` 健康信号 |
| **账户级事前风控（RMS）** | `(实际持仓 ∪ 在途单 ∪ 候选单)` 最坏敞口保证金与跨月限仓核算（平仓未成不提前释放保证金）；基于撤单计数器的 400/500 次硬刹车与防自成交检查；永久锁存 `safe_mode_latched` | 底层 `query_only` 物理只读熔断开关、非 `ready` 态硬拒单、`order_book` 按合约实时报撤单/IOC 撤单计数 |
| **崩溃恢复与四方结算对账** | 校验和 + `tmp -> fsync -> rename` 原子快照与 WAL（持久化 `cash_leg`、累计费、订单序号、暖机窗口、换月天数）；上层策略 `service` 在收到就绪会话后按需查资金/持仓/委托/成交，执行本地 A / 重算 B / CTP 快照 C / 经纪商结算单 D 四方对账，通过后调 `unlock_trading(session_id)` | 登录/重连自动锁单（`lock_on_connect` + `trading_locked` 仅拦发新单，查询与撤单永不阻塞），`query_order/query_trade` 自动补录 `order_book`，带 `session_id` 校验的 `unlock_trading` |
| **换月编排与主观/量化交接** | `DTE=1 14:15` 双腿移仓前置校验与异常腿兜底；主观 `Regime Directive` 状态切换持仓交接协议（继承放宽/只管存量/先平后等/紧急强平） | 多合约同时订阅与并发非阻塞报撤单通道 |

---

## 4. 逐项改造方案记录

### #1 查询队列双层流控、单调队头超时与重连报单锁解耦（已定稿）

1. **官方 SDK 二进制流控机制核实（反汇编 `thosttraderapi_se` 6.7.10 / 6.7.13）**：
   - 所有 `ReqQry*` 经 `RequestToQueryFlow()` 调用 `CThostFtdcUserSubscriber::AddOneToFlow()`（`TSS_QUERY`, `topic = 4`）：
     - 构造初值：`m_nMaxUnfinished = 1`（同一时刻仅允许 1 笔未收到 `bIsLast` 的在途查询，否则返 `-2`；30 秒自动过期）、`m_nQueryFreq = 1`（每秒最多 1 次，否则返 `-3`）；
     - 登录动态覆盖：`OnRspUserLogin` 会读取前置下发的内部 FTD 字段 `CFTDQueryFreqField` 动态调用 `SetQueryFreq` 覆盖 `m_nQueryFreq`（标准柜台为 `1`，高配席位或模拟前置可 `> 1`）；
     - 自然整秒分桶：`AddOneToFlow()` 使用 `time(NULL)`（整秒 `time_t`）而非 1000ms 滑动窗口判断 `now != m_lastSecond`。
   - 交易流 `TSS_DIALOG`（`topic = 1`，报单/撤单）独立计流控（`MaxUnfinished = 50`、`MaxFreq = 100/s`），不与查询流抢配额。
2. **明确架构前提**：本项目仅面向 `service.lua` 宿主，无需将查询队列抽成跨框架 Sans-I/O 模块，一切保持最小复杂度收敛在 `ctp.templates.trader` 内。
3. **最终改造方案**：
   - **查询队列双层流控重试**：
     - 保留单一 FIFO `query` 队列与 `50ms` 基础发送间隔（不浪费 `QueryFreq > 1` 席位或跨整秒边界吞吐）；
     - 同步返回 `-3`（`CTPC_E_RATE`）：按 `uv.gettimeofday()` 计算距下一自然整秒的剩余毫秒数（`1000 - floor(usec/1000) + 10ms`，钳制在 `[50ms, 1010ms]`）精确定时重试；
     - 同步返回 `-2`（`CTPC_E_PENDING`）或异步收到 `ErrorID = 90`：清空半截缓存并在 `50ms` 后重试；其他负错误码（`-1` 网络、`-100` 未启动等）立即返回错误；
     - `src/macros.h` 将 `-2 / -3` 从 `log_warn` 降为 `log_debug`，消除正常流控探测的告警噪音；`slice` 仅收集非空 `field`。
   - **单调可取消定时器与两段超时解耦**：
     - 移除 `require "service.scheduler"` 及 `os.time() + 10` 墙钟超时，统一改用 `service.set_timeout` 并在 `query:finish()` 时立即 `stop() + close()`；
     - `10s` 执行超时（`QUERY_TIMEOUT_MS`）在请求**排至队头首次进入就绪发送周期**时才起算，避免批量排队查询未发先超时；排队等待期（含断线挂起等待）另配 `60s` 兜底超时（`QUERY_QUEUE_TIMEOUT_MS`）。
   - **连接状态与报单门禁彻底解耦（移除内置异步四联查状态机）**：
     - 删除 `trader.lua` 内置的 `request_async`、`run_reconciliation`、`reconciling / reconcile_failed`、`reconcile_gen`、`S.on_reconcile / S.reconcile / S.set_reconcile`；
     - `status.state` 回归纯粹 4 态（`stopped | starting | ready | disconnected`），结算确认后即 `ready`，确保**只要在线，查询（`S.query_*`）和撤单（`S.cancel`）永远畅通无死锁**；
     - 新增正交报单锁 `trading_locked`（`config.lock_on_connect = true` 或 `S.start{ lock_on_connect = true }` 时，启动及每次断线/重连自动上锁，仅在发新单入口拦截），提供 `S.lock_trading(reason)` 与带 `SessionID` 匹配校验的 `S.unlock_trading(session_id)`；
     - `S.query_order` / `S.query_trade` 返回前自动调用 `book:hydrate_from_query`（并修复本地未 `settled` 订单经查询终态补录时同步触发 `settle` 与清定时器），对账策略完全交由上层策略 `service` 在协程中自由编排。

### #2 不订阅公有流、私有流固定 `THOST_TERT_RESUME` 与终态钩子幂等（已定稿）

1. **官方 SDK 二进制流订阅机制核实（反汇编 `ReqUserLogin`、`OnIntlRtnDissemination`、`CThostUserFlow`）**：
   - `CThostFtdcUserApiImplBase` 构造函数仅预创建会话流 `TSS_DIALOG (1)` 与查询流 `TSS_QUERY (4)`；**只要不调用 `SubscribePublicTopic(...)`，SDK 就不会创建 `Public.con`，登录协商报文也不会携带 `TSS_PUBLIC (3)`**，前置完全不会向该 TCP 连接推送全市场上万个期权/期货合约的 `OnRtnInstrumentStatus` 与 `OnRtnBulletin` 广播。
   - `Private.con` 物理结构仅 6 字节（2 字节 `commPhaseNo` 交易日序号 + 4 字节 `count` 已收包序号）。在 `SubscribePrivateTopic(THOST_TERT_RESUME)` 与 [`src/flow.c`](../src/flow.c)（每次 `start()` 创建全新 `<pid>-<seq>/` 目录，`stop()` 自动销毁）配合下形成天然闭环：
     - **进程新启动 `start()`**：新目录中新建 `Private.con`（`count = 0`），SDK 发送 `SequenceNo = 0`，自动拉取当日历史私有流重建 `order_book`，且彻底杜绝宿主机残留损坏/陈旧 `.con` 的隐患；
     - **同进程盘中 TCP 闪断重连**：`<pid>-<seq>/Private.con` 保留断线前序号 `N`，重连登录发送 `SequenceNo = N`，柜台仅从 `N + 1` 断点续传断线期间的增量委托与成交（**零历史重放风暴，零断线漏单**）；
     - **跨交易日切换**：SDK `HandlePackage` 检测到新 `commPhaseNo` 自动调用 `SetCommPhaseNo` 将 `count` 归零。
2. **极简硬编码架构决策**：
   - 不引入任何公有流/私有流模式配置项：[`src/ctpc.cpp`](../src/ctpc.cpp) 直接删除 `SubscribePublicTopic(...)`，并将私有流固定写死为 `SubscribePrivateTopic(THOST_TERT_RESUME)`。
3. **`trader.lua` 流式钩子时序与终态幂等去重**：
   - **绝不在非 `ready` 态屏蔽 `S.on_order / S.on_trade`**：`RESUME` 断线重连时，断线期间发生的真实增量成交在 `OnRspUserLogin` 后立即续传（早于 `OnRspSettlementInfoConfirm` 置 `ready` 数毫秒），若按 `state == "ready"` 过滤会永久吞掉真实成交事件。
   - **严格终态单次触发不变量**：在 [`lua/ctp/templates/trader.lua`](../lua/ctp/templates/trader.lua) 中维护按订单表弱引用的 `terminal_emitted` 集合（跨交易日重置）：
     - 订单未达终态（`o.terminal == false`）时，挂单确认、部分成交、撤单失败等状态更新正常触发 `S.on_order`；
     - 订单一旦进入终态（`o.terminal == true`），无论后续是柜台拒单双推（`OnRspOrderInsert` + `OnErrRtnOrderInsert`）、`OnRtnTrade` 先推满成交量触发终态（`emit_order_hook(o, "OnRtnTrade")`）后 `OnRtnOrder(AllTraded)` 晚到、晚到的撤单拒单回报、还是同日 `stop() + start()` 的重放，**终态 `S.on_order` 至多只触发 1 次**；
     - `S.query_order` / `S.query_trade` 调用 `hydrate_from_query` 时：若将此前已在簿的活跃未终态订单推进至终态，则补发 1 次终态 `S.on_order(o, "QryOrder"|"QryTrade")` 并标记 `terminal_emitted`；若为查询新建的当日历史终态订单，则静默标记 `terminal_emitted[o] = true`，使首次启动 `Seq = 0` 尚未播完的尾部历史重放包不再二次惊扰下游。

### #3 断线期间超时撤单未送达的重连精准自动补撤（已定稿）

1. **实盘分层职责与自闭合定位**：
   - 实盘主策略推荐使用非阻塞 `S.submit(..., { tif = "IOC" })`（交易所撮合机原子撤回未成余量，物理杜绝断线留挂单）或不带 `timeout` 的 `S.submit` 配合上层重连 `QryOrder` 清场；此时 `order.cancel_wanted` 恒为 `false`，底层补撤完全静默不介入。
   - 对使用了内置 `timeout` 的调用（如应急运维 `S.nuke` / `S.place` 或托管超时的 `S.trade / S.submit`），由 `order_book` + `trader` 在内部闭合“超时必撤”契约。
2. **精准协同补撤机制（`cancel_wanted` + `o.raw ~= nil` 分流）**：
   - 主超时 `fill` 定时器触发时显式置 `order.cancel_wanted = true`；断线超过 `cancel_timeout`（默认 3000ms）仍照常以 `"timedout"` 唤醒等待协程（`state = "cancel_timeout", settled = true`），防止协程挂死。
   - **时机 A（`OnRspSettlementInfoConfirm` -> `book:on_ready()` 即刻补撤）**：连接进入 `ready` 时，对所有满足 `not o.terminal and o.cancel_wanted and not o.cancel_sent and o.raw ~= nil`（柜台已确认存在）的订单立即重置一轮瞬态重试预算并发出 `send_cancel`；由于 `RESUME` 增量流在 `OnRspUserLogin` 后早已先于 `SettlementConfirm` 到达，断线期已成交/已撤订单此时已是 `terminal = true`，零撤单配额浪费。
   - **时机 B（`ready` 态下首条柜台存活证据兜底）**：若报单在断线前瞬间发出、当时尚未收到任何回报（`o.raw == nil`），`on_ready()` 不盲发撤单（若报文未达柜台则零 `ErrorID = 25` 报错）；一旦重连 `ready` 后收到该单的未终态 `OnRtnOrder` 或 `QryOrder`（`o.raw` 变为非空），当场自动触发 `send_cancel`。
   - **瞬态重试与单次发送铁律**：放开 `settled == true` 订单的 `cancel_retry` 定时器（处理重连瞬间 `-2/-3` 流控且不二次 `settle` 唤醒协程）；一旦 `rc > 0` 立即锁死 `cancel_sent = true`，全生命周期至多成功发送 1 次撤单；外部手动 `S.cancel` 在断线期失败仍同步返回错误交调用方决策，不隐式置 `cancel_wanted`。

### #5 认证与账户边界对齐、账户路径环境变量与 4040 握手快速诊断（已定稿）

1. **穿透式监管字段与主流框架/SDK 反汇编结论**：
   - 对照 `vnpy_ctp`、`WonderTrader` 主干源码与 `thosttraderapi_se`（`ReqAuthenticate` / `ReqUserLogin`）反汇编核实：CTP 6.3.15 看穿式监管上线后，终端鉴权唯一主键为 `AppID + AuthCode`，直连模式（`AppType == '1'`）下 SDK 在 `ReqUserLogin` 内部自动打包上报硬件采集信息；`ReqUserLogin` 中的 `TradingDay`、`InterfaceProductInfo`、`ProtocolInfo`、`ClientIPAddress` 均由 SDK 内部强制覆盖。
   - `UserProductInfo` 属前穿透式时代遗留的 10 字节会话标签，刻意不暴露配置并保持 `memset` 默认 `""`（最大公约数，避免非空字符串在登记为空的白名单柜台引发校验失败）。
   - Linux 专属的 `ctp_stdio` 运行时 ELF 打补丁已在 `2dfaae8` 移除，SDK 执行 `lshw / dmidecode` 的原始诊断不再被静默吞入 `/dev/null`。
2. **具体落地改动**：
   - **`UserID` 长度对齐**：`ctp_md_t.user` 与 `ctp_trader_t.user` 统一对齐为官方 `TThostFtdcUserIDType`（`char[16]`，上限 15 字节），`Trader:request_struct` 填充 `defaults` 时按目标结构体字段容量守卫，既支持 13~15 字节操作员号登录，又不破坏常规 `<= 12` 字节账号的 `InvestorID` 默认填充。
   - **`CTP_ACCOUNTS_FILE` 环境变量**：`ctp.accounts` 支持以环境变量 `CTP_ACCOUNTS_FILE` 覆盖默认的 `~/.ctp.luajit/accounts.lua` 路径，并校验返回值必须为 `table`。
   - **`ErrorID = 4040` 快速失败与模式提示**：`ctp.templates.trader` 与 `ctp.templates.collector` 收到 `OnRspError(ErrorID = 4040)`（`API_FRONT_SHAKE_HAND_ERR`）时附加直白提示（实盘与 SimNow 使用默认 `server.production = true`，期货公司开户穿透式评测前置设 `false`，或检查 `server.provider`）；若发生在 `S.start()` 阶段则立即失败并 `stop`，不再干等 10 秒超时。
