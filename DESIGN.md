# ctp.luajit 设计与改进路线

> 本项目由 `ctpc2`（Lua 模块 `lctp2`）重组而来，不保留其 git 历史。
> 本文记录整体设计、已知问题和分轮改进计划。已完成的条目以 ✅ 标注。

## 1. 定位与分层

基于上期 CTP 接口、以 LuaJIT 为主力语言的个人期货交易基础设施：行情采集（collector）、
交易下单/查询（trader），并在 service.lua 的 actor 框架上构建应用。

```
应用（examples/、其他项目）            基于 service.lua 的 service
lua/ctp/templates/                     collector / trader：查询队列、订单簿、协程挂起/唤醒
lua/ctp/init.lua                       FFI 绑定：trader:req()、struct 填充与转换
build/<ver>/cdefs.lua                  生成：cdef、常量、struct 布局、请求名 → 结构体名
src/ + 生成的 ctpc_req.cpp             libctpc.so：Spi 回调 → 队列 → uv_async 唤醒；ReqXxx 包装
lib/<CTP_VER>/                         CTP SDK
```

### 数据流

1. CTP 回调线程中，`OnRtnXxx/OnRspXxx` 把参数复制进一条 `ctp_rsp_t`（一次分配），推入队列，
   再 `uv_async_send` 唤醒 Lua 侧 libuv loop。见 [docs/ctp_rsp.md](docs/ctp_rsp.md)。
2. Lua 服务在 `on_idle` 中非阻塞地取空队列，按 `cdefs.lua` 的 struct 布局转成 table。
3. 查询入队后串行发送，按 `req_id` 收集回包，成功时在 `is_last` 恢复协程。
4. 下单：用 FrontID+SessionID+OrderRef 生成 key，`OnRtnOrder/OnRtnTrade` 更新状态，到终态时恢复协程。

## 2. 关键设计决定

### Trader 查询间隔与双层流控重试

队头独占发送机会，两次发送至少间隔 50ms。官方 CTP SDK 的查询流（`TSS_QUERY`）在客户端侧限制同一时刻最多 1 笔在途未完结查询（超限同步返回 `-2`）并按 `time(NULL)` 自然整秒限制每秒查询次数（初值 `1`，登录时由前置 `CFTDQueryFreqField` 动态覆盖，超限同步返回 `-3`），柜台侧另可能异步返回 ErrorID 90（查询未就绪）。

- 同步返回 `-3`（`CTPC_E_RATE`）时，按 `uv.gettimeofday()` 定时到下一自然整秒（`+10ms` 裕度）重试；同步返回 `-2`（`CTPC_E_PENDING`）或异步收到 ErrorID 90 时，丢弃本次的部分行和请求号，用单调时钟等至少 50ms 后重发；其他负错误码（如 `-1` 网络失败、`-100` 未启动）调用方直接收到发送错误。
- 单笔查询的 10 秒执行超时（`service.set_timeout` 单调定时器，完成即关闭）在请求升至队头进入就绪发送周期时才起算，排队/断线等待期另受 60 秒排队兜底超时保护；新尝试取得自己的请求号，旧请求的迟到回包会被忽略；已在途或重试中的队头查询遇到断线立即以 `"disconnected"` 结束，尚未开始尝试的排队查询保留至重连后发送。

### 2.1 请求：生成的底层 + Lua 上层 ✅

- C 层不为请求起名字，也不手写请求函数。`tools/gen.lua` 从 `ThostFtdcTraderApi.h` 为每个
  `ReqXxx` 生成强类型包装 `ctp_trader_ReqXxx(t, struct Field *)`，统一处理：请求号原子递增、
  检查 CTP 返回值（-1/-2/-3）、未启动时返回 `CTPC_E_NOT_STARTED`。
- 请求名保持 CTP 原名，与回报 `OnRspXxx` 一一对应，通用的请求管理器只需按
  `"OnRsp" .. name` 和 req_id 配对。
- Lua 的 `trader:req(name, fields)` 构造结构体、填默认字段（BrokerID/InvestorID）、检查长度；
  语义化的名字（`S.query_account`）和策略（市价/限价、开平）只在模板这一层。
- 选强类型函数而不是 `void *` + 名字分派：FFI 会检查结构体类型；SDK 版本差异在编译期确定。
- 生成器遇到不认识的请求签名、typedef 或字段直接失败，新 SDK 不会悄悄丢掉请求或字段。

### 2.2 cdef 在构建期生成，与库绑定 ✅

- 不再在运行时用正则解析安装目录下的头文件。`cdefs.lua` 与 `libctpc.so` 由同一次构建产生，
  装在同一个版本目录；`ctpc_build_info()`（SDK 版本 + cdef 文本哈希）与 `cdefs.lua` 不一致时，
  `require "ctp"` 直接报错，避免结构体布局静默错位。

### 2.3 私有安装目录与 Provider 分层 ✅

- `$(PREFIX)/lib/ctp.luajit/` 存放 `libctpc` 和 `cdefs.lua`，各 SDK 动态库按 `provider/<name>/` 存放
  （官方库在 `provider/ctp/`，模拟盘等兼容库在 `provider/paperctp/`），不往 `/usr/local/lib` 根下放任何 `libthost*.so`。
- 编译期固定一个 SDK 版本，运行时账号通过 `provider` 字段切换实现。Lua 按绝对路径 `ffi.load`，不依赖动态链接器搜索路径。

### 2.4 行情侧：状态事件化与启动 ✅

- 连接状态是显式的枚举 `ctp_md_t.state`（`CTPC_MD_DISCONNECTED / CONNECTED / LOGGED_IN`），
  每次变化同时作为消息入队：`OnFrontConnected`、`OnRspUserLogin`（失败时带错误码；
  `ReqUserLogin` 发不出时 libctpc 自己补一条负错误码的失败）、`OnFrontDisconnected`
  （原因码在 `rsp_info.ErrorID`）、订阅回报、`OnRspError`。
- tick 也是 `ctp_rsp_t`，和事件走同一个队列（`msgq`），保证 Lua 看到的顺序与回调一致。
  事件永不丢；tick 超过 `CTPC_MD_TICK_LIMIT` 才丢并计数。只轮询状态值做不到这一点：
  几十毫秒内断开又重连，Lua 根本看不到，也就不会重订阅。
- `S.start{ timeout }` 只有三种结局：登录成功；明确失败（登录被拒、请求发不出、本地初始化
  失败）；超时。后两种自动 stop，失败即干净。启动成功之后的断线由 CTP 重连、libctpc 重新
  登录，模板在登录事件里按订阅集合重订阅。
- 订阅集合由 Lua 维护（C 侧不再保存），启动前、断线期间的 `subscribe` 都只记入集合，登录后统一发送。
- 前置地址没有 `protocol://` 时 SDK 的 `RegisterFront` 会段错误，Lua 和 C 两层都在调用前拒绝。

### 2.5 交易侧：登录链路事件化与启动 ✅

- 与 2.4 同一模式：`ctp_trader_t.state` 为枚举（`DISCONNECTED / CONNECTED / AUTHENTICATED /
  LOGGED_IN / READY`），登录链路每一步作为消息入队，失败带错误码；链路中的请求发不出时补发
  负错误码的失败消息。删除阻塞的 `ctp_trader_wait_for_settle`。
- 交易侧改用 `msgq`，交易回报不设上限、永不丢弃。
- `S.start{ timeout }`：结算确认完成即成功；任一步失败或超时自动 stop。超时时附上启动期间
  最后一个错误（`OnRspError`、断线原因），例如 SDK 与前置不匹配的握手失败 4040。
- 启动和重连时私有流重放的委托/成交照常交给订单簿（不再在启动期间丢弃）。
- 断线时正在执行的查询立即失败；未启动时查询立即失败。
- OrderRef 由 Lua 分配（`Trader:next_order_ref`）：`Trader:recv` 看到成功的 `OnRspUserLogin`
  时记下 FrontID/SessionID，下一个 ref 取 `max(MaxOrderRef, 用过的最大值) + 1`，跨重连也只增不减；
  SPI 线程不再改写 OrderRef（#11）。

### 2.6 CTP SDK 自身的输出

`libctpc` 不在运行时改写 CTP SDK 符号表或拦截 stdio（已移除旧版 Linux 专用的
`src/ctp_stdio.c`）。Linux 与 macOS 行为一致：SDK 输出直接写进程 `stdout` / `stderr`；
搭配 TUI 或需要统一落盘时，由应用入口层重定向 fd 1/2 处理（见 [docs/logging.md](docs/logging.md)）。

### 2.7 Linux / macOS 双平台 ✅

- 平台由 `uname -s` 决定（`PLATFORM=linux|macos` 可覆盖），差异集中在 Makefile 的一个
  分支块里：产物扩展名、rpath（`$ORIGIN` / `@loader_path`）、加固选项（FORTIFY、stack-clash、
  RELRO 是 ELF 专有）、SDK 链接方式（`-l` / `-framework`）。
- SDK 按平台各放一个 `lib/<CTP_VER>/` 目录，私有安装目录的设计（2.3）不变；混用会直接
  报错，不会悄悄链接错库。
- 源码只有一处平台分支：`src/flow.c` 的 flow 文件根目录（`$TMPDIR` / `/dev/shm`，可用
  `CTPC_FLOW_DIR` 覆盖）。
- Lua 侧按 `ffi.os` 选 `libctpc.so` / `libctpc.dylib`。
- GBK 转换统一在 `cast_rsp`（`lua/ctp/init.lua`）做一次：回报里的文本字段（字段名以
  Name/Msg/Content/Memo/Remark 结尾，外加 Message、RetInfo、UserEventInfo）转成
  UTF-8，模板和下游只看到 UTF-8；`ctp.totable` 默认仍返回原始字节。按结构体缓存
  需要转换的字段，tick 没有这类字段，不增加开销。
- 底层是 `ctp.gbk` 用 FFI 直接调系统 `iconv(3)`（Linux 在 glibc，macOS 在
  `libiconv.dylib`），不需要额外安装模块。打不开时 `to_utf8` 原样返回，
  `M.available` / `M.error` 说明原因；结尾被截断的半个汉字会被丢掉。
- C 侧日志只打印 `ErrorID`，不打印 `ErrorMsg` 等 GBK 文本，错误文字由 Lua 侧记录。
- macOS 需要 CTP 6.7.13+：之前的 mac 版 `ReqUserLogin` 比 Linux 多两个穿透式参数，
  生成器遇到会明确失败。下载、签名与验证见 [docs/macos-sdk.md](docs/macos-sdk.md)，
  完整清单见 [docs/platform-portability.md](docs/platform-portability.md)。

### 2.8 Flow 目录按实例隔离与自动回收（`THOST_TERT_RESUME` + 不订公有流） ✅

- 交易侧不订阅公有流（避免全市场合约 `OnRtnInstrumentStatus` 广播噪音），私有流固定使用 `THOST_TERT_RESUME`；
  行情与交易实例的 flow 目录由 [`src/flow.c`](src/flow.c) 统一管理，每次 `start()` 分配独立目录：
  `<base>/<ctp_md|ctp_trader>/<broker>/<user>/<pid>-<seq>/`（`CTPC_FLOW_DIR` 覆盖 `<base>`，
  默认 Linux `/dev/shm`、macOS `$TMPDIR`）。
  这样新实例 `start()` 时 `Private.con` 从 `Seq = 0` 起步（重建当日账本且无跨进程残留脏 `.con` 风险），
  同进程盘中断线重连时则沿用该目录 `Private.con` 从 `Seq = N` 精确断点续传增量回报，避免重连全量重放风暴。
- 零竞态创建与存活锁：先创建 `.tmp-<pid>-<seq>`，在其中以 `O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW`
  建 `.lock` 并获取非阻塞独占 `flock(LOCK_EX | LOCK_NB)`，持锁后再 `rename` 为 `<pid>-<seq>`。
  `flock` 绑定在 open file description 上，Linux 与 macOS 行为一致，同时支持跨进程与同进程多实例互斥，
  且 `O_CLOEXEC` 避免 Linux 穿透式 `popen` 子进程继承锁描述符。
- 清理与崩溃回收：`stop()` 在 `Release()` 返回后仅删除该目录内 `*.con`、`.lock` 并 `rmdir`
  （不递归删除无关文件）；启动失败时立即释放。若进程异常崩溃（如 `SIGKILL`），内核自动释放 `flock`，
  后续任意实例 `start()` 时对同级 `<digits>-<digits>` 子目录尝试非阻塞 `flock`，拿到锁并核对 inode
  一致后安全回收，防止 `/dev/shm` 或 `$TMPDIR` 长期堆积。
- 边界说明：路径最终长度仍受限于 256 字节（含末尾 `/` 与 `\0`，满足 CTP SDK 内部缓冲限制）；
  不建议将 `CTPC_FLOW_DIR` 指向 NFS；同账号多进程仍受柜台并发会话上限、查询频控与多写端持仓竞态约束。

### 2.9 统一订单状态机（Sans-I/O）与两阶段超时 ✅

- 将订单完整生命周期统一收口到纯 Lua 状态机 [`lua/ctp/order_book.lua`](lua/ctp/order_book.lua)
  （状态覆盖 `pending` / `submitted` / `working` / `canceling` / `cancel_timeout` 以及四个终态
  `filled` / `canceled` / `rejected` / `failed`），移除 `trader.lua` 外挂的独立 `waiters` 表。
- 区分两个正交标记：
  - `terminal`：交易所/柜台确定终态，进入后永不回退；
  - `settled`：向调用方交付结果的幂等标记（进入终态、撤单宽限超时、`S.stop()` 或跨日 `on_login` 重置时
    至多触发一次）。`cancel_timeout` 仅置 `settled = true`、保持 `terminal = false`，晚到的
    `OnRtnOrder` / `OnRtnTrade` 仍能继续修正账本至终态且不重复唤醒协程。
- 状态机通过 `book:drain_actions()` 吐出纯数据动作（`set_timer` / `clear_timer` / `send_cancel` / `settle`），
  [`lua/ctp/templates/trader.lua`](lua/ctp/templates/trader.lua) 仅作为薄执行器将动作落地到
  libuv 定时器、`trader:order_cancel` 和订单自身的 `on_settle` 回调，`order:trade` 退化为薄 `await` 包装。
- 两阶段超时与有限重试：主 `timeout` 到期置 `cancel_wanted = true`、进入 `canceling` 并发起撤单；撤单发送成功（`rc > 0`）后置 `cancel_sent = true` 绝不重发，
  仅在 `cancel_timeout`（默认 3000ms，支持 `0` 立即返回）内等待终态回报；仅对同步/瞬态发送失败
  （`-1` 网络、`-2` 未处理过多、`-3` 频控或断线未就绪）在宽限期内按 `cancel_retry_ms`（默认 500ms）
  最多重试 `max_cancel_retries`（默认 3 次），超时后以 `"timedout"` 唤醒调用方，消除协程永久挂起风险。
- 断线重连精准自动补撤：若断线超过 `cancel_timeout` 导致撤单从未送达（`cancel_wanted == true` 且 `cancel_sent == false`），
  重连完成结算确认进入 `ready` 时由 `book:on_ready()` 对所有柜台已确认存在（`o.raw ~= nil`）且仍未终态的订单立即自动补撤（含 `-2/-3` 瞬态流控重试且不重复唤醒协程）；
  断线瞬间发出尚未收到回报（`o.raw == nil`）的临界单不在 `ready` 盲撤，待后续收到未终态 `OnRtnOrder` 或 `QryOrder` 确认存活时当场补撤。

## 3. 已知问题与待处理清单

编号沿用审阅时的编号，便于对照。

### 交易正确性

| # | 位置 | 问题 | 计划 |
|---|---|---|---|
| 4 | C 请求宏 | 不检查 `ReqXxx` 返回值，请求没发出也返回 req_id | ✅ 第一轮：生成的包装返回负数，查询立即失败 |
| 5 | 查询超时 | 超时回调不取消，可能唤醒同一协程之后在等的别的事 | ✅ 第一轮：每个请求只结束一次（`done`） |
| 6 | 查询超时 | 超时后条目不出队，后续查询全部阻塞 | ✅ 第一轮：结束时出队，已结束的条目跳过 |
| 7 | 查询发送 | `pcall` 失败时 req_id 被赋成错误字符串，队列阻塞 | ✅ 第一轮：参数错误时请求立即失败 |
| 8 | 订单终态 | 只在 `OnRtnTrade` 判断全成，`OnRtnOrder(AllTraded)` 晚到时订单永不结束 | ✅ 第二轮：`ctp.order_book` 双向判定（`OnRtnOrder(AllTraded)` 或去重累计成交量达标），终态幂等不可回退，支持孤儿成交缓存与成交去重 |
| 9 | 撤单回报 | `OnRspOrderAction` 回显 FrontID/SessionID=0，生成垃圾 key，撤单失败不通知原订单 | ✅ 第二轮：C 侧补转发 `OnErrRtnOrderInsert` / `OnErrRtnOrderAction`；撤单失败按 `pending_cancels[req_id]` → `ExchangeID+OrderSysID` → 当前会话兜底关联原订单，记入 `last_cancel_error` 且不改订单状态 |
| 10 | 超时撤单 | OrderSysID 可能为空；定时器不取消；`_status` 无后续处理 | ✅ 第二轮：`order_cancel` 无 `OrderSysID` 时回退订单自身 `FrontID+SessionID+OrderRef`；进终态或 `S.stop()` 立即关闭定时器 |
| 11 | OrderRef | `OnRtnOrder`（含 RESTART 重放）覆盖 `lst_order_ref`；Lua 在调用后读取，与 SPI 线程竞态 | ✅ 第二轮：OrderRef 在 Lua 分配、发单前确定，报单走 `req("OrderInsert")`，发不出时 `trade` 立即返回；删除 `lst_order_ref` 和 `ctp_trader_order_insert` |
| 12 | 市价单 | 价格为 0 时用 `LastPrice` + IOC，上期所/能源中心等会拒单 | 部分 ✅：`S.place` / `S.nuke` 改用对手价让价的限价单（`ctp.order_rules.aggressive_price`），不再发 price=0；底层 `S.trade` 的 price=0 仍是 LastPrice + IOC |
| 13 | `nuke` | 用 `OF_Close` 平仓，上期所/能源中心平今失败；查询失败时 `ipairs(nil)` | ✅ 第二轮：`nuke` 走 `S.place` 的规则（`ctp.order_rules.close_plan`），上期所/能源中心按今昨拆 '3' / '4'，跳过已在平仓中的部分；查询失败返回错误 |
| 14 | 改密 | 请求发出即改缓存密码，失败后重连用错密码 | ✅ 第二轮：收到成功的 `OnRspUserPasswordUpdate` 后才在 `Trader:on_password_update` 写入缓存密码 |
| 15 | 改密回报 | 不推给 Lua，用 `std::cout` 输出 | ✅ 第二轮：改为统一日志并经 `ON_RSP_THEN_SEND_FIELD` 转发给 Lua |
| 16 | req_id | 跨线程非原子递增 | ✅ 第一轮：`__atomic_add_fetch` |
| 17 | 登录 | `start(true)` 无超时；认证/登录/结算失败不推消息，service 线程永久阻塞 | ✅ 行情侧（2.4）、交易侧（2.5） |
| — | 只读 | `config.read_only or true` 永远为 true 且从未检查 | ✅ 第二轮：`config.query_only == true` 拦截 `trade` / `cancel` / `place` / `nuke` |
| — | `query_order` | 只返回第一条委托 | ✅ 第二轮：返回全部委托列表（支持按合约过滤） |

### C 层健壮性（第三轮）

- ✅ 队列满时静默丢消息并泄漏：两侧都改用 `msgq`；交易回报不设上限，行情 tick 有上限、事件不丢。
- ✅ 行情断线重连后不重新订阅。
- ✅ 行情心跳警告把状态置为断开。
- ✅ 订阅回报中的合约指针可能为 NULL。
- ✅ `ctp_md_stop` / `ctp_trader_stop` 清空队列，移除死代码 `ctp_trader_release`。
- ✅ 多进程/同进程多实例同账号 `CTPC_FLOW_DIR` 冲突：见 2.8，改为按 `<pid>-<seq>` 隔离 + `flock` 存活锁与自动回收（[`src/flow.c`](src/flow.c)）。
- ✅ 分配与空指针防护：`trader.c` / `md.c` / `CustomMdSpi.cpp` / `CustomTradeSpi.cpp` 均检查分配结果；`ctp_md_init` / `ctp_trader_init` 支持 `NULL` 并在 OOM 时返回 `NULL`；`OnRtnOrder` / `OnRtnTrade` 补上 `pField == NULL` 防护。
- ✅ 字符串长度与边界防护：`ctpc.h` 的 `app_id` / `auth_code` 改为 `TThostFtdcAppIDType`（33 字节）/ `TThostFtdcAuthCodeType`（17 字节），消除 `reqAuthenticate` 的栈溢出风险；`ctpc.cpp` / `CustomMdSpi.cpp` / `CustomTradeSpi.cpp` 全部 `strcpy` 改为有界拷贝；`flow.c` 保持 `base` 与完整路径长度检查避免越界。
- ✅ 移除 `ctp_stdio.c`（Linux 专用 ELF GOT/PLT 运行时 stdio 拦截及对应 `fakectp` 测试），统一 Linux / macOS 行为，消除运行时改写第三方 `.so` 内存及 `hook_write` fd 复用风险；TUI 场景由应用入口层重定向 fd 1/2 接管。
- ✅ macOS `make install` 改为复制 `build/` 下已完成 ad-hoc 签名的 framework（`$(BUILD_CTP_LIBS)`），避免安装原始未签名副本。
- ✅ 补齐 `ctp_md_free` / `ctp_trader_free` 与 Lua `ffi.gc`：`ctpc.cpp` 导出释放函数（先幂等 `stop` 再 `msgq_delete` + `free`，空指针安全），`lua/ctp/init.lua` 在 `new_collector` / `new_trader` 中绑定 `ffi.gc` 终结器，新增 `lifecycle_test`（ASan/UBSan）与 Lua GC 测试。
- ✅ **C 层跨线程同步与 `Release()` 顺序**：`ctp_trader_t.password` 经 `_lock`（`uv_mutex_t`）由 `ctp_trader_set_password` / `ctp_trader_get_password` 同步读写，`state` / `front_id` / `session_id` 使用原子 acquire/release（`ctp_md_state` / `ctp_trader_state`），`Trader:session_info()` 改为直接读 Lua `self.session`；`ctp_md_stop` / `ctp_trader_stop` 均在 `Release()` 前调用 `RegisterSpi(NULL)`。
- ✅ **纯 Lua 常量拆分与报单/定价保护**：拆出零 FFI/SDK 依赖的 `lua/ctp/constants.lua` 供 `ctp.order_rules` 离线复用；`Trader:order_insert` 增加第 5 参数 `opts`（支持限价 `IOC/FAK/FOK`、`ExchangeID`、`HedgeFlag`、`MinVolume`）；`order_rules.aggressive_price` 默认在封板空盘口返回 `nil, "no_opponent_quote"`（显式 `allow_last_fallback = true` 才回退 `LastPrice` 并在第 3 返回值标记）；`CustomTradeSpi` 与 `templates/trader.lua` 补齐 `OnRspQryInstrumentCommissionRate` / `S.query_instrument_commission_rate`。
- [ ] **回报侧代码生成**：将 `CUSTOM_ON` 列表也改为由 `tools/gen.lua` 生成，覆盖全部 `OnRsp*` / `OnRtn*`。

### Lua 层、模板与示例

- ✅ 回调容错与边界：`trader` 模板 `on_idle` 已用 `pcall` 隔离单条消息异常；`collector` 的 `on_tick` 已记录错误日志，且 `OnRtnDepthMarketData` 补上 `rsp.field == nil` 防护。
- ✅ FFI 与订单簿边界修复：`totable` 使用 `strnlen` 按字段定长上限读取字符串；`new_collector` / `new_trader` 先校验参数并解析 provider 库再分配 C 对象；`subscribe({})` / `unsubscribe({})` 返回 `CTPC_E_INVALID`；`Trader:order_insert` 校验 `symbol`/`price`/`volume`/`flag`，`Trader:stop` 清理 `session` 与 `pending_passwords`；`ctp.gbk` 输出缓冲扩大为 `n * 3` 覆盖 GB18030 单字节 `0x80` 扩为 3 字节 UTF-8；`ctp.order_book` 中 `OSS_CancelRejected` 不再掩盖同条回报携带的终态 `OrderStatus`，并在进入终态时清理 `pending_cancels`。
- ✅ GBK 统一在 `cast_rsp` 转换。
- ✅ `trader` 模板 `stop_trader()` / `OnFrontDisconnected` 清理顺序与 `query.timer`：`stop_trader()` 改为先 `set_state("stopped")`、停 `query.timer`、`trader:stop()`，再一次性中止队头及全部排队查询（`query:abort_all`）并由 `book:on_stop()` 结算订单；`OnFrontDisconnected` 先切状态并停 `query.timer` 再 `abort_inflight`；`S.quit()` 关闭 `query.timer`。
- ✅ 统一订单状态机与两阶段超时兜底（见 2.9）：移除独立 `waiters` 表，`order:insert` 补上就绪状态校验与 `pcall` 防护，`order:trade` 校验 `timeout > 0` / `cancel_timeout >= 0`，两阶段超时 + 瞬态撤单失败有限重试保证协程不永久挂起。
- ✅ `trader` 模板 `instruments` 缓存跨交易日重置：`OnRspUserLogin` 切交易日时清空 `instruments` 并通过 `book:on_login` 结算残留订单。
- ✅ **模板实盘底座增强（保留 `service.lua` 既定拓扑）**：
  - `ctp.templates.trader` 新增非阻塞 `S.submit(symbol, price, volume, flag, opts)`（零查询并发发单）、正式流式钩子 `S.on_order` / `S.on_trade` / `S.on_state`，以及与连接状态正交的重连报单门禁 `trading_locked`（`config.lock_on_connect = true` 或 `S.start{ lock_on_connect = true }`，`S.lock_trading(reason)` / `S.unlock_trading(session_id)` 仅拦截发新单，查询与撤单永不阻塞）；
  - `ctp.order_book` 新增补录接口 `book:hydrate_from_query(orders, trades)`（由 `S.query_order` / `S.query_trade` 自动喂入），`make_trade_key` 可选纳入 `trading_day`；
  - `ctp.templates.collector` 新增按合约原地复用的完整 L1 缓存（`S.get_quote(symbol)` / `S.get_books()`，保留 `S.get_quotes()` 向后兼容）及 `S.on_health_alert` / `S.check_health`（丢包增量与断流告警）。
- [ ] **`S.place` / `S.nuke` 并发互斥（按需）**：多协程并发调 `place`/`nuke` 会看到同一份旧持仓，当前暂未加串行锁。
- [ ] **热路径优化（低优先级）**：每个 tick 都 `totable` 全部字段，若后续高频场景成为瓶颈可按需惰性读取。
- ✅ **示例与仓库杂项**：`examples/pos.lua` 已补上 `service.call("trader", "start")` / `query_position` 返回值检查；`.gitignore` 已忽略临时导出的 `ctp_tick_*.csv`。

### 应用层

- 风控闸门：只读开关、单笔最大手数、最大持仓、价格偏离、合约白名单，所有下单入口都必须经过。
- 旧 demo 的 gateway 监听 `0.0.0.0` 且无鉴权，`debug` 命令可远程下单；未迁移到本仓库，
  以后的网络入口必须只听本机或带鉴权，并经过风控闸门。

## 4. 推进顺序

1. ✅ **第一轮：重组与代码生成**：新仓库与改名、私有安装目录、ABI 校验、请求生成器、
   `trader:req()`、查询改用 CTP 原名并在发送失败时立即返回、离线测试。
2. ✅ **第二轮：交易正确性**：查询管理器（超时出队）、订单状态机（`ctp.order_book`）、
   报单语义和 OrderRef 移到 Lua、登录状态推送与 `start` 超时、改密回报与延迟生效、`query_only`、`query_order`。
3. **第三轮：C 层健壮性**：上面"C 层健壮性"一节。
4. 风控闸门，之后才考虑网络入口。

## 5. 测试

`make test`：

- `test-c`：`ctp_rsp_t` 布局与释放、行情队列 `msgq`、flow 目录按实例隔离与崩溃回收 `flow_test`、`ctp_*_free` 生命周期 `lifecycle_test`（均以 ASan/UBSan/LSan 编译）、
  CTP 输出改道（假 SDK + 真实 SDK）。
- `test-gen`：头文件中的 `ReqXxx` 数量与 libctpc.so 导出的包装数量一致（独立于生成器统计）。
- `test-lua`：绑定层（常量、struct 填充/转换、长度检查、默认字段、未启动时的错误码），
  trader 模板的查询队列（发送失败立即返回、超时不堵队列、迟到的超时和回报不误唤醒），
  collector 模板的启动与事件（成功、登录被拒、超时、stop、断线重连后按集合重订阅、tick 出错），
  trader 模板的启动（完整登录链路、各步失败、超时并保留原因、stop、重连后的新会话、断线时查询立即失败）。
- 真实前置：`examples/collector_smoke.lua [profile]`，启动、订阅、收 tick，再验证不可达前置的超时失败；
  `examples/trader_smoke.lua [profile]`，启动、查询资金和持仓（不下单），同样验证超时失败。
